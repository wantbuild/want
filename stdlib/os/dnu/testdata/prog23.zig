//! prog23 is the guest half of the virtiofs benchmark. It runs as PID 1 under
//! QEMU, drives a `virtiofs.Client` over a split ring in the shared scenario
//! region, and leaves the results in the control page the host reads.
//!
//! The host maps the guest RAM file and serves the same ring as a
//! `virtiofs.Server`, so every FUSE request and reply crosses the QEMU
//! boundary: the guest writes requests (and write payloads) into guest memory
//! the host reads, and the host fills replies (and read payloads) in memory the
//! guest reads. Descriptor addresses are guest physical, so the client adds
//! the config's `delta` to its buffer virtual addresses.
//!
//! The layout constants below must match `stdlib/os/dnu/bench/virtiofs.zig`.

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

/// scenario_va is where the boot maps the scenario region into PID 1.
const scenario_va: u64 = 0x6_0000_0000;
/// header_bytes is the control page before the ring.
const header_bytes: u64 = 4096;
/// magic identifies the control page and rejects a misloaded scenario.
const magic: u32 = 0x5646_4231; // "VFB1"

/// Control is the host/guest shared result page. The guest writes its results
/// and then publishes `done` with release ordering.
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

/// ring_va, req_va, and resp_va follow the same Layout offsets the shared
/// virtiofs module defines.
const ring_va: u64 = scenario_va + header_bytes;
const req_va: u64 = ring_va + virtiofs.Layout.req_off;
const resp_va: u64 = ring_va + virtiofs.Layout.resp_off;

/// chunk_len is one 1 MiB FUSE read/write payload.
const chunk_len: usize = 1 << 20;

var chunk: [chunk_len]u8 = undefined;
var recv_buf: [chunk_len]u8 = undefined;

const Opened = struct {
    nodeid: u64,
    fh: u64,
};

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
        else => @compileError("prog23: no clock for this architecture"),
    };
}

fn gpa(va: u64, delta: i64) u64 {
    return @intCast(@as(i64, @intCast(va)) + delta);
}

fn createFile(client: *virtiofs.Client, io: std.Io, parent: u64, name: []const u8) !Opened {
    const co = try client.create(io, parent, name, 2, 0o644);
    return .{ .nodeid = co.entry.nodeid, .fh = co.open.fh };
}

fn writeChunk(client: *virtiofs.Client, io: std.Io, nodeid: u64, fh: u64) !void {
    try writeAt(client, io, nodeid, fh, 0);
}

fn writeAt(client: *virtiofs.Client, io: std.Io, nodeid: u64, fh: u64, offset: u64) !void {
    const n = try client.write(io, nodeid, fh, offset, &chunk);
    if (n != chunk_len) return error.ShortWrite;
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
    // The host runs in another address space and serves the ring by polling,
    // so the guest polls for completions instead of parking on a futex.
    client.same_process = false;
    try client.start(init.io);

    const root = virtiofs.root_nodeid;
    const source = try createFile(&client, init.io, root, "source");
    const sink = try createFile(&client, init.io, root, "sink");
    const file_chunks = ctrl.file_chunks;

    for (&chunk, 0..) |*b, i| b.* = patternByte(i);

    // Fill a multi-chunk file so the timed reads stream through more data than
    // a single cached chunk, and pre-size the sink to the same extent.
    var c: u64 = 0;
    while (c < file_chunks) : (c += 1) {
        const n = try client.write(init.io, source.nodeid, source.fh, c * chunk_len, &chunk);
        if (n != chunk_len) return error.ShortWrite;
    }
    try writeAt(&client, init.io, sink.nodeid, sink.fh, (file_chunks - 1) * chunk_len);
    try verifySample(try client.read(init.io, source.nodeid, source.fh, 0, chunk_len));

    // host->guest: the server in the host copies the file into the guest's
    // response buffer in shared RAM; the guest copies the payload into its own
    // buffer and verifies it.
    var checksum: u8 = 0;
    const read_start = clock();
    var i: u64 = 0;
    while (i < ctrl.read_iters) : (i += 1) {
        const off = (i % file_chunks) * chunk_len;
        const got = try client.read(init.io, source.nodeid, source.fh, off, chunk_len);
        if (got.len != chunk_len) return error.ShortRead;
        @memcpy(&recv_buf, got);
        try verifySample(&recv_buf);
        checksum ^= recv_buf[@intCast((i * 4099) % chunk_len)];
    }
    const read_end = clock();
    std.mem.doNotOptimizeAway(checksum);
    ctrl.read_ticks = read_end - read_start;
    ctrl.read_bytes = ctrl.read_iters * chunk_len;

    // guest->host: each write copies a fresh payload into the shared request
    // buffer and the host copies it into its file.
    const write_start = clock();
    i = 0;
    while (i < ctrl.write_iters) : (i += 1) {
        const off = (i % file_chunks) * chunk_len;
        chunk[0] = @truncate(i *% 29 +% 3);
        const n = try client.write(init.io, sink.nodeid, sink.fh, off, &chunk);
        if (n != chunk_len) return error.ShortWrite;
    }
    const write_end = clock();
    ctrl.write_ticks = write_end - write_start;
    ctrl.write_bytes = ctrl.write_iters * chunk_len;

    // Confirm the host's file contains the last written payload at its offset.
    const last_i = ctrl.write_iters - 1;
    const last_off = (last_i % file_chunks) * chunk_len;
    const last_sample = try client.read(init.io, sink.nodeid, sink.fh, last_off, 16);
    if (last_sample.len != 16 or last_sample[0] != @as(u8, @truncate(last_i *% 29 +% 3)))
        return error.BadWriteData;

    // Many directory entries: create files in one directory on the host.
    const dir = try client.mkdir(init.io, root, "entries", 0o755);
    var name_buf: [64]u8 = undefined;
    const entry_start = clock();
    var created: u64 = 0;
    while (created < ctrl.entry_count) : (created += 1) {
        const name = try std.fmt.bufPrint(&name_buf, "f{d}", .{created});
        _ = try client.create(init.io, dir.nodeid, name, 2, 0o644);
    }
    const entry_end = clock();
    ctrl.entry_ticks = entry_end - entry_start;
    ctrl.entries = created;

    // Confirm the last directory entry is visible on the host side.
    const last_name = try std.fmt.bufPrint(&name_buf, "f{d}", .{created - 1});
    const found = try client.lookup(init.io, dir.nodeid, last_name);
    if (found.nodeid < virtiofs.root_nodeid) return error.MissingEntry;

    ctrl.status = 0;
}

comptime {
    user.entrypointBoot(&main);
}
