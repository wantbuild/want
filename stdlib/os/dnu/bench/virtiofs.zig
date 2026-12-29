//! virtiofs measures the in-memory virtiofs service and the real-filesystem
//! write path across the real QEMU boundary. It boots a dnu userspace guest
//! under QEMU with its RAM backed by a shared file, maps that same RAM file in
//! the host, and serves the guest's split ring with `virtiofs.Server`. Every
//! FUSE request and reply (and every read/write payload) crosses QEMU: the
//! guest client writes requests into guest memory, the host reads them from the
//! shared mapping, and the host writes replies back into memory the guest reads
//! back.
//!
//! The in-memory run (`prog23`) times three workloads with the guest's clock
//! and leaves the tick counts in the control page:
//!   - host->guest: the guest reads 1 MiB chunks from a 64 MiB host file and
//!     copies/verifies every byte of each reply.
//!   - guest->host: the guest writes 1 MiB chunks to a 64 MiB host file.
//!   - many entries: the guest creates files in one host directory.
//!
//! The real-filesystem write run (`prog24`) serves a second guest with a
//! minimal `FsService` whose WRITE handler does `pwrite` to a real host file
//! under the benchmark's temp directory. The file is bounded to 16 MiB and
//! reused offsets.
//!
//! The real-filesystem read run (`prog25`) first writes a bounded 16 MiB file
//! on the host and drops its in-memory buffer, then serves every FUSE_READ with
//! an actual positional read from that host file. The temp directory (including
//! the shared RAM files and both host files) is deleted on every exit path.
//!
//! The same three in-memory workloads and the real-filesystem write/read pair
//! are also run through the `dnu/user` tag-wired std.Io adapter (`prog27`),
//! using a tagged `dev_virtio` mount in the launch handoff. The summary prints
//! both sets of rates and the std.Io/old ratio for each workload.
//!
//! Run with `zig build dnu-bench` (or `zig build virtiofs-bench` for just this
//! one). The benchmark always builds ReleaseFast, regardless of the top-level
//! `-Doptimize`, so the numbers measure the code under test rather than Debug
//! safety checks and unoptimized memory copies.

const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");

const boot_mod = @import("dnu/boot");
const launch_mod = @import("dnu/launch");
const virtio = @import("dnu/dev").virtio;
const virtiofs = @import("dnu/svc").virtiofs;
const boot_image = @import("boot_image");
const boot_image_amd64 = @import("boot_image_amd64");
const boot_image_arm64 = @import("boot_image_arm64");
const user_guest = @import("user_guest");
const user_guest_amd64 = @import("user_guest_amd64");
const user_guest_arm64 = @import("user_guest_arm64");
const elf_mod = @import("elf");
const mach = @import("dnu/mach");

/// These layout and control constants must match `testdata/prog23.zig`,
/// `testdata/prog24.zig`, `testdata/prog25.zig`, and `testdata/prog27.zig`.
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
    mode: u32 = 0,
    _pad: [20]u8 = @splat(0),
};

const chunk_len: usize = 1 << 20;

fn patternByte(i: usize) u8 {
    return @truncate(i *% 37 +% 11);
}

