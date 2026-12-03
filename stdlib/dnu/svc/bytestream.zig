//! bytestream is the byte-stream service: one end writes bytes into a lane and
//! the other reads them out. A lane is a ring of length-prefixed chunks, so a
//! write of any size becomes one or more chunks and a read reconstructs the
//! bytes. There is no request/response and no capability: a bytestream is just
//! bytes moving one way.
//!
//! `Sink` is the writing end and wraps the lane in a `std.Io.Writer`; `Source`
//! is the reading end and wraps it in a `std.Io.Reader`. Both take a
//! `dev.PipeView`, so a stream can be the only lane in a pipe or a slice of a
//! larger one (the way the heartbeat lanes ride along with the Ask protocol).
//! A bidirectional stream is two bytestreams, one per direction: each end
//! writes its sink's lane and reads its source's.
//!
//! The console is just a bytestream used for stderr; any one-way byte channel
//! is a bytestream.

const std = @import("std");
const dev = @import("dnu/dev");

/// max_chunk is the most bytes one chunk carries. A longer write is split into
/// chunks of this size, and a reader buffers exactly one chunk, so the two ends
/// agree on the bound and a write can never produce something the reader cannot
/// take. It is far below the lane's 4 KiB ring, so a chunk always fits its
/// length prefix and leaves room for more.
pub const max_chunk: usize = 1024;

/// sink_lanes shapes a lane as its writing end sees it. A `Sink` views its
/// lane this way; the reading peer views the same memory mirrored.
pub const sink_lanes: [1]dev.Pipe.LaneSpec = .{
    // A 4 KiB ring of length-prefixed chunks; the 2-byte little-endian prefix
    // keeps `max_chunk` well inside the ring.
    .{ .direction = .producer, .log_size = 12, .element = -2 },
};

/// source_lanes shapes the same lane as its reading end sees it.
pub const source_lanes: [1]dev.Pipe.LaneSpec = .{
    .{ .direction = .consumer, .log_size = 12, .element = -2 },
};

/// lanes is the writing end's view, for callers that only need one name.
pub const lanes = sink_lanes;

/// pipe_config describes the queue memory one bytestream lane needs. The lane's
/// shape is the same from either end, so the read side sizes it the same way.
pub const pipe_config = dev.Pipe.Config{ .lanes = &sink_lanes };
pub const client_config = pipe_config;
pub const server_config = dev.Pipe.Config{ .lanes = &source_lanes };

/// Sink is the writing end: bytes written to its `std.Io.Writer` (or passed to
/// `write`) become chunks on the lane.
pub const Sink = struct {
    lane: dev.Pipe.Lane,
    /// buffer is where a `std.Io.Writer` handed out by `writer` collects
    /// formatted output before it is drained to the lane. It lives in the sink
    /// so `writer` needs no caller buffer, and a sink hands out one writer at a
    /// time.
    buffer: [max_chunk]u8 = undefined,
    /// ctx is the writer's context: `std.Io.Writer` has nowhere to store one,
    /// so `writerDrain` finds the sink through the vtable, which lives here.
    ctx: WriterCtx = undefined,

    /// init views `view`'s lane as a sink. The lane must be a producer lane.
    pub fn init(view: dev.PipeView) Sink {
        return .{ .lane = view.pipe.lane(view.lane_offset) };
    }

    /// write appends `bytes`, blocking while the ring is full. Long writes are
    /// split into `max_chunk` pieces, and each piece reaches the reader as one
    /// chunk.
    pub fn write(self: *Sink, io: std.Io, bytes: []const u8) dev.Pipe.IoError!void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = @min(rest.len, max_chunk);
            try self.lane.produce(io, rest[0..n]);
            rest = rest[n..];
        }
    }

    /// writer returns a buffered `std.Io.Writer` over the lane: formatted
    /// output collects in the sink's buffer and goes out as chunks when it
    /// fills, or when the writer is flushed.
    ///
    /// The interface is a plain `std.Io.Writer`, so anything that formats into
    /// one works unchanged (`w.print`, `w.writeAll`, `{f}`). Its context lives
    /// in this sink, so a sink hands out one writer at a time.
    pub fn writer(self: *Sink, io: std.Io) std.Io.Writer {
        self.ctx = .{ .sink = self, .io = io, .vtable = .{ .drain = writerDrain } };
        return .{ .vtable = &self.ctx.vtable, .buffer = &self.buffer };
    }
};

