//! prog14 is a memory-hungry PID 1. Unlike a scenario program, the boot hands
//! it raw resources in its `launch.Handoff`, so it proves the boot gave it a
//! memory window sized by the image rather than by a constant: it mounts the
//! `memory` capability, checks the window is at least 32 MiB, writes a page
//! pattern across it, verifies it, prints `ok`, and exits 0x77.
//!
//! It drives the UART directly: the boot maps it into ID 1, and a bare PID 1
//! has no console service.

const std = @import("std");
const builtin = @import("builtin");
const launch = @import("dnu/launch");
const user = @import("dnu/user");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// uart is the UART the boot maps into the first process: memory-mapped on
/// riscv64 and arm64, the 16550 I/O ports on amd64.
const uart_addr: usize = switch (builtin.cpu.arch) {
    .riscv64 => 0x1000_0000,
    .aarch64 => 0x0900_0000,
    else => 0x3f8,
};
const uart = user.dev.UART.initAt(@ptrFromInt(uart_addr));

/// window_va is where this program maps the `memory` capability. It is test
/// information, so it lives here in the program's own ELF.
const window_va: u64 = 0x7_0000_0000;
/// want is how much of the window the program requires and touches.
const want: u64 = 32 << 20;

fn main(init: user.Init) !void {
    const boot_cfg = init.boot orelse user.exit(0xee);
    const caps = init.caps orelse user.exit(0xee);
    const me = caps.whoami(init.io) catch user.exit(0xee);
    const mem_mount = launch.findSource(boot_cfg, .cap_mem) orelse user.exit(0xee);
    const mem_region = @as([*]const u8, @ptrFromInt(mem_mount.dst))[0 .. @as(usize, mem_mount.len) * 4096];
    const ptt_mount = launch.findSource(boot_cfg, .cap_ptt) orelse user.exit(0xee);
    const ptt_region = @as([*]const u8, @ptrFromInt(ptt_mount.dst))[0 .. @as(usize, ptt_mount.len) * 4096];
    const scratch_len = launch.mountMemory(caps, init.io, me.cap, launch.runTokens(mem_region), launch.runTokens(ptt_region), boot_cfg.ptt_pages, window_va) catch user.exit(0xee);
    if (scratch_len < want) {
        uart.write("small\n");
        user.exit(0x41);
    }
    const pages: [*]u8 = @ptrFromInt(window_va);
    var i: u64 = 0;
    while (i < want) : (i += 4096) pages[i] = @truncate(i >> 12);
    i = 0;
    while (i < want) : (i += 4096) {
        if (pages[i] != @as(u8, @truncate(i >> 12))) {
            uart.write("bad\n");
            user.exit(0x42);
        }
    }
    uart.write("ok\n");
    user.exit(0x77);
}

comptime {
    _ = &user.initIO;
    user.entrypointBoot(&main);
}
