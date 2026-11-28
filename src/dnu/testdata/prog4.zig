//! prog4 reaches the clock through the user `std.Io`: it waits on a futex
//! word that never changes, so the deadline is what ends the wait, and it then
//! reads the time it woke at through the same interface.

const std = @import("std");
const user = @import("user");
const time_pipe = @import("test_shared.zig").time_pipe;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn main(init: user.Init) !void {
    const io = init.io;

    // `cell` is never written, so nothing but the timeout can end the wait.
    var cell: u32 = 0;
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = std.Io.Duration.fromNanoseconds(1000),
        .clock = .awake,
    } };
    try std.Io.futexWaitTimeout(io, u32, &cell, 0, timeout);

    const woke = std.Io.Timestamp.now(io, .awake);
    user.exit(@intCast(woke.nanoseconds));
}

comptime {
    // The queue arms `init.io`'s clock; without it the timeout would be ignored.
    user.entrypoint(&main, .{ .time_queue = @as([*]const u8, @ptrFromInt(time_pipe))[0..@import("svc").time.Client.pipe_config.size()] });
}