/// The host boot image constants mirror the dnu integration harness.
const page_bytes: u64 = 4096;
const stack_top: u64 = 0x2_0000_0000;
const stack_pages: u64 = 2048;
const cfg_va: u64 = 0x5_0000_0000;
const scenario_max: u64 = 8 << 20;

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const alloc = gpa_state.allocator();

    const rt = try zio.Runtime.init(alloc, .{
        .executors = .auto,
        .enable_main_executor = false,
    });
    defer rt.deinit();
    const io = rt.io();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var random_bytes: [8]u8 = undefined;
    std.Io.random(io, &random_bytes);
    var suffix_buf: [16]u8 = undefined;
    const suffix = std.base64.url_safe_no_pad.Encoder.encode(&suffix_buf, &random_bytes);
    const tmp_path = try std.fmt.allocPrint(arena, "/tmp/dnu-virtiofs-bench-{s}", .{suffix});
    const tmp = std.Io.Dir.cwd().createDirPathOpen(io, tmp_path, .{
        .open_options = .{ .iterate = true },
    }) catch |err| {
        std.debug.print("virtiofs: cannot create temp dir {s}: {s}\n", .{ tmp_path, @errorName(err) });
        return err;
    };
    defer {
        tmp.close(io);
        std.Io.Dir.cwd().deleteTree(io, tmp_path) catch |err| {
            std.debug.print("virtiofs: cleanup of {s} failed: {s}\n", .{ tmp_path, @errorName(err) });
        };
    }

    const arch = nativeArch();
    const accelerated = boot_mod.kvmAvailable(io);

    // The in-memory service benchmarks both data directions and entries.
    var mem = try virtiofs.Memory.init(alloc);
    defer mem.deinit();
    const mem_control = Control{
        .read_iters = if (accelerated) 1024 else 16,
        .write_iters = if (accelerated) 1024 else 16,
        .entry_count = if (accelerated) 50_000 else 2_000,
        .file_chunks = if (accelerated) 64 else 2,
    };
    const mem_res = try runGuest(
        io,
        alloc,
        arena,
        tmp,
        tmp_path,
        "ram-mem.bin",
        nativeGuest("prog23"),
        arch,
        accelerated,
        mem_control,
        mem.service(),
        false,
    );

    // The real-filesystem service writes through to a real host file under the
    // temp directory, bounded to 16 MiB and deleted with the directory.
    var fs_service = FsService{ .io = io, .dir = tmp, .file_name = "output.bin" };
    defer fs_service.deinit();
    const fs_write_iters: u64 = if (accelerated) 512 else 16;
    const fs_chunks: u64 = if (accelerated) 16 else 2;
    const fs_control = Control{
        .write_iters = fs_write_iters,
        .file_chunks = fs_chunks,
    };
    const fs_res = try runGuest(
        io,
        alloc,
        arena,
        tmp,
        tmp_path,
        "ram-fs.bin",
        nativeGuest("prog24"),
        arch,
        accelerated,
        fs_control,
        fs_service.service(),
        false,
    );
    fs_service.close();

    // Check the real host file contains the last written payload, then remove
    // it so only one bounded host file exists at a time.
    {
        const last_i = fs_write_iters - 1;
        const last_off = (last_i % fs_chunks) * chunk_len;
        var check_buf: [16]u8 = undefined;
        var out_file = try tmp.openFile(io, fs_service.file_name, .{ .mode = .read_only });
        defer out_file.close(io);
        const got = out_file.readPositionalAll(io, &check_buf, last_off) catch return error.VerifyReadFailed;
        if (got != check_buf.len or check_buf[0] != @as(u8, @truncate(last_i *% 29 +% 3))) {
            return error.BadWriteData;
        }
    }
    tmp.deleteFile(io, fs_service.file_name) catch {};

    // The real-filesystem read service starts from a file already written to
    // the host temp directory; after prepareReadFile the host keeps only the
    // open file handle, not the data in memory, and each FUSE_READ does a real
    // positional read from the host filesystem into the guest's reply buffer.
    var read_service = FsService{ .io = io, .dir = tmp, .file_name = "source.bin" };
    defer read_service.deinit();
    const fs_read_iters: u64 = if (accelerated) 1024 else 16;
    const fs_read_chunks: u64 = if (accelerated) 16 else 2;
    try read_service.prepareReadFile(alloc, fs_read_chunks);
    const read_control = Control{
        .read_iters = fs_read_iters,
        .file_chunks = fs_read_chunks,
    };
    const read_res = try runGuest(
        io,
        alloc,
        arena,
        tmp,
        tmp_path,
        "ram-read.bin",
        nativeGuest("prog25"),
        arch,
        accelerated,
        read_control,
        read_service.service(),
        false,
    );
    read_service.close();
    tmp.deleteFile(io, read_service.file_name) catch {};

    // The same three workloads through dnu/user's tag-wired std.Io adapter.
    var mem_user = try virtiofs.Memory.init(alloc);
    defer mem_user.deinit();
    var mem_user_control = mem_control;
    mem_user_control.mode = 0;
    const mem_user_res = try runGuest(
        io,
        alloc,
        arena,
        tmp,
        tmp_path,
        "ram-user-mem.bin",
        nativeGuest("prog27"),
        arch,
        accelerated,
        mem_user_control,
        mem_user.service(),
        true,
    );

    var fs_user_service = FsService{ .io = io, .dir = tmp, .file_name = "output.bin" };
    defer fs_user_service.deinit();
    var fs_user_control = fs_control;
    fs_user_control.mode = 1;
    const fs_user_res = try runGuest(
        io,
        alloc,
        arena,
        tmp,
        tmp_path,
        "ram-user-fs.bin",
        nativeGuest("prog27"),
        arch,
        accelerated,
        fs_user_control,
        fs_user_service.service(),
        true,
    );
    fs_user_service.close();
    {
        const last_i = fs_write_iters - 1;
        const last_off = (last_i % fs_chunks) * chunk_len;
        var check_buf: [16]u8 = undefined;
        var out_file = try tmp.openFile(io, fs_user_service.file_name, .{ .mode = .read_only });
        defer out_file.close(io);
        const got = out_file.readPositionalAll(io, &check_buf, last_off) catch return error.VerifyReadFailed;
        if (got != check_buf.len or check_buf[0] != @as(u8, @truncate(last_i *% 29 +% 3))) {
            return error.BadWriteData;
        }
    }
    tmp.deleteFile(io, fs_user_service.file_name) catch {};

    var read_user_service = FsService{ .io = io, .dir = tmp, .file_name = "source.bin" };
    defer read_user_service.deinit();
    try read_user_service.prepareReadFile(alloc, fs_read_chunks);
    var read_user_control = read_control;
    read_user_control.mode = 2;
    const read_user_res = try runGuest(
        io,
        alloc,
        arena,
        tmp,
        tmp_path,
        "ram-user-read.bin",
        nativeGuest("prog27"),
        arch,
        accelerated,
        read_user_control,
        read_user_service.service(),
        true,
    );
    read_user_service.close();
    tmp.deleteFile(io, read_user_service.file_name) catch {};

    const mem_read_ms = ticksToMs(io, mem_res.read_ticks, arch, accelerated);
    const mem_write_ms = ticksToMs(io, mem_res.write_ticks, arch, accelerated);
    const mem_entry_ms = ticksToMs(io, mem_res.entry_ticks, arch, accelerated);
    const fs_write_ms = ticksToMs(io, fs_res.write_ticks, arch, accelerated);
    const fs_read_ms = ticksToMs(io, read_res.read_ticks, arch, accelerated);
    const user_mem_read_ms = ticksToMs(io, mem_user_res.read_ticks, arch, accelerated);
    const user_mem_write_ms = ticksToMs(io, mem_user_res.write_ticks, arch, accelerated);
    const user_mem_entry_ms = ticksToMs(io, mem_user_res.entry_ticks, arch, accelerated);
    const user_fs_write_ms = ticksToMs(io, fs_user_res.write_ticks, arch, accelerated);
    const user_fs_read_ms = ticksToMs(io, read_user_res.read_ticks, arch, accelerated);
    if (mem_read_ms <= 0 or mem_write_ms <= 0 or mem_entry_ms <= 0 or fs_write_ms <= 0 or fs_read_ms <= 0 or
        user_mem_read_ms <= 0 or user_mem_write_ms <= 0 or user_mem_entry_ms <= 0 or user_fs_write_ms <= 0 or user_fs_read_ms <= 0)
        return error.ZeroDuration;

    const mib = 1024.0 * 1024.0;
    const mem_read_rate = @as(f64, @floatFromInt(mem_res.read_bytes)) / mib / (mem_read_ms / 1000.0);
    const mem_write_rate = @as(f64, @floatFromInt(mem_res.write_bytes)) / mib / (mem_write_ms / 1000.0);
    const mem_entry_rate = @as(f64, @floatFromInt(mem_res.entries)) / (mem_entry_ms / 1000.0);
    const fs_write_rate = @as(f64, @floatFromInt(fs_res.write_bytes)) / mib / (fs_write_ms / 1000.0);
    const fs_read_rate = @as(f64, @floatFromInt(read_res.read_bytes)) / mib / (fs_read_ms / 1000.0);
    const user_mem_read_rate = @as(f64, @floatFromInt(mem_user_res.read_bytes)) / mib / (user_mem_read_ms / 1000.0);
    const user_mem_write_rate = @as(f64, @floatFromInt(mem_user_res.write_bytes)) / mib / (user_mem_write_ms / 1000.0);
    const user_mem_entry_rate = @as(f64, @floatFromInt(mem_user_res.entries)) / (user_mem_entry_ms / 1000.0);
    const user_fs_write_rate = @as(f64, @floatFromInt(fs_user_res.write_bytes)) / mib / (user_fs_write_ms / 1000.0);
    const user_fs_read_rate = @as(f64, @floatFromInt(read_user_res.read_bytes)) / mib / (user_fs_read_ms / 1000.0);

    std.debug.print("virtiofs qemu [{s}, {s}, {s}]\n", .{
        @tagName(arch),
        if (accelerated) "kvm" else "tcg",
        @tagName(builtin.mode),
    });
    std.debug.print("  host->guest    {d:>8.1} MiB/s   ({d} MiB, {d} B chunks, {d:.1} ms)\n", .{
        mem_read_rate,
        @as(f64, @floatFromInt(mem_res.read_bytes)) / mib,
        chunk_len,
        mem_read_ms,
    });
    std.debug.print("  guest->host    {d:>8.1} MiB/s   ({d} MiB, {d} B chunks, {d:.1} ms)\n", .{
        mem_write_rate,
        @as(f64, @floatFromInt(mem_res.write_bytes)) / mib,
        chunk_len,
        mem_write_ms,
    });
    std.debug.print("  create entries {d:>8.1} entries/s ({d} entries, {d:.1} ms)\n", .{
        mem_entry_rate,
        mem_res.entries,
        mem_entry_ms,
    });

    std.debug.print("virtiofs real-fs write qemu [{s}, {s}, {s}]\n", .{
        @tagName(arch),
        if (accelerated) "kvm" else "tcg",
        @tagName(builtin.mode),
    });
    std.debug.print("  guest->host    {d:>8.1} MiB/s   ({d} MiB, {d} B chunks, {d:.1} ms)\n", .{
        fs_write_rate,
        @as(f64, @floatFromInt(fs_res.write_bytes)) / mib,
        chunk_len,
        fs_write_ms,
    });

    std.debug.print("virtiofs real-fs read qemu [{s}, {s}, {s}]\n", .{
        @tagName(arch),
        if (accelerated) "kvm" else "tcg",
        @tagName(builtin.mode),
    });
    std.debug.print("  host->guest    {d:>8.1} MiB/s   ({d} MiB, {d} B chunks, {d:.1} ms)\n", .{
        fs_read_rate,
        @as(f64, @floatFromInt(read_res.read_bytes)) / mib,
        chunk_len,
        fs_read_ms,
    });

    std.debug.print("virtiofs std.Io (dnu/user) qemu [{s}, {s}, {s}]\n", .{
        @tagName(arch),
        if (accelerated) "kvm" else "tcg",
        @tagName(builtin.mode),
    });
    std.debug.print("  host->guest    {d:>8.1} MiB/s   ({d} MiB, {d} B chunks, {d:.1} ms)\n", .{
        user_mem_read_rate,
        @as(f64, @floatFromInt(mem_user_res.read_bytes)) / mib,
        chunk_len,
        user_mem_read_ms,
    });
    std.debug.print("  guest->host    {d:>8.1} MiB/s   ({d} MiB, {d} B chunks, {d:.1} ms)\n", .{
        user_mem_write_rate,
        @as(f64, @floatFromInt(mem_user_res.write_bytes)) / mib,
        chunk_len,
        user_mem_write_ms,
    });
    std.debug.print("  create entries {d:>8.1} entries/s ({d} entries, {d:.1} ms)\n", .{
        user_mem_entry_rate,
        mem_user_res.entries,
        user_mem_entry_ms,
    });
    std.debug.print("virtiofs std.Io real-fs write qemu [{s}, {s}, {s}]\n", .{
        @tagName(arch),
        if (accelerated) "kvm" else "tcg",
        @tagName(builtin.mode),
    });
    std.debug.print("  guest->host    {d:>8.1} MiB/s   ({d} MiB, {d} B chunks, {d:.1} ms)\n", .{
        user_fs_write_rate,
        @as(f64, @floatFromInt(fs_user_res.write_bytes)) / mib,
        chunk_len,
        user_fs_write_ms,
    });
    std.debug.print("virtiofs std.Io real-fs read qemu [{s}, {s}, {s}]\n", .{
        @tagName(arch),
        if (accelerated) "kvm" else "tcg",
        @tagName(builtin.mode),
    });
    std.debug.print("  host->guest    {d:>8.1} MiB/s   ({d} MiB, {d} B chunks, {d:.1} ms)\n", .{
        user_fs_read_rate,
        @as(f64, @floatFromInt(read_user_res.read_bytes)) / mib,
        chunk_len,
        user_fs_read_ms,
    });

    std.debug.print("virtiofs comparison: virtiofs.Client -> std.Io (ratio std.Io/old)\n", .{});
    std.debug.print("  host->guest    old {d:>8.1} MiB/s   std.Io {d:>8.1} MiB/s   {d:>5.2}x\n", .{
        mem_read_rate,
        user_mem_read_rate,
        user_mem_read_rate / mem_read_rate,
    });
    std.debug.print("  guest->host    old {d:>8.1} MiB/s   std.Io {d:>8.1} MiB/s   {d:>5.2}x\n", .{
        mem_write_rate,
        user_mem_write_rate,
        user_mem_write_rate / mem_write_rate,
    });
    std.debug.print("  create entries old {d:>8.1} ent/s   std.Io {d:>8.1} ent/s   {d:>5.2}x\n", .{
        mem_entry_rate,
        user_mem_entry_rate,
        user_mem_entry_rate / mem_entry_rate,
    });
    std.debug.print("  real-fs write  old {d:>8.1} MiB/s   std.Io {d:>8.1} MiB/s   {d:>5.2}x\n", .{
        fs_write_rate,
        user_fs_write_rate,
        user_fs_write_rate / fs_write_rate,
    });
    std.debug.print("  real-fs read   old {d:>8.1} MiB/s   std.Io {d:>8.1} MiB/s   {d:>5.2}x\n", .{
        fs_read_rate,
        user_fs_read_rate,
        user_fs_read_rate / fs_read_rate,
    });
}

