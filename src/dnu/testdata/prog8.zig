//! prog8 exercises the fiber scheduler behind `std.Io.async`. The host picks
//! the role through a0:
//!   0 - two tasks, each parking on its own futex word; the host releases one
//!       word at a time and the exit status is how many finished.
//!   1 - three tasks all parking on the same word, so a single wake must
//!       release every one of them.
//!
//! The stack each task runs on comes from the DynMem-backed allocator, so the
//! entry is wired with the capability and DynMem queues. The shared page is at
//! a fixed address, mapped by the test:
//!   [0] first futex word (the one all three tasks share in role 1)
//!   [1] second futex word
//!   [2] counter of tasks that have finished

const std = @import("std");
const user = @import("user");
const svc = @import("svc");

const mem_pipe: usize = 0x1_0000_4000;
const caps_pipe: usize = 0x1_0000_8000;
const shared: usize = 0x1_0000_0000;
const heap_base: u64 = 0x4_0000_0000;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn worker(io: std.Io, cell: *u32, counter: *u32) u32 {
    // Parks until the host replaces the zero; a spurious wake is handled inside.
    std.Io.futexWait(io, u32, cell, 0) catch {};
    counter.* += 1;
    return 1;
}

fn main(init: user.Init) !void {
    const word: [*]u32 = @ptrFromInt(shared);
    word[0] = 0;
    word[1] = 0;
    word[2] = 0;

    if (init.regs[10] == 1) {
        // Three tasks on one word: one wake must release all of them, and the
        // scheduler must not need a trap per task.
        var first = std.Io.async(init.io, worker, .{ init.io, &word[0], &word[2] });
        var second = std.Io.async(init.io, worker, .{ init.io, &word[0], &word[2] });
        var third = std.Io.async(init.io, worker, .{ init.io, &word[0], &word[2] });
        _ = first.await(init.io);
        _ = second.await(init.io);
        _ = third.await(init.io);
        user.exit(word[2]);
    }

    // Both tasks are spawned before either is awaited, so the scheduler has two
    // parked tasks at once and the host can release them one at a time.
    var first = std.Io.async(init.io, worker, .{ init.io, &word[0], &word[2] });
    var second = std.Io.async(init.io, worker, .{ init.io, &word[1], &word[2] });
    _ = first.await(init.io);
    _ = second.await(init.io);

    user.exit(word[2]);
}

comptime {
    user.entrypoint(&main, .{
        .caps_queue = @as([*]const u8, @ptrFromInt(caps_pipe))[0..svc.caps.Client.pipe_config.size()],
        .mem_queue = @as([*]const u8, @ptrFromInt(mem_pipe))[0..svc.mem.Client.pipe_config.size()],
        .alloc_base = heap_base,
    });
}
