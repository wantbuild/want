//! prog9 exercises a futex timeout inside a fiber. Two tasks each wait with a
//! deadline on a word that never changes, so only the clock can end the wait;
//! both share the clock service and its one reply lane, which is the point —
//! each task's answer has to be routed to it even though several sleeps are
//! parked at once. The exit status is how many tasks timed out.
//!
//! The task stacks come from the DynMem-backed allocator, so the entry is wired
//! with the capability, DynMem, and time queues. The time pipe sits above the
//! capability and DynMem regions: it is several pages and would overlap them at
//! the address the clock-only guests use.

const std = @import("std");
const user = @import("dnu/user");
const svc = @import("dnu/svc");

const shared: usize = 0x1_0000_0000;
const heap_base: u64 = 0x4_0000_0000;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn sleepy(io: std.Io, done: *u32) u32 {
    // `cell` is never written, so nothing but the deadline ends the wait.
    var cell: u32 = 0;
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = std.Io.Duration.fromNanoseconds(1000),
        .clock = .awake,
    } };
    std.Io.futexWaitTimeout(io, u32, &cell, 0, timeout) catch {};
    done.* += 1;
    return 1;
}

fn main(init: user.Init) !void {
    const word: [*]u32 = @ptrFromInt(shared);
    word[0] = 0;

    // Both tasks sleep at once, so the scheduler has two replies to tell apart
    // on the same lane.
    var first = std.Io.async(init.io, sleepy, .{ init.io, &word[0] });
    var second = std.Io.async(init.io, sleepy, .{ init.io, &word[0] });
    _ = first.await(init.io);
    _ = second.await(init.io);

    user.exit(word[0]);
}

comptime {
    user.entrypoint(&main);
}
