//! user is the host driver behind `vm.amd64_u` / `vm.riscv64_u`: it boots the
//! dnu kernel with the task's ELF as PID 1 under QEMU, maps the service queues
//! the task names into guest RAM, and serves them from the want process.
//!
//! Guest RAM is a shared file (`memory-backend-file,share=on`): the host maps
//! the same pages QEMU does, so a `Mount`'s queue at a guest physical address
//! is a live slice the host reads and writes. Each `.fs` mount gets an
//! `Overlay` (a lazy `wantfs.Segment` lower plus a job-scratch upper) served by
//! an `fs.Server` on its own task; each `.http` mount gets an `http.Server`
//! backed by a `sys.http.HTTPClient` capability (`http.zig`). `.net` is not
//! implemented yet.
//!
//! The task's `config` is an opaque blob the host places in the boot's scenario
//! region. It is the caller's (the Spore `stdlib/linux`) contract with the
//! guest: the host never interprets it. The guest reads it, plus the queue
//! addresses, and drives the queues through the dnu service clients.

const std = @import("std");
const sys = @import("sys");
const stores = @import("stores");
const wantfs = @import("wantfs");
const svc = @import("dnu/svc");
const virtiofs = svc.virtiofs;
const http = svc.http;
const http_dev = @import("http.zig");
const overlay_mod = @import("fs.zig");
const boot = @import("dnu/boot");
const qemu = @import("qemu");
const boot_image = @import("boot_image");
const boot_image_amd64 = @import("boot_image_amd64");
const proc = @import("proc.zig");

/// MountKind names the service a mounted queue speaks. It is a tagged union so
/// it marshals as a Sum, matching the Spore binding's `#TaggedUnion`.
pub const MountKind = union(enum) {
    fs: void,
    net: void,
    /// http is a request/response HTTP device served through the
    /// `sys.http.HTTPClient` capability the port resolves to.
    http: sys.System.MycPort,
};

/// Mount is one service queue the guest reaches at guest physical `addr` for
/// `len` bytes. The address and length are the key: the host places its end of
/// the queue at the same physical address in the shared RAM. An `.fs` mount
/// also carries the read-only tree its filesystem serves.
pub const Mount = struct {
    addr: u64,
    len: u64,
    kind: MountKind,
    /// lower is the lazy stored tree an `.fs` queue serves, or null for an
    /// empty root.
    lower: ?wantfs.Segment = null,
};

/// UserTask is the input to a `vm.<arch>_u` op: an ELF to run as the dnu root
/// process, an opaque config blob for that ELF, and the service queues to map.
pub const UserTask = struct {
    program: wantfs.Segment,
    config: []const u8 = &.{},
    mounts: []const Mount = &.{},
};

/// Outcome is the result of one usermode run: the guest's exit status and the
/// captured output tree, or null when no filesystem was captured.
pub const Outcome = struct {
    exit_code: u8,
    output: ?wantfs.Segment,
};

/// runUser boots `task` under QEMU and serves its queues. It is the body of the
/// `vm.amd64_u` and `vm.riscv64_u` ops. It reports a failure to the vmm log, so
/// an early failure is not a silent one.
pub fn runUser(jc: *sys.Ctx, alloc: std.mem.Allocator, arch: qemu.Arch, task: UserTask) !Outcome {
    const vmm_log = jc.openLog(sys.logName("vmm")).file_writer.file;
    return runUserInner(jc, alloc, arch, task, vmm_log) catch |err| {
        logLine(vmm_log, "vm.*_u failed: {s}\n", .{@errorName(err)}) catch {};
        return err;
    };
}

