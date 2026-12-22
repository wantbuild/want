//! health measures how long a heartbeat round trip takes over the health
//! protocol's pipe, and the raw pipe round trip it is built on.
//!
//! A heartbeat is one full exchange: the client sends a ping, the server answers
//! it with a pong, and the client takes the pong. Both ends are driven from one
//! thread over the same pipe memory, so the number is the protocol's cost with
//! no scheduling in between.
//!
//! Run with `zig build dnu-bench` (or `zig build health-bench` for just this
//! one). The benchmark always builds ReleaseFast, regardless of the top-level
//! `-Doptimize`, so the numbers measure the code under test rather than Debug
//! safety checks and unoptimized memory copies.

const std = @import("std");
const builtin = @import("builtin");
const dev = @import("dnu/dev");
const zio = @import("zio");

const svc = @import("dnu/svc");
const health = svc.health;

/// measure_ns is the per-measurement time budget. Each measurement runs until
/// its budget is spent, so the numbers do not depend on how fast the machine is.
const measure_ns: i96 = 200_000_000;

/// batch bounds the clock reads. The clock is read once per batch, not once per
/// operation, so its cost does not dominate the measurement.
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

    // One pipe, two views: the client and the server are the two ends of the
    // same heartbeat lanes.
    const buf = try alloc.alignedAlloc(u8, .fromByteUnits(dev.Pipe.PAGE_BYTES), health.pipe_size);
    defer alloc.free(buf);
    @memset(buf, 0);

    var client = try health.Node.init(.client, buf, null);
    var server = try health.Node.init(.server, buf, null);

    const clock = try measureClock(io);
    const raw = try measureRaw(io, &client, &server);
    const beat = try measureBeat(io, &client, &server);

    std.debug.print("health round trip [{s}]\n", .{@tagName(builtin.mode)});
    std.debug.print("  clock read       {d:>9.1} ns\n", .{clock});
    std.debug.print("  raw pipe trip    {d:>9.1} ns\n", .{raw});
    std.debug.print("  health heartbeat {d:>9.1} ns\n", .{beat});
}

/// measureClock is the cost of one `Timestamp.now` read, which the heartbeat
/// takes when it arms its deadline. It is the floor under the heartbeat.
fn measureClock(io: std.Io) !f64 {
    var ops: usize = 0;
    const start = std.Io.Timestamp.now(io, .awake);
    while (true) {
        var i: usize = 0;
        while (i < batch) : (i += 1) {
            std.mem.doNotOptimizeAway(std.Io.Timestamp.now(io, .awake).nanoseconds);
        }
        ops += batch;
        const elapsed = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
        if (elapsed >= measure_ns) {
            return @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(ops));
        }
    }
}

/// measureRaw is the pipe round trip without the Node bookkeeping: produce a
/// ping on the client's ping lane, consume it on the server's, produce a pong on
/// the server's pong lane, and consume it on the client's. That is the same four
/// lane operations `serveOne` and `waitPong` do, minus the challenge, the timer,
/// and the draining.
fn measureRaw(io: std.Io, client: *health.Node, server: *health.Node) !f64 {
    const ping = health.Msg{ .tag = .ping, .data = .{ .ping = @splat(0) } };
    const pong = health.Msg{ .tag = .pong, .data = .{ .pong = @splat(0) } };
    var got: health.Msg = undefined;

    var ops: usize = 0;
    const start = std.Io.Timestamp.now(io, .awake);
    while (true) {
        var i: usize = 0;
        while (i < batch) : (i += 1) {
            try client.pipe.lane(0).produce(io, std.mem.asBytes(&ping));
            _ = try server.pipe.lane(0).consume(io, std.mem.asBytes(&got));
            try server.pipe.lane(1).produce(io, std.mem.asBytes(&pong));
            _ = try client.pipe.lane(1).consume(io, std.mem.asBytes(&got));
        }
        ops += batch;
        const elapsed = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
        if (elapsed >= measure_ns) {
            return @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(ops));
        }
    }
}

/// measureBeat is the full heartbeat: `sendPing`, `serveOne`, `waitPong`.
fn measureBeat(io: std.Io, client: *health.Node, server: *health.Node) !f64 {
    var ops: usize = 0;
    const start = std.Io.Timestamp.now(io, .awake);
    while (true) {
        var i: usize = 0;
        while (i < batch) : (i += 1) {
            try client.sendPing(io);
            try server.serveOne(io);
            try client.waitPong(io);
        }
        ops += batch;
        const elapsed = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
        if (elapsed >= measure_ns) {
            return @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(ops));
        }
    }
}
