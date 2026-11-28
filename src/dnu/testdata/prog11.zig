//! prog11 wakes through the capability service. The notifier, unlike prog2,
//! has a capability client wired, so its `futexWake` posts a one-way notify to
//! the capability server instead of the raw NOTIFY ecall. The waiter parks on
//! the word through the raw syscall, and the server's notify is what releases
//! it.
//!
//! The host picks the role through a0: 0 waits, 1 publishes and notifies.

const std = @import("std");
const user = @import("user");
const svc = @import("svc");
const shared = @import("test_shared.zig").shared;
const cap_pipe = @import("test_shared.zig").cap_pipe;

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
    // The capability pipe is what makes the notifier's `futexWake` go through
    // the service: without a capability client it would fall back to the raw
    // syscall and never involve the server.
    user.entrypoint(&main, .{
        .caps_queue = @as([*]const u8, @ptrFromInt(cap_pipe))[0..svc.caps.Client.pipe_config.size()],
    });
}
