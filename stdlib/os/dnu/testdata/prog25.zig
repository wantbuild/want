//! prog25 is the guest half of the real-filesystem virtiofs read benchmark.
//! It runs as PID 1 under QEMU, opens a file the host already created on its
//! real filesystem, and reads 1 MiB chunks through FUSE. Every FUSE_READ is
//! served by an actual positional read from the host file; the guest copies
//! and verifies the returned payload.
//!
//! The layout and control page match `prog23.zig` and
//! `stdlib/os/dnu/bench/virtiofs.zig`.

const std = @import("std");
const builtin = @import("builtin");
const user = @import("dnu/user");
const svc = @import("dnu/svc");
const virtiofs = svc.virtiofs;
const virtio = user.dev.virtio;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

const scenario_va: u64 = 0x6_0000_0000;
const header_bytes: u64 = 4096;
const magic: u32 = 0x5646_4231; // "VFB1"

const Control = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    done: u32 = 0,
    status: u32 = 0,
    delta: i64 = 0,
    read_iters: u64 = 0,
    write_iters: u64 = 0,
    entry_count: u64 = 0,
    file_chunks: u64 = 0,
    read_ticks: u64 = 0,
    write_ticks: u64 = 0,
    entry_ticks: u64 = 0,
    read_bytes: u64 = 0,
    write_bytes: u64 = 0,
    entries: u64 = 0,
    _pad: [24]u8 = @splat(0),
};

const ring_va: u64 = scenario_va + header_bytes;
const req_va: u64 = ring_va + virtiofs.Layout.req_off;
const resp_va: u64 = ring_va + virtiofs.Layout.resp_off;
const chunk_len: usize = 1 << 20;

var recv_buf: [chunk_len]u8 = undefined;

fn clock() u64 {
    return switch (builtin.cpu.arch) {
        .riscv64 => asm volatile ("rdtime %[v]"
            : [v] "=r" (-> u64),
        ),
        .x86_64 => asm volatile (
            \\ rdtsc
            \\ shlq $32, %%rdx
            \\ orq %%rdx, %%rax
            : [v] "={rax}" (-> u64),
            :
            : .{ .rdx = true }),
        .aarch64 => asm volatile ("mrs %[v], cntvct_el0"
            : [v] "=r" (-> u64),
        ),
        else => @compileError("prog25: no clock for this architecture"),
    };
}

fn gpa(va: u64, delta: i64) u64 {
    return @intCast(@as(i64, @intCast(va)) + delta);
}

fn patternByte(i: usize) u8 {
    return @truncate(i *% 37 +% 11);
}

fn verifySample(got: []const u8) !void {
    if (got.len != chunk_len) return error.ShortRead;
    const positions = [_]usize{ 0, 1, 7, 4095, 4096, chunk_len / 2, chunk_len - 17, chunk_len - 2, chunk_len - 1 };
    for (positions) |i| {
        if (got[i] != patternByte(i)) return error.BadReadData;
    }
}

fn main(init: user.Init) !void {
    const ctrl: *Control = @ptrFromInt(scenario_va);
    if (ctrl.magic != magic) user.exit(0xee);
    run(init, ctrl) catch |err| {
        ctrl.status = @intCast(@intFromError(err));
        @atomicStore(u32, &ctrl.done, 1, .release);
        user.exit(0xef);
    };
    @atomicStore(u32, &ctrl.done, 1, .release);
    user.exit(0);
}

fn run(init: user.Init, ctrl: *Control) !void {
    const delta = ctrl.delta;
    const ring = (@as([*]u8, @ptrFromInt(ring_va)))[0..virtio.Queue.size(virtiofs.Layout.num)];
    const req = (@as([*]u8, @ptrFromInt(req_va)))[0..virtiofs.Layout.req_len];
    const resp = (@as([*]u8, @ptrFromInt(resp_va)))[0..virtiofs.Layout.resp_len];

    const queue = try virtio.Queue.init(ring, virtiofs.Layout.num);
    var client = virtiofs.Client.init(
        queue,
        req,
        resp,
        gpa(req_va, delta),
        gpa(resp_va, delta),
    );
    client.same_process = false;
    try client.start(init.io);

    const entry = try client.lookup(init.io, virtiofs.root_nodeid, "source.bin");
    const opened = try client.open(init.io, entry.nodeid, 0);
    const file_chunks = ctrl.file_chunks;

    var checksum: u8 = 0;
    const start = clock();
    var i: u64 = 0;
    while (i < ctrl.read_iters) : (i += 1) {
        const off = (i % file_chunks) * chunk_len;
        const got = try client.read(init.io, entry.nodeid, opened.fh, off, chunk_len);
        try verifySample(got);
        @memcpy(&recv_buf, got);
        checksum ^= recv_buf[@intCast((i * 4099) % chunk_len)];
    }
    const end = clock();
    std.mem.doNotOptimizeAway(checksum);
    ctrl.read_ticks = end - start;
    ctrl.read_bytes = ctrl.read_iters * chunk_len;

    try client.release(init.io, entry.nodeid, opened.fh);
    ctrl.status = 0;
}

comptime {
    user.entrypointBoot(&main);
}
