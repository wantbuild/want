//! main is linuxemu built as a standalone dnu program. It embeds one Linux
//! guest image and hosts it.
//!
//! It names no address: its parent places a `user.Config` and points the last
//! register at it, and the entry wires the capability client, `std.Io`, page
//! allocator, and console into `Init`. `main` passes those straight to
//! `linuxemu.Linux.init`, so the emulator also names no address, queue, or
//! global: its constructor's parameters are exactly its dependencies.

const std = @import("std");
const user = @import("dnu/user");
const linuxemu = @import("linuxemu");
const linux_guest = @import("linux_guest");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// req_queue_len and resp_queue_len size each thread's forwarded-ecall queue,
/// the emulator-side memory the kernel writes the guest's ecalls to.
const req_queue_len: u32 = 16;
const resp_queue_len: u32 = 16;

fn main(init: user.Init) !void {
    var linux = linuxemu.Linux.init(
        init.caps orelse user.exit(0xee),
        init.io,
        init.alloc,
        init.stderr,
        .{ .req_queue_len = req_queue_len, .resp_queue_len = resp_queue_len },
    );
    linux.run(linux_guest.elf);
}

comptime {
    user.entrypoint(&main);
}
