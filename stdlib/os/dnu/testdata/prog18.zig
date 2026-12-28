//! prog18 is a virtio-blk guest driver test run as PID 1 with the QEMU
//! virtio-mmio window mapped in. It finds the block device, initializes the
//! `svc.blk` client, binds the device IRQ to the client's used-ring word, and
//! exercises the block API against QEMU's virtio-blk-device.
const std = @import("std");
const builtin = @import("builtin");
const user = @import("dnu/user");
const launch = @import("dnu/launch");
const svc = @import("dnu/svc");
const blk = svc.blk;
const virtio = user.dev.virtio;
const contract = @import("test_virtio.zig");
const Config = contract.Config;

pub const std_options: std.Options = .{ .page_size_min = 4096, .page_size_max = 4096 };

const mmio_base: usize = switch (builtin.cpu.arch) {
    .riscv64 => 0x1000_1000,
    .aarch64 => 0x0a00_0000,
    else => 0x1000_1000,
};
const mmio_stride: usize = switch (builtin.cpu.arch) {
    .aarch64 => 0x200,
    else => 0x1000,
};
const mmio_slots: usize = switch (builtin.cpu.arch) {
    .aarch64 => 32,
    else => 8,
};
const blk_id: u32 = 2;
const arena_off: usize = 4096;

const uart_addr: usize = switch (builtin.cpu.arch) {
    .riscv64 => 0x1000_0000,
    .aarch64 => 0x0900_0000,
    else => 0x3f8,
};
const uart = user.dev.UART.initAt(@ptrFromInt(uart_addr));

const Blk = struct { mmio: *volatile virtio.Mmio, slot: u32 };

fn findBlk() ?Blk {
    var i: usize = 0;
    while (i < mmio_slots) : (i += 1) {
        const mmio = virtio.Mmio.initAt(@ptrFromInt(mmio_base + i * mmio_stride));
        if (mmio.magic != virtio.magic) continue;
        if (mmio.device_id == blk_id) return .{ .mmio = mmio, .slot = @intCast(i) };
    }
    return null;
}

fn main(init: user.Init) !void {
    const c: *const Config = @ptrFromInt(contract.scenario_va);
    if (c.magic != contract.magic) user.exit(0xee);
    const delta = c.delta;
    const base = contract.scenario_va;

    const found = findBlk() orelse user.exit(0x10);
    const region_va = base + arena_off;
    const region = (@as([*]u8, @ptrFromInt(region_va)))[0..blk.Layout.total];
    const phys_base = contract.gpa(region_va, delta);
    var device = blk.Client.initAt(found.mmio, region, phys_base) catch user.exit(0x11);

    if (device.capacity() != 1 << 20) user.exit(0x12);
    if (device.sectorSize() != 512) user.exit(0x13);
    if (device.isReadOnly()) user.exit(0x13);

    const boot = init.boot orelse user.exit(0xee);
    const caps = init.caps orelse user.exit(0xee);
    const irq_mount = launch.findTag(boot, launch.TAG_CAP_IRQ) orelse user.exit(0xee);
    const irq_region = @as([*]const u8, @ptrFromInt(irq_mount.dst))[0 .. @as(usize, irq_mount.len) * 4096];
    const irq_cap = launch.runTokens(irq_region)[found.slot];
    caps.bindIrq(init.io, irq_cap, @intFromPtr(device.usedWord())) catch user.exit(0x14);
    device.flush(init.io) catch user.exit(0x40);

    var sector: [512]u8 = undefined;
    try device.readAt(init.io, 0, &sector);
    for (sector, 0..) |b, i| if (b != @as(u8, @truncate(i))) user.exit(0x21);

    for (&sector, 0..) |*b, i| b.* = @truncate(i ^ 0xa5);
    try device.writeAt(init.io, 512, &sector);
    device.flush(init.io) catch user.exit(0x41);

    // A byte-unaligned write exercises the read-modify-write path.
    try device.writeAt(init.io, 1024 + 100, "unaligned");
    var check: [9]u8 = undefined;
    try device.readAt(init.io, 1024 + 100, &check);
    if (!std.mem.eql(u8, &check, "unaligned")) user.exit(0x31);

    uart.write("virtio blk ok\n");
    user.exit(0);
}

comptime {
    user.entrypointBoot(&main);
}
