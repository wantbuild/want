//! prog1 is the bare-metal riscv64 program the direct-syscall user tests run.
//! The host picks the role through a0: 0 waits for the shared cell to change, 1
//! writes the cell and notifies. Whatever the role, it ends with EXIT.
//!
//! It is built for `riscv64-freestanding` (no OS) and embedded as an ELF; the
//! tests load it into each VM with `rvm.elf`.

const std = @import("std");
const user = @import("user");
const shared = @import("test_shared.zig").shared;

// The `std.Io` adapter pulls in `std.Io.File.MemoryMap`, which needs a page
// size even though this bare-metal target never maps files.
pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn main(init: user.Init) !void {
    if (init.regs[10] == 0) {
        // Waiter: block until the notifier replaces the zero, then exit with
        // the value it observed.
        const observed = user.awaitUnit(user.Watch32.init(@ptrFromInt(shared), 0).any());
        user.exit(observed);
    } else {
        // Notifier: publish the value, announce it, and exit cleanly.
        const cell: *volatile u32 = @ptrFromInt(shared);
        cell.* = 0xfeed;
        // One hart is waiting on the cell, so wake it.
        user.notify(shared, 1);
        // Returning is a clean exit; the entry calls EXIT with status 0.
        return;
    }
}

comptime {
    // Analyze the std.Io implementation even though this guest does not use it
    // yet, so it cannot rot silently. The state is the caller's; a non-null
    // build of it is all this needs.
    _ = &user.initIO;
    user.entrypoint(&main, .{});
}