/// runGuest boots `guest_elf` as PID 1 under QEMU with a fresh shared RAM file
/// and serves its virtiofs ring until the guest publishes its control results.
fn runGuest(
    io: std.Io,
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    tmp: std.Io.Dir,
    tmp_path: []const u8,
    ram_name: []const u8,
    guest_elf: []const u8,
    arch: boot_mod.Arch,
    accelerated: bool,
    control_init: Control,
    service: virtiofs.Service,
    tagged_fs: bool,
) !Control {
    _ = accelerated;
    const ram_bytes: u64 = boot_mod.default_ram;
    const cfg = boot_mod.archConfig(arch);

    {
        var f = try tmp.createFile(io, ram_name, .{ .truncate = true });
        defer f.close(io);
        try f.setLength(io, ram_bytes);
    }
    var ram_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ram_path_len = try tmp.realPathFile(io, ram_name, &ram_path_buf);
    const ram_path = try arena.dupe(u8, ram_path_buf[0..ram_path_len]);

    var scenario_buf: [header_bytes]u8 align(page_bytes) = @splat(0);
    const ctrl_init: *Control = @ptrCast(@alignCast(&scenario_buf));
    ctrl_init.* = control_init;
    ctrl_init.delta = @as(i64, @intCast(cfg.scenario_addr)) - @as(i64, @intCast(scenario_va));

    const serial_arg = try std.fmt.allocPrint(arena, "file:{s}/serial-{s}.txt", .{ tmp_path, ram_name });
    const image = try imageFromProgram(arena, guest_elf, &scenario_buf, tagged_fs);
    const boot_image_obj = try boot_mod.createBootImage(nativeKernel(), image, .{
        .arch = arch,
        .serial = serial_arg,
        .ram_bytes = ram_bytes,
        .shared_ram = ram_path,
    });
    const qemu = try qemuExe(arena, arch);
    const argv = try boot_image_obj.qemuArgs(arena, tmp, io, qemu);

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var child_alive = true;
    errdefer if (child_alive) {
        child.kill(io);
        _ = child.wait(io) catch {};
    };

    const ram_file = try tmp.openFile(io, ram_name, .{ .mode = .read_write });
    defer ram_file.close(io);
    const ram = std.posix.mmap(null, @intCast(ram_bytes), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, ram_file.handle, 0) catch return error.MmapFailed;
    defer std.posix.munmap(ram);

    const control_off: usize = @intCast(cfg.scenario_addr - cfg.ram_base);
    const ctrl: *Control = @ptrCast(@alignCast(ram[control_off..].ptr));

    // Wait until QEMU's loader has written the scenario page into shared RAM.
    const startup = std.Io.Timestamp.now(io, .awake);
    while (@atomicLoad(u32, &ctrl.magic, .acquire) != magic) {
        if (startup.untilNow(io, .awake).nanoseconds >= 30_000_000_000) {
            child.kill(io);
            _ = child.wait(io) catch {};
            child_alive = false;
            const serial = readSerial(alloc, io, tmp, ram_name);
            defer alloc.free(serial);
            std.debug.print("virtiofs: guest never started:\n{s}\n", .{serial});
            return error.GuestTimeout;
        }
        std.atomic.spinLoopHint();
    }

    const ring_off: usize = @intCast(cfg.scenario_addr + header_bytes - cfg.ram_base);
    const ring_mem = ram[ring_off..][0..virtio.Queue.size(virtiofs.Layout.num)];
    var server = try virtiofs.Server.initInRam(
        service,
        ring_mem,
        virtiofs.Layout.num,
        ram,
        cfg.ram_base,
    );

    // Serve the guest's requests until it publishes the results and sets done.
    while (@atomicLoad(u32, &ctrl.done, .acquire) == 0) {
        if (startup.untilNow(io, .awake).nanoseconds >= 30_000_000_000) {
            child.kill(io);
            _ = child.wait(io) catch {};
            child_alive = false;
            const serial = readSerial(alloc, io, tmp, ram_name);
            defer alloc.free(serial);
            std.debug.print("virtiofs: guest timed out:\n{s}\n", .{serial});
            return error.GuestTimeout;
        }
        _ = server.tryServeOne(io);
    }

    const term = child.wait(io) catch |err| {
        child_alive = false;
        const serial = readSerial(alloc, io, tmp, ram_name);
        defer alloc.free(serial);
        std.debug.print("virtiofs: qemu wait failed ({s}):\n{s}\n", .{ @errorName(err), serial });
        return err;
    };
    child_alive = false;
    const serial = readSerial(alloc, io, tmp, ram_name);
    defer alloc.free(serial);

    const exited_ok = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!exited_ok) {
        std.debug.print("virtiofs: qemu term {any}:\n{s}\n", .{ term, serial });
        return error.QemuFailed;
    }
    if (ctrl.status != 0) {
        std.debug.print("virtiofs: guest failed status=0x{x}:\n{s}\n", .{ ctrl.status, serial });
        return error.GuestFailed;
    }
    return ctrl.*;
}

