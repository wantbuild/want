//! prog10 is the notify-routing guest. Each waiter parks on two words of a
//! shared page with AWAIT_2, and the notifier writes one word and notifies it
//! once. A notify must wake only the hart whose watch set contains the address,
//! so a notify meant for one hart cannot be spent on another.
//!
//! The host picks the role through a0: 0 waits on A (shared+0/+4), 1 waits on B
//! (shared+8/+12), 2 writes A and notifies it once.

const std = @import("std");
const user = @import("user");

const shared: usize = 0x1_0000_0000;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn main(init: user.Init) !void {
    const role = init.regs[10];
    const base: [*]u32 = @ptrFromInt(shared);

    if (role == 2) {
        base[0] = 1;
        user.notify(shared, 1);
        return;
    }

    const off: usize = if (role == 0) 0 else 8;
    const first = user.Watch32.init(@ptrFromInt(shared + off), 0);
    const second = user.Watch32.init(@ptrFromInt(shared + off + 4), 0);
    _ = user.await2(first.any(), second.any());
    user.exit(if (role == 0) 0xA0 else 0xB0);
}

comptime {
    user.entrypoint(&main, .{});
}
