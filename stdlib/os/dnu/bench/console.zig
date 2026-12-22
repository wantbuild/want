//! console measures console write throughput: how many bytes per second a
//! guest can put through a console pipe and a reader can take out.
//!
//! The console is a one-way byte stream, so there is no round trip to time. The
//! writer produces one chunk and the reader consumes one chunk, alternating on a
//! single thread over the same pipe memory. That measures the sequential cost of
//! a chunk through the ring — the produce, the consume, and the wake — with no
//! scheduling noise. It is the floor a two-thread pipeline would approach from
//! above, not a ceiling.
//!
//! The reader XORs every byte it takes and folds the result into a checksum the
//! benchmark keeps, so the bytes are genuinely read and cannot be optimized
//! away.
//!
//! Run with `zig build dnu-bench` (or `zig build console-bench` for just this
//! one). The benchmark always builds ReleaseFast, regardless of the top-level
//! `-Doptimize`, so the numbers measure the code under test rather than Debug
//! safety checks and unoptimized memory copies.

const std = @import("std");
const builtin = @import("builtin");
const dev = @import("dnu/dev");
const zio = @import("zio");

const svc = @import("dnu/svc");
const bytestream = svc.bytestream;

/// measure_ns is the per-measurement time budget. Each measurement runs until
/// its budget is spent, so the numbers do not depend on how fast the machine is.
const measure_ns: i96 = 200_000_000;

/// batch bounds the clock reads. The clock is read once per batch, not once per
/// write, so its cost does not dominate the measurement.
const batch: usize = 1024;

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const alloc = gpa_state.allocator();

    const rt = try zio.Runtime.init(alloc, .{
        .executors = .auto,
        .enable_main_executor = false,
    });
    defer rt.deinit();
    const io = rt.io();

    // One buffer, two views: the client's pipe and the reader's are the two
    // ends of the same lane.
    const buf = try alloc.alignedAlloc(u8, .fromByteUnits(dev.Pipe.PAGE_BYTES), bytestream.pipe_config.size());
    defer alloc.free(buf);
    @memset(buf, 0);

    const pipe = try dev.Pipe.init(buf, &bytestream.lanes);
    var client = bytestream.Sink.init(.{ .pipe = pipe, .lane_offset = 0 });

    // The first line is one full chunk, the largest a single write carries; the
    // others show what the per-chunk framing and wake cost as writes shrink.
    const full = try measure(io, &client, pipe, bytestream.max_chunk);
    const small = try measure(io, &client, pipe, 16);
    const byte = try measure(io, &client, pipe, 1);

    std.debug.print("console write [{s}]\n", .{@tagName(builtin.mode)});
    report(bytestream.max_chunk, full);
    report(16, small);
    report(1, byte);
}

fn report(write_len: usize, bytes_per_second: f64) void {
    const mib = bytes_per_second / (1024.0 * 1024.0);
    const ns_per_write = 1e9 / (bytes_per_second / @as(f64, @floatFromInt(write_len)));
    std.debug.print("  {d:>4} B writes   {d:>8.1} MiB/s   {d:>8.1} ns/write\n", .{ write_len, mib, ns_per_write });
}

/// measure times `client.write` of `write_len` bytes followed by a consume of
/// the same chunk, returning bytes per second. The reader XORs what it takes, so
/// the reads are real.
fn measure(io: std.Io, client: *bytestream.Sink, pipe: dev.Pipe, comptime write_len: usize) !f64 {
    var chunk: [write_len]u8 = undefined;
    for (&chunk, 0..) |*b, i| b.* = @truncate(i *% 37 +% 11);
    var checksum: u64 = 0;
    var bytes: usize = 0;
    const start = std.Io.Timestamp.now(io, .awake);
    while (true) {
        var i: usize = 0;
        while (i < batch) : (i += 1) {
            try client.write(io, &chunk);
            var got: [write_len]u8 = undefined;
            const n = try pipe.lane(0).consume(io, &got);
            checksum ^= xorBytes(got[0..n]);
            bytes += n;
        }
        const elapsed = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
        if (elapsed >= measure_ns) {
            std.mem.doNotOptimizeAway(checksum);
            return @as(f64, @floatFromInt(bytes)) * 1e9 / @as(f64, @floatFromInt(elapsed));
        }
    }
}

/// xorBytes folds every byte of `bytes` into one word. It is word-at-a-time so
/// that touching every byte costs little compared to the transport it guards;
/// `doNotOptimizeAway` on the result keeps the reads from being elided.
fn xorBytes(bytes: []const u8) u64 {
    var acc: u64 = 0;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) acc ^= std.mem.readInt(u64, bytes[i..][0..8], .little);
    while (i < bytes.len) : (i += 1) acc ^= bytes[i];
    return acc;
}