/// FsService is the minimal virtiofs host service for the real-filesystem
/// write benchmark: it creates one file in the benchmark's temp directory and
/// writes every FUSE_WRITE directly to it with a positional write.
const FsService = struct {
    io: std.Io,
    dir: std.Io.Dir,
    file_name: []const u8,
    file: ?std.Io.File = null,
    fh: u64 = 1,
    read_only: bool = false,
    size: u64 = 0,

    fn deinit(self: *FsService) void {
        self.close();
    }

    fn close(self: *FsService) void {
        if (self.file) |f| {
            f.close(self.io);
            self.file = null;
        }
    }

    /// prepareReadFile writes the pattern file on the real host filesystem,
    /// drops the host-side data buffer, and opens the file for positional reads.
    fn prepareReadFile(self: *FsService, alloc: std.mem.Allocator, file_chunks: u64) !void {
        const buf = try alloc.alloc(u8, chunk_len);
        defer {
            @memset(buf, 0);
            alloc.free(buf);
        }
        for (buf, 0..) |*b, i| b.* = patternByte(i);
        {
            var f = try self.dir.createFile(self.io, self.file_name, .{ .truncate = true });
            defer f.close(self.io);
            var c: u64 = 0;
            while (c < file_chunks) : (c += 1) {
                try f.writePositionalAll(self.io, buf, c * chunk_len);
            }
        }
        self.file = try self.dir.openFile(self.io, self.file_name, .{ .mode = .read_only });
        self.read_only = true;
        self.size = file_chunks * chunk_len;
    }

    fn service(self: *FsService) virtiofs.Service {
        return .init(self, &vtable);
    }

    const vtable = virtiofs.Service.VTable{
        .destroy = destroyFn,
        .lookup = lookupFn,
        .forget = forgetFn,
        .getattr = getattrFn,
        .setattr = setattrFn,
        .readlink = readlinkFn,
        .symlink = symlinkFn,
        .mknod = mknodFn,
        .mkdir = mkdirFn,
        .unlink = unlinkFn,
        .rmdir = rmdirFn,
        .rename = renameFn,
        .link = linkFn,
        .open = openFn,
        .opendir = opendirFn,
        .read = readFn,
        .write = writeFn,
        .readdir = readdirFn,
        .release = releaseFn,
        .releasedir = releasedirFn,
        .flush = flushFn,
        .fsync = fsyncFn,
        .statfs = statfsFn,
        .access = accessFn,
        .create = createFn,
        .lseek = lseekFn,
        .fallocate = fallocateFn,
    };

    fn fs(ctx: ?*anyopaque) *FsService {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn destroyFn(ctx: ?*anyopaque) i32 {
        fs(ctx).close();
        return 0;
    }
    fn lookupFn(ctx: ?*anyopaque, parent: u64, name: []const u8, out: *virtiofs.EntryOut) i32 {
        const self = fs(ctx);
        if (parent != virtiofs.root_nodeid or !std.mem.eql(u8, name, self.file_name))
            return virtiofs.Errno.noent;
        if (self.file == null) return virtiofs.Errno.noent;
        const attr = virtiofs.Attr{
            .ino = 2,
            .size = self.size,
            .mode = 0o100644,
            .nlink = 1,
            .blksize = 4096,
        };
        out.* = .{ .nodeid = 2, .attr = attr };
        return 0;
    }
    fn forgetFn(ctx: ?*anyopaque, nodeid: u64, nlookup: u64) void {
        _ = ctx;
        _ = nodeid;
        _ = nlookup;
    }
    fn getattrFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.GetattrIn, out: *virtiofs.AttrOut) i32 {
        _ = in;
        const self = fs(ctx);
        var attr: virtiofs.Attr = .{ .ino = nodeid, .blksize = 4096 };
        if (nodeid == virtiofs.root_nodeid) {
            attr.mode = 0o040755;
            attr.nlink = 2;
        } else if (self.file != null and nodeid == 2) {
            attr.mode = 0o100644;
            attr.size = self.size;
        } else return virtiofs.Errno.noent;
        out.* = .{ .attr = attr };
        return 0;
    }
    fn setattrFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.SetattrIn, out: *virtiofs.AttrOut) i32 {
        _ = ctx;
        _ = nodeid;
        _ = in;
        _ = out;
        return virtiofs.Errno.opnotsupp;
    }
    fn readlinkFn(ctx: ?*anyopaque, nodeid: u64, out: []u8) i32 {
        _ = ctx;
        _ = nodeid;
        _ = out;
        return virtiofs.Errno.inval;
    }
    fn symlinkFn(ctx: ?*anyopaque, parent: u64, name: []const u8, target: []const u8, out: *virtiofs.EntryOut) i32 {
        _ = ctx;
        _ = parent;
        _ = name;
        _ = target;
        _ = out;
        return virtiofs.Errno.opnotsupp;
    }
    fn mknodFn(ctx: ?*anyopaque, parent: u64, in: *const virtiofs.MknodIn, name: []const u8, out: *virtiofs.EntryOut) i32 {
        _ = ctx;
        _ = parent;
        _ = in;
        _ = name;
        _ = out;
        return virtiofs.Errno.opnotsupp;
    }
    fn mkdirFn(ctx: ?*anyopaque, parent: u64, in: *const virtiofs.MkdirIn, name: []const u8, out: *virtiofs.EntryOut) i32 {
        _ = ctx;
        _ = parent;
        _ = in;
        _ = name;
        _ = out;
        return virtiofs.Errno.opnotsupp;
    }
    fn unlinkFn(ctx: ?*anyopaque, parent: u64, name: []const u8) i32 {
        _ = ctx;
        _ = parent;
        _ = name;
        return virtiofs.Errno.opnotsupp;
    }
    fn rmdirFn(ctx: ?*anyopaque, parent: u64, name: []const u8) i32 {
        _ = ctx;
        _ = parent;
        _ = name;
        return virtiofs.Errno.opnotsupp;
    }
    fn renameFn(ctx: ?*anyopaque, parent: u64, name: []const u8, newparent: u64, newname: []const u8, flags: u32) i32 {
        _ = ctx;
        _ = parent;
        _ = name;
        _ = newparent;
        _ = newname;
        _ = flags;
        return virtiofs.Errno.opnotsupp;
    }
    fn linkFn(ctx: ?*anyopaque, nodeid: u64, newparent: u64, name: []const u8, out: *virtiofs.EntryOut) i32 {
        _ = ctx;
        _ = nodeid;
        _ = newparent;
        _ = name;
        _ = out;
        return virtiofs.Errno.opnotsupp;
    }
    fn openFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.OpenIn, out: *virtiofs.OpenOut) i32 {
        _ = in;
        const self = fs(ctx);
        if (nodeid != 2) return virtiofs.Errno.noent;
        if (self.file == null) return virtiofs.Errno.badf;
        out.* = .{ .fh = self.fh };
        return 0;
    }
    fn opendirFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.OpenIn, out: *virtiofs.OpenOut) i32 {
        _ = ctx;
        _ = nodeid;
        _ = in;
        _ = out;
        return virtiofs.Errno.opnotsupp;
    }
    fn readFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.ReadIn, out: []u8) i32 {
        const self = fs(ctx);
        if (!self.read_only) return virtiofs.Errno.opnotsupp;
        if (nodeid != 2) return virtiofs.Errno.noent;
        if (in.fh != self.fh) return virtiofs.Errno.badf;
        const f = self.file orelse return virtiofs.Errno.badf;
        const cap = @min(@as(usize, in.size), out.len);
        const n = f.readPositionalAll(self.io, out[0..cap], in.offset) catch return virtiofs.Errno.io;
        return @intCast(n);
    }
    fn writeFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.WriteIn, data: []const u8, out: *virtiofs.WriteOut) i32 {
        const self = fs(ctx);
        if (self.read_only) return virtiofs.Errno.rofs;
        if (nodeid != 2) return virtiofs.Errno.noent;
        const f = self.file orelse return virtiofs.Errno.badf;
        if (in.fh != self.fh) return virtiofs.Errno.badf;
        f.writePositionalAll(self.io, data, in.offset) catch return virtiofs.Errno.io;
        self.size = @max(self.size, in.offset + data.len);
        out.* = .{ .size = @intCast(data.len) };
        return 0;
    }
    fn readdirFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.ReadIn, out: []u8) i32 {
        _ = ctx;
        _ = nodeid;
        _ = in;
        _ = out;
        return virtiofs.Errno.opnotsupp;
    }
    fn releaseFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.ReleaseIn) i32 {
        _ = nodeid;
        const self = fs(ctx);
        if (in.fh == self.fh) self.close();
        return 0;
    }
    fn releasedirFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.ReleaseIn) i32 {
        return releaseFn(ctx, nodeid, in);
    }
    fn flushFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.FlushIn) i32 {
        _ = ctx;
        _ = nodeid;
        _ = in;
        return 0;
    }
    fn fsyncFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.FsyncIn) i32 {
        _ = nodeid;
        _ = in;
        const self = fs(ctx);
        if (self.file) |f| f.sync(self.io) catch return virtiofs.Errno.io;
        return 0;
    }
    fn statfsFn(ctx: ?*anyopaque, nodeid: u64, out: *virtiofs.StatfsOut) i32 {
        _ = ctx;
        _ = nodeid;
        out.* = .{};
        return 0;
    }
    fn accessFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.AccessIn) i32 {
        _ = ctx;
        _ = nodeid;
        _ = in;
        return 0;
    }
    fn createFn(ctx: ?*anyopaque, parent: u64, in: *const virtiofs.CreateIn, name: []const u8, out: *virtiofs.CreateOut) i32 {
        _ = in;
        const self = fs(ctx);
        if (self.read_only) return virtiofs.Errno.rofs;
        if (parent != virtiofs.root_nodeid) return virtiofs.Errno.noent;
        if (!std.mem.eql(u8, name, self.file_name)) return virtiofs.Errno.inval;
        self.close();
        const file = self.dir.createFile(self.io, self.file_name, .{ .truncate = true }) catch return virtiofs.Errno.io;
        self.file = file;
        self.size = 0;
        const attr = virtiofs.Attr{
            .ino = 2,
            .mode = 0o100644,
            .nlink = 1,
            .blksize = 4096,
        };
        out.* = .{
            .entry = .{ .nodeid = 2, .attr = attr },
            .open = .{ .fh = self.fh },
        };
        return 0;
    }
    fn lseekFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.LseekIn, out: *virtiofs.LseekOut) i32 {
        _ = ctx;
        _ = nodeid;
        _ = in;
        _ = out;
        return virtiofs.Errno.opnotsupp;
    }
    fn fallocateFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.FallocateIn) i32 {
        _ = ctx;
        _ = nodeid;
        _ = in;
        return virtiofs.Errno.opnotsupp;
    }
};