/// WriterCtx is what `writerDrain` recovers from a `std.Io.Writer`: the sink to
/// write through and the `Io` its lane blocks on. The vtable sits here, so the
/// writer's pointer to it is also a pointer into this struct.
const WriterCtx = struct {
    sink: *Sink,
    io: std.Io,
    vtable: std.Io.Writer.VTable,
};

/// writerDrain sends what the writer buffered, then the new bytes, in order.
/// The stream has no framing to preserve, so every piece is just written as a
/// chunk; `splat` repeats the last piece, which is how `flush` sends nothing but
/// what is buffered.
fn writerDrain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    const ctx: *const WriterCtx = @fieldParentPtr("vtable", w.vtable);
    const sink = ctx.sink;

    if (w.end != 0) {
        sink.write(ctx.io, w.buffer[0..w.end]) catch return error.WriteFailed;
        w.end = 0;
    }

    var total: usize = 0;
    for (data, 0..) |slice, i| {
        const times = if (i + 1 == data.len) splat else 1;
        var t: usize = 0;
        while (t < times) : (t += 1) {
            sink.write(ctx.io, slice) catch return error.WriteFailed;
            total += slice.len;
        }
    }
    return total;
}

/// Source is the reading end: bytes read from its `std.Io.Reader` come from
/// chunks on the lane.
pub const Source = struct {
    lane: dev.Pipe.Lane,
    /// buffer holds one chunk between the `std.Io.Reader` and the caller, so a
    /// read that asks for fewer bytes than a chunk leaves the rest for the next
    /// read instead of discarding it. It lives in the source so `reader` needs
    /// no caller buffer, and a source hands out one reader at a time.
    buffer: [max_chunk]u8 = undefined,
    /// ctx is the reader's context, for the same reason `WriterCtx` is.
    ctx: ReaderCtx = undefined,

    /// init views `view`'s lane as a source. The lane must be a consumer lane.
    pub fn init(view: dev.PipeView) Source {
        return .{ .lane = view.pipe.lane(view.lane_offset) };
    }

    /// reader returns a `std.Io.Reader` over the lane. Reads block until a
    /// chunk arrives; a teardown is reported as `error.ReadFailed`, which is
    /// how a drain loop learns the peer is gone.
    pub fn reader(self: *Source, io: std.Io) std.Io.Reader {
        self.ctx = .{ .source = self, .io = io, .vtable = .{ .stream = readerStream } };
        return .{ .vtable = &self.ctx.vtable, .buffer = &self.buffer, .seek = 0, .end = 0 };
    }
};

/// ReaderCtx is what `readerStream` recovers from a `std.Io.Reader`.
const ReaderCtx = struct {
    source: *Source,
    io: std.Io,
    vtable: std.Io.Reader.VTable,
};

/// readerStream fills the reader's buffer with the lane's next chunk and hands
/// it to `w`, stopping at `limit`. The public `Reader.stream` only calls the
/// vtable when the buffer is empty, so any remainder left by a short write is
/// buffered here and drained by the next call.
fn readerStream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
    const ctx: *const ReaderCtx = @fieldParentPtr("vtable", r.vtable);
    const source = ctx.source;

    const n = source.lane.consume(ctx.io, r.buffer) catch return error.ReadFailed;
    r.seek = 0;
    r.end = n;
    const m = try w.write(limit.slice(r.buffer[0..n]));
    r.seek = m;
    return m;
}
