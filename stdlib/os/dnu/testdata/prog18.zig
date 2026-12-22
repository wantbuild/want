//! prog18 is a virtio-blk driver, run as PID 1 with the virtio-mmio register
//! window mapped in by the boot. It finds the block device, negotiates, sets up
//! queue 0, reads sector 0, checks it, and writes sector 1. The driver never
//! handles an interrupt: it binds the device IRQ capability to the used-ring
//! word and waits on that word with `std.Io.futexWait`.
const std = @import("std");
const builtin = @import("builtin");
const user = @import("dnu/user");
const launch = @import("dnu/launch");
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
const ring_off: usize = 4096;
const num: u16 = 8;
const sector_bytes: u32 = 512;

const BlkReq = extern struct { type: u32 = 0, reserved: u32 = 0, sector: u64 = 0 };
const blk_in: u32 = 0;
const blk_out: u32 = 1;
const blk_ok: u8 = 0;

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

fn wait(q: *virtio.Queue, mmio: *volatile virtio.Mmio, io: std.Io) void {
    while (true) {
        const expect = @atomicLoad(u32, q.usedWord(), .acquire);
        if (q.pop()) |elem| {
            q.reclaim(@intCast(elem.id));
            mmio.ackInterrupt(mmio.readInterruptStatus());
            return;
        }
        io.futexWait(u32, q.usedWord(), expect) catch {};
        mmio.ackInterrupt(mmio.readInterruptStatus());
    }
}

fn main(init: user.Init) !void {
    const c: *const Config = @ptrFromInt(contract.scenario_va);
    if (c.magic != contract.magic) user.exit(0xee);
    const delta = c.delta;
    const base = contract.scenario_va;

    const blk = findBlk() orelse user.exit(0x10);
    const mmio = blk.mmio;
    if (mmio.version != virtio.version_modern) user.exit(0x11);

    mmio.writeStatus(0);
    mmio.writeStatus(virtio.Status.acknowledge);
    mmio.writeStatus(virtio.Status.acknowledge | virtio.Status.driver);
    const device_features = mmio.readDeviceFeatures();
    mmio.writeDriverFeatures(device_features & virtio.Feature.version_1);
    mmio.writeStatus(virtio.Status.acknowledge | virtio.Status.driver | virtio.Status.features_ok);
    if (mmio.readStatus() & virtio.Status.features_ok == 0) user.exit(0x12);

    const ring_va = base + ring_off;
    const ring = (@as([*]u8, @ptrFromInt(ring_va)))[0..virtio.Queue.size(num)];
    var q = try virtio.Queue.init(ring, num);
    mmio.configure(0, num, virtio.Queue.addrs(num, contract.gpa(ring_va, delta))) catch user.exit(0x13);
    mmio.writeStatus(virtio.Status.acknowledge | virtio.Status.driver | virtio.Status.features_ok | virtio.Status.driver_ok);

    const boot = init.boot orelse user.exit(0xee);
    const caps = init.caps orelse user.exit(0xee);
    const irq_mount = launch.findTag(boot, launch.TAG_CAP_IRQ) orelse user.exit(0xee);
    const irq_region = @as([*]const u8, @ptrFromInt(irq_mount.dst))[0 .. @as(usize, irq_mount.len) * 4096];
    const irq_cap = launch.runTokens(irq_region)[blk.slot];
    caps.bindIrq(init.io, irq_cap, @intFromPtr(q.usedWord())) catch user.exit(0x14);

    const req_va = ring_va + std.mem.alignForward(usize, virtio.Queue.size(num), 16);
    const data_va = req_va + @sizeOf(BlkReq);
    const status_va = data_va + sector_bytes;
    const req: *BlkReq = @ptrFromInt(req_va);
    const data = (@as([*]u8, @ptrFromInt(data_va)))[0..sector_bytes];
    const status: *u8 = @ptrFromInt(status_va);

    req.* = .{ .type = blk_in, .sector = 0 };
    status.* = 0xff;
    const read_bufs = [_]virtio.Buf{
        .{ .addr = contract.gpa(req_va, delta), .len = @sizeOf(BlkReq) },
        .{ .addr = contract.gpa(data_va, delta), .len = sector_bytes, .device_writes = true },
        .{ .addr = contract.gpa(status_va, delta), .len = 1, .device_writes = true },
    };
    q.publish(q.add(&read_bufs).?);
    mmio.notifyQueue(0);
    wait(&q, mmio, init.io);
    if (status.* != blk_ok) user.exit(0x20);
    for (data, 0..) |b, i| if (b != @as(u8, @truncate(i))) user.exit(0x21);

    req.* = .{ .type = blk_out, .sector = 1 };
    status.* = 0xff;
    for (data, 0..) |*b, i| b.* = @truncate(i ^ 0xa5);
    const write_bufs = [_]virtio.Buf{
        .{ .addr = contract.gpa(req_va, delta), .len = @sizeOf(BlkReq) },
        .{ .addr = contract.gpa(data_va, delta), .len = sector_bytes },
        .{ .addr = contract.gpa(status_va, delta), .len = 1, .device_writes = true },
    };
    q.publish(q.add(&write_bufs).?);
    mmio.notifyQueue(0);
    wait(&q, mmio, init.io);
    if (status.* != blk_ok) user.exit(0x30);

    uart.write("virtio blk ok\n");
    user.exit(0);
}

comptime {
    user.entrypointBoot(&main);
}