fn hostTsc() u64 {
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile (
            \\ rdtsc
            \\ shlq $32, %%rdx
            \\ orq %%rdx, %%rax
            : [v] "={rax}" (-> u64),
            :
            : .{ .rdx = true }),
        else => 0,
    };
}

fn hostTscHz(io: std.Io) f64 {
    var best: f64 = 0;
    for (0..3) |_| {
        const t0 = hostTsc();
        const n0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
        var n1 = n0;
        while (n1 - n0 < 20_000_000) n1 = std.Io.Timestamp.now(io, .awake).nanoseconds;
        const t1 = hostTsc();
        const hz = @as(f64, @floatFromInt(t1 - t0)) * 1e9 / @as(f64, @floatFromInt(n1 - n0));
        if (hz > best) best = hz;
    }
    return best;
}

fn ticksToMs(io: std.Io, ticks: u64, arch: boot_mod.Arch, accelerated: bool) f64 {
    return switch (arch) {
        .amd64 => if (accelerated)
            @as(f64, @floatFromInt(ticks)) * 1000.0 / hostTscHz(io)
        else
            @as(f64, @floatFromInt(ticks)) / 1_000_000.0,
        .riscv64 => @as(f64, @floatFromInt(ticks)) / 10_000.0,
        .arm64 => @as(f64, @floatFromInt(ticks)) / 1_000_000.0,
    };
}

