//! prog27 is the guest half of the `dnu/user` std.Io filesystem benchmark.
//! It is the std.Io counterpart of prog23/24/25: it uses the launch handoff's
//! virtio-fs service tag and ordinary `std.Io.Dir`/`File` operations instead
//! of driving a `virtiofs.Client` by hand.
//!
//! The control page selects the workload:
//!   0: in-memory service: 1 MiB host->guest reads, guest->host writes, and
//!      directory entry creation.
//!   1: real-filesystem write: create `output.bin` and write 1 MiB chunks.
//!   2: real-filesystem read: open `source.bin` and read 1 MiB chunks.
//!
//! The host keeps the Control layout in sync with `bench/virtiofs.zig`.

const std = @import("std");
const builtin = @import("builtin");
const user = @import("dnu/user");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};
pub const std_options_cwd = user.cwd;
pub const os = user.os;

const scenario_va: u64 = 0x6_0000_0000;
const magic: u32 = 0x5646_4231; // "VFB1"
const chunk_len: usize = 1 << 20;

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
    mode: u32 = 0,
    _pad: [20]u8 = @splat(0),
};

var chunk: [chunk_len]u8 = undefined;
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
        else => @compileError("prog27: no clock for this architecture"),
    };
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
        ctrl.status = @intFromError(err);
        @atomicStore(u32, &ctrl.done, 1, .release);
        user.exit(0xef);
    };
    @atomicStore(u32, &ctrl.done, 1, .release);
    user.exit(0);
}

fn run(init: user.Init, ctrl: *Control) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    for (&chunk, 0..) |*b, i| b.* = patternByte(i);
    switch (ctrl.mode) {
        0 => try runMemory(io, cwd, ctrl),
        1 => try runRealFsWrite(io, cwd, ctrl),
        2 => try runRealFsRead(io, cwd, ctrl),
        else => return error.BadMode,
    }
    ctrl.status = 0;
}

fn runMemory(io: std.Io, cwd: std.Io.Dir, ctrl: *Control) !void {
    const file_chunks = ctrl.file_chunks;
    if (file_chunks == 0) return error.BadConfig;

    // Build the source file, one chunk at a time.
    {
        var source = try cwd.createFile(io, "source", .{ .truncate = true });
        defer source.close(io);
        var c: u64 = 0;
        while (c < file_chunks) : (c += 1) {
            source.writePositionalAll(io, &chunk, c * chunk_len) catch return error.ShortWrite;
        }
    }

    var source = try cwd.openFile(io, "source", .{ .mode = .read_only });
    const probe = try source.readPositionalAll(io, &recv_buf, 0);
    if (probe != chunk_len) return error.ShortRead;
    try verifySample(&recv_buf);

    var checksum: u8 = 0;
    const read_start = clock();
    var i: u64 = 0;
    while (i < ctrl.read_iters) : (i += 1) {
        const off = (i % file_chunks) * chunk_len;
        const n = try source.readPositionalAll(io, &recv_buf, off);
        if (n != chunk_len) return error.ShortRead;
        try verifySample(&recv_buf);
        checksum ^= recv_buf[@intCast((i * 4097) % chunk_len)];
    }
    const read_end = clock();
    source.close(io);
    std.mem.doNotOptimizeAway(checksum);
    ctrl.read_ticks = read_end - read_start;
    ctrl.read_bytes = ctrl.read_iters * chunk_len;

    // Create the sink, then reopen it for the timed write loop.
    {
        var sink = try cwd.createFile(io, "sink", .{ .truncate = true });
        sink.close(io);
    }
    var sink = try cwd.openFile(io, "sink", .{ .mode = .write_only });
    const write_start = clock();
    i = 0;
    while (i < ctrl.write_iters) : (i += 1) {
        const off = (i % file_chunks) * chunk_len;
        chunk[0] = @truncate(i *% 29 +% 3);
        try sink.writePositionalAll(io, &chunk, off);
    }
    const write_end = clock();
    sink.close(io);
    ctrl.write_ticks = write_end - write_start;
    ctrl.write_bytes = ctrl.write_iters * chunk_len;

    // Confirm the last write landed.
    const last_i = ctrl.write_iters - 1;
    const last_off = (last_i % file_chunks) * chunk_len;
    {
        var verify = try cwd.openFile(io, "sink", .{ .mode = .read_only });
        defer verify.close(io);
        const n = try verify.readPositionalAll(io, recv_buf[0..16], last_off);
        if (n != 16 or recv_buf[0] != @as(u8, @truncate(last_i *% 29 +% 3))) return error.BadWriteData;
    }

    try cwd.createDirPath(io, "entries");
    var name_buf: [64]u8 = undefined;
    var path_buf: [80]u8 = undefined;
    const entry_start = clock();
    var created: u64 = 0;
    while (created < ctrl.entry_count) : (created += 1) {
        const name = try std.fmt.bufPrint(&name_buf, "f{d}", .{created});
        const path = try std.fmt.bufPrint(&path_buf, "entries/{s}", .{name});
        var f = try cwd.createFile(io, path, .{ .truncate = false, .exclusive = true });
        f.close(io);
    }
    const entry_end = clock();
    ctrl.entry_ticks = entry_end - entry_start;
    ctrl.entries = created;

    const last_name = try std.fmt.bufPrint(&name_buf, "f{d}", .{created - 1});
    const last_path = try std.fmt.bufPrint(&path_buf, "entries/{s}", .{last_name});
    _ = try cwd.statFile(io, last_path, .{});
}

fn runRealFsWrite(io: std.Io, cwd: std.Io.Dir, ctrl: *Control) !void {
    var file = try cwd.createFile(io, "output.bin", .{ .truncate = true });
    const file_chunks = ctrl.file_chunks;
    if (file_chunks == 0) return error.BadConfig;
    const start = clock();
    var i: u64 = 0;
    while (i < ctrl.write_iters) : (i += 1) {
        const off = (i % file_chunks) * chunk_len;
        chunk[0] = @truncate(i *% 29 +% 3);
        try file.writePositionalAll(io, &chunk, off);
    }
    const end = clock();
    file.close(io);
    ctrl.write_ticks = end - start;
    ctrl.write_bytes = ctrl.write_iters * chunk_len;
}

fn runRealFsRead(io: std.Io, cwd: std.Io.Dir, ctrl: *Control) !void {
    var file = try cwd.openFile(io, "source.bin", .{ .mode = .read_only });
    const file_chunks = ctrl.file_chunks;
    if (file_chunks == 0) return error.BadConfig;
    var checksum: u8 = 0;
    const start = clock();
    var i: u64 = 0;
    while (i < ctrl.read_iters) : (i += 1) {
        const off = (i % file_chunks) * chunk_len;
        const n = try file.readPositionalAll(io, &recv_buf, off);
        if (n != chunk_len) return error.ShortRead;
        try verifySample(&recv_buf);
        checksum ^= recv_buf[@intCast((i * 4097) % chunk_len)];
    }
    const end = clock();
    file.close(io);
    std.mem.doNotOptimizeAway(checksum);
    ctrl.read_ticks = end - start;
    ctrl.read_bytes = ctrl.read_iters * chunk_len;
}

comptime {
    user.entrypointBoot(&main);
}
