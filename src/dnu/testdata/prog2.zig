//! prog2 is the same waiter/notifier pair as prog, but it drives the futexes
//! through the user `std.Io` adapter instead of the raw syscalls. The
//! adapter turns `futexWait`/`futexWake` into AWAIT_UNIT/NOTIFY, so the same
//! host Coordinator drives it.
//!
//! The only direct syscall left is EXIT, because `std.Io` has no way to stop
//! the hart.

const std = @import("std");
const user = @import("user");
const shared = @import("test_shared.zig").shared;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn main(init: user.Init) !void {
    const io = init.io;
    const cell: *align(4) u32 = @ptrFromInt(shared);

    if (init.regs[10] == 0) {
        // Waiter: block through the Io until the word is no longer zero, then
        // exit with the value it observed.
        std.Io.futexWaitUncancelable(io, u32, cell, 0);
        user.exit(cell.*);
    } else {
        // Notifier: publish the value, wake through the Io, and exit.
        cell.* = 0xfeed;
        std.Io.futexWake(io, u32, cell, 1);
        user.exit(0);
    }
}

comptime {
    user.entrypoint(&main, .{});
}