fn runUserInner(jc: *sys.Ctx, alloc: std.mem.Allocator, arch: qemu.Arch, task: UserTask, vmm_log: std.Io.File) !Outcome {
    const io = jc.io;
    const ro = jc.store.ro();
    logLine(vmm_log, "vm.*_u: start arch={s}\n", .{@tagName(arch)}) catch {};

    const boot_arch: boot.Arch = switch (arch) {
        .amd64 => .amd64,
        .riscv64 => .riscv64,
        else => return error.UnsupportedArch,
    };
    const boot_elf: []const u8 = switch (arch) {
        .amd64 => boot_image_amd64.elf,
        .riscv64 => boot_image.elf,
        else => return error.UnsupportedArch,
    };

    const job_dir = try jc.dir();

    // Claim the guest's slice of the job budget: its RAM is the claimed memory.
    const budget = sys.executorClaim(jc.budget);
    try jc.claim(budget);
    defer jc.release(budget);
    // QEMU's `-m` is expressed in whole MiB, and `memory-backend-file` must
    // agree with it exactly, so round the budget down to a MiB boundary.
    const claimed: u64 = if (budget.memory == 0) boot.default_ram else budget.memory;
    const ram_bytes: u64 = std.mem.alignBackward(u64, claimed, 1 << 20);
    logLine(vmm_log, "vm.*_u: arch={s} ram={d}MiB\n", .{ @tagName(boot_arch), ram_bytes >> 20 }) catch {};

    const job_abs = try realDirPath(io, alloc, job_dir);

    // The host creates and sizes the RAM file; QEMU maps it MAP_SHARED, and the
    // host maps the same pages so the queues are shared live.
    const ram_rel = "ram.bin";
    {
        var f = try job_dir.createFile(io, ram_rel, .{ .truncate = true });
        defer f.close(io);
        try f.setLength(io, ram_bytes);
    }
    const ram_path = try std.fs.path.join(alloc, &.{ job_abs, ram_rel });

    // The PID 1 ELF is a flat file Segment; the boot places it at the top of
    // RAM. Read it into memory for the boot image.
    const program = try readFlat(io, alloc, ro, task.program);

    const image = try boot.createBootImage(boot_elf, program, .{
        .scenario = if (task.config.len == 0) null else task.config,
        .arch = boot_arch,
        .ram_bytes = ram_bytes,
        .shared_ram = ram_path,
    });

    const qemu_bin = try qemu.resolveBinary(alloc, io, arch, null);
    const argv = try image.qemuArgs(alloc, job_dir, io, qemu_bin);
    {
        var accel = false;
        for (argv) |arg| {
            if (std.mem.eql(u8, arg, "kvm")) accel = true;
        }
        logLine(vmm_log, "vm.*_u: kvm={}\n", .{accel}) catch {};
    }

    const child = proc.spawnChild(io, alloc, argv, vmm_log, vmm_log) catch |err| switch (err) {
        error.FileNotFound => return error.QemuNotFound,
        else => return err,
    };
    logLine(vmm_log, "vm.*_u: qemu pid={d}\n", .{child.pid}) catch {};
    // The child leads its own process group; register it so a cancelled job
    // kills QEMU. The wait below is a cancellation point.
    jc.kill_pgid().store(child.pid, .seq_cst);
    defer jc.kill_pgid().store(0, .seq_cst);

    const ram_file = try job_dir.openFile(io, ram_rel, .{ .mode = .read_write });
    defer ram_file.close(io);
    const ram = std.posix.mmap(null, @intCast(ram_bytes), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, ram_file.handle, 0) catch return error.MmapFailed;
    defer std.posix.munmap(ram);
    const ram_base = boot.archConfig(boot_arch).ram_base;

    // One overlay (and its FUSE service) per `.fs` mount, and one HTTP
    // service per `.http` mount. A `.net` mount is not implemented.
    var overlays: std.ArrayListUnmanaged(overlay_mod.Overlay) = .empty;
    var vfs_list: std.ArrayListUnmanaged(overlay_mod.Vfs) = .empty;
    var upper_dirs: std.ArrayListUnmanaged(std.Io.Dir) = .empty;
    const HttpMount = struct { region: []u8, client: *sys.http.HTTPClient };
    var http_mounts: std.ArrayListUnmanaged(HttpMount) = .empty;
    var out_abs: ?[]const u8 = null;
    for (task.mounts, 0..) |m, i| {
        if (m.addr < ram_base or m.addr + m.len > ram_base + ram_bytes) return error.MountOutOfRange;
        switch (m.kind) {
            .fs => {
                const name = try std.fmt.allocPrint(alloc, "fs-{d}", .{i});
                const dir = try job_dir.createDirPathOpen(io, name, .{ .open_options = .{ .iterate = true } });
                try upper_dirs.append(alloc, dir);
                if (out_abs == null) out_abs = try std.fs.path.join(alloc, &.{ job_abs, name });
                try overlays.append(alloc, try overlay_mod.Overlay.init(alloc, io, ro, m.lower, dir));
            },
            .net => return error.NetNotImplemented,
            .http => |port| {
                const region = ram[@intCast(m.addr - ram_base)..][0..@intCast(m.len)];
                if (region.len < http.Layout.total) return error.MountTooSmall;
                const cap = jc.lookupPort(port) orelse return error.UnknownPort;
                const client = switch (cap) {
                    .http_client => |c| c,
                    else => return error.InvalidHttpPort,
                };
                try http_mounts.append(alloc, .{ .region = region, .client = client });
            },
        }
    }

    // Build the FUSE services and servers after every overlay exists: a `Vfs`
    // holds a `*Overlay`, and appending to `overlays` would invalidate it.
    // `vfs_list` has one entry per `.fs` mount, in mount order.
    for (overlays.items) |*ovl| {
        try vfs_list.append(alloc, try overlay_mod.Vfs.init(alloc, ovl));
    }
    var servers: std.ArrayListUnmanaged(virtiofs.Server) = .empty;
    var fs_i: usize = 0;
    for (task.mounts) |m| {
        if (m.kind != .fs) continue;
        if (m.len < virtiofs.Layout.total) return error.MountTooSmall;
        const region = ram[@intCast(m.addr - ram_base)..][0..@intCast(m.len)];
        try servers.append(alloc, try virtiofs.Server.initInRam(
            vfs_list.items[fs_i].service(),
            virtiofs.Layout.ring(region),
            virtiofs.Layout.num,
            ram,
            ram_base,
        ));
        fs_i += 1;
    }

    // The HTTP services must exist before the servers that point at them, so
    // build every service first, then the servers, then serve.
    var http_services: std.ArrayListUnmanaged(http_dev.HttpService) = .empty;
    defer for (http_services.items) |*hs| hs.deinit();
    for (http_mounts.items) |hm| {
        try http_services.append(alloc, http_dev.HttpService.init(jc, hm.client));
    }
    var http_servers: std.ArrayListUnmanaged(http.Server) = .empty;
    for (http_services.items, http_mounts.items) |*hs, hm| {
        try http_servers.append(alloc, try http.Server.initInRam(hs.service(), hm.region));
    }

    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (servers.items) |*srv| group.async(io, serveFs, .{ io, srv });
    for (http_servers.items) |*srv| group.async(io, http_dev.serveHttp, .{ io, srv });

    const term = try child.wait(io);
    const exit_code: u8 = switch (term) {
        .exited => |code| code,
        .signal => 255,
        else => 1,
    };
    logLine(vmm_log, "vm.*_u: exited {d}\n", .{exit_code}) catch {};
    group.cancel(io);
    group.await(io) catch {};

    // Capture the first filesystem's upper as the run's output tree, then
    // release the descriptors and the upper directories.
    const output: ?wantfs.Segment = if (out_abs) |abs| try wantfs.importPath(io, alloc, jc.store.wo(), abs) else null;
    for (vfs_list.items) |*v| v.deinit();
    for (overlays.items) |*ovl| ovl.deinit();
    for (upper_dirs.items) |dir| dir.close(io);

    return .{ .exit_code = exit_code, .output = output };
}

