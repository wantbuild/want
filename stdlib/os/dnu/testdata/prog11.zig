//! prog11 wakes through the capability service. The notifier, unlike prog2,
//! has a capability client wired, so its `futexWake` posts a one-way notify to
//! the capability server instead of the raw NOTIFY ecall. The waiter parks on
//! the word through the raw syscall, and the server's notify is what releases
//! it.
//!
//! The host picks the role through a0: 0 waits, 1 publishes and notifies.

const std = @import("std");
const user = @import("dnu/user");
const svc = @import("dnu/svc");
const shared = @import("test_shared.zig").shared;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn main(init: user.Init) !void {
    const cell: *align(4) u32 = @ptrFromInt(shared);
    if (init.regs[10] == 0) {
        // Waiter: park until the word changes, then report what it saw.
        std.Io.futexWaitUncancelable(init.io, u32, cell, 0);
        user.exit(cell.*);
    } else {
        // Notifier: publish, then wake every waiter. A wake-all is what the
        // address-only capability notify can name, so this takes that path.
        cell.* = 0xfeed;
        std.Io.futexWake(init.io, u32, cell, std.math.maxInt(u32));
        user.exit(0);
    }
}

comptime {
    // The parent's Config includes the capability client, so the notifier's
    // `futexWake` goes through the service instead of the raw syscall.
    user.entrypoint(&main);
}