fn readSerial(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, ram_name: []const u8) []u8 {
    var name_buf: [128]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "serial-{s}.txt", .{ram_name}) catch return alloc.alloc(u8, 0) catch unreachable;
    return dir.readFileAlloc(io, name, alloc, .unlimited) catch alloc.alloc(u8, 0) catch unreachable;
}

fn nativeArch() boot_mod.Arch {
    return switch (builtin.cpu.arch) {
        .x86_64 => .amd64,
        .aarch64 => .arm64,
        .riscv64 => .riscv64,
        else => @compileError("virtiofs: no native boot architecture"),
    };
}

fn nativeKernel() []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => boot_image_amd64.elf,
        .aarch64 => boot_image_arm64.elf,
        .riscv64 => boot_image.elf,
        else => @compileError("virtiofs: no native boot kernel"),
    };
}

fn nativeGuest(comptime name: []const u8) []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => @field(user_guest_amd64, name),
        .aarch64 => @field(user_guest_arm64, name),
        .riscv64 => @field(user_guest, name),
        else => @compileError("virtiofs: no native guest"),
    };
}

fn qemuExe(a: std.mem.Allocator, arch: boot_mod.Arch) ![]const u8 {
    const name = switch (arch) {
        .amd64 => "qemu-system-x86_64",
        .arm64 => "qemu-system-aarch64",
        .riscv64 => "qemu-system-riscv64",
    };
    if (std.c.getenv("WANT_QEMU")) |dir| {
        return std.fs.path.join(a, &.{ std.mem.span(dir), name });
    }
    return a.dupe(u8, name);
}