/// logLine writes one formatted line to a log file, best-effort.
fn logLine(file: std.Io.File, comptime fmt: []const u8, args: anytype) !void {
    var buf: [256]u8 = undefined;
    const msg = try std.fmt.bufPrint(&buf, fmt, args);
    _ = std.os.linux.write(file.handle, msg.ptr, msg.len);
}

/// serveFs drains one filesystem's virtio-fs ring until the group is
/// cancelled. The guest is a separate process (QEMU) and the ring's wakeups
/// are intra-process, so the server drains what it can and then yields instead
/// of parking. The sleep is a cancellation point, so `Group.cancel` still stops
/// it once QEMU exits.
fn serveFs(io: std.Io, server: *virtiofs.Server) std.Io.Cancelable!void {
    while (true) {
        var served = false;
        while (server.tryServeOne(io)) served = true;
        if (!served) {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch return error.Canceled;
        }
    }
}

/// readFlat reads the bytes of a flat single-file Segment (the shape a task's
/// `program` is): one entry at the empty path, then its extents.
fn readFlat(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, seg: wantfs.Segment) ![]u8 {
    var it = try wantfs.Iter.init(io, alloc, ro, seg, .{});
    defer it.deinit();

    const first = (try it.next(io)) orelse return error.MissingInfoEntry;
    if (first.key.path.len != 0) return error.NotAFile;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    const buf = try alloc.alloc(u8, stores.MAX_BLOB_SIZE);
    defer alloc.free(buf);
    while (try it.next(io)) |entry| {
        const ext = switch (entry.value) {
            .extent => |e| e,
            .info => return error.UnexpectedInfoEntry,
        };
        const n = try ro.get(io, ext.ref, buf[0..ext.len]);
        try out.appendSlice(alloc, buf[0..n]);
    }
    return out.toOwnedSlice(alloc);
}

/// realDirPath resolves `dir` to an absolute host filesystem path.
fn realDirPath(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.realPath(dir, io, &buf);
    return alloc.dupe(u8, buf[0..n]);
}