/// imageFromProgram is the native-arch counterpart of the test harness's
/// image builder: it lays the guest ELF and the scenario region the same way
/// the dnu integration tests boot a PID-1 userspace program.
fn imageFromProgram(a: std.mem.Allocator, elf_bytes: []const u8, scenario: ?[]const u8, tagged_fs: bool) !launch_mod.Image {
    const arch = nativeArch();
    const parsed = try elf_mod.parse(a, elf_bytes);
    const cfg = boot_mod.archConfig(arch);

    var blob: std.ArrayListUnmanaged(u8) = .empty;
    var mounts: std.ArrayListUnmanaged(launch_mod.Mount) = .empty;
    const Patch = struct { slot: usize, off: u64, len: u64 };
    var patches: std.ArrayListUnmanaged(Patch) = .empty;

    for (parsed.segments) |seg| {
        const head = seg.vaddr & (page_bytes - 1);
        const dst = seg.vaddr - head;
        try padTo(&blob, a, page_bytes);
        const off: u64 = @intCast(blob.items.len);
        try blob.appendNTimes(a, 0, @intCast(head));
        try blob.appendSlice(a, seg.bytes(elf_bytes));
        const len = std.mem.alignForward(u64, head + seg.memsz, page_bytes);
        try blob.appendNTimes(a, 0, @intCast(len - head - seg.filesz));
        try mounts.append(a, .{ .dst = dst, .len = @intCast(len / page_bytes), .src = .{ .mem = .{ .phys = off } } });
        try patches.append(a, .{ .slot = mounts.items.len - 1, .off = off, .len = len });
    }

    var scenario_len: u64 = 0;
    if (scenario) |s| {
        if (s.len > scenario_max) return error.ScenarioTooLarge;
        if (tagged_fs) {
            const scenario_pages: u64 = @max(1, (s.len + page_bytes - 1) / page_bytes);
            scenario_len = scenario_pages * page_bytes;
            try mounts.append(a, .{ .dst = scenario_va, .len = @intCast(scenario_pages), .src = .{ .seeded = .{ .phys = cfg.scenario_addr, .data = s } } });
        } else {
            scenario_len = scenario_max;
            try mounts.append(a, .{ .dst = scenario_va, .len = @intCast(scenario_max / page_bytes), .src = .{ .seeded = .{ .phys = cfg.scenario_addr, .data = s } } });
        }
    }
    if (tagged_fs) {
        const fs_va = scenario_va + header_bytes;
        const fs_phys = cfg.scenario_addr + header_bytes;
        const fs_pages: u32 = @intCast(std.mem.alignForward(u64, virtiofs.Layout.total, page_bytes) / page_bytes);
        const tag = try launch_mod.virtiofsTag(a, fs_phys);
        const tags = try a.alloc([]const u8, 1);
        tags[0] = tag;
        try mounts.append(a, .{
            .dst = fs_va,
            .len = fs_pages,
            .src = .{ .dev_virtio = .{ .phys = fs_phys, .pages = fs_pages } },
            .tags = tags,
        });
    }

    const stack_len = stack_pages * page_bytes;
    try mounts.append(a, .{ .dst = stack_top - stack_len, .len = @intCast(stack_len / page_bytes), .src = .{ .fill = .{ .byte = 0 } } });
    try mounts.append(a, .{ .dst = boot_mod.memory_va, .len = boot_mod.memory_pages, .src = .{ .cap_mem = .{ .max_len = launch_mod.memory_slots } } });
    try mounts.append(a, .{ .dst = boot_mod.compute_va, .len = boot_mod.compute_pages, .src = .{ .cap_compute = .{ .max_len = boot_mod.compute_slots } } });
    try mounts.append(a, .{ .dst = boot_mod.ptt_va, .len = boot_mod.ptt_run_pages, .src = .{ .cap_ptt = .{ .max_len = boot_mod.ptt_slots } } });
    try mounts.append(a, .{ .dst = cfg_va, .len = 0, .src = .handoff });

    const image_bytes = std.mem.alignForward(u64, blob.items.len, page_bytes);
    const reserve: u64 = if (arch == .amd64) 4 << 20 else 0;
    const image_addr = cfg.ram_base + boot_mod.default_ram - reserve - image_bytes;
    for (patches.items) |p| {
        const bytes = blob.items[@intCast(p.off)..][0..@intCast(p.len)];
        mounts.items[p.slot].src = .{ .seeded = .{ .phys = image_addr + p.off, .data = bytes } };
    }

    const thread_bytes: []const u8 = switch (arch) {
        .riscv64 => blk: {
            const t = try a.create(mach.riscv64.Thread);
            @memset(std.mem.asBytes(t), 0);
            mach.riscv64.setEntry(t, parsed.entry, stack_top, cfg_va, scenario_va, scenario_len);
            break :blk std.mem.asBytes(t);
        },
        .amd64 => blk: {
            const t = try a.create(mach.amd64.Thread);
            @memset(std.mem.asBytes(t), 0);
            mach.amd64.setEntry(t, parsed.entry, stack_top, cfg_va, scenario_va, scenario_len);
            break :blk std.mem.asBytes(t);
        },
        .arm64 => blk: {
            const t = try a.create(mach.arm64.Thread);
            @memset(std.mem.asBytes(t), 0);
            mach.arm64.setEntry(t, parsed.entry, stack_top, cfg_va, scenario_va, scenario_len);
            break :blk std.mem.asBytes(t);
        },
    };

    return .{
        .thread = thread_bytes,
        .mounts = mounts.items,
    };
}

fn padTo(blob: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, align_to: u64) !void {
    const want = std.mem.alignForward(u64, blob.items.len, align_to);
    if (want > blob.items.len) try blob.appendNTimes(a, 0, @intCast(want - blob.items.len));
}
