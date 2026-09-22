const std = @import("std");
const linux = std.os.linux;
const sys = @import("../../sys/root.zig");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const wantfs = @import("wantfs");
const zigcelium = @import("zigcelium");

const config = @import("config.zig");
const MountConfig = @import("config.zig").MountConfig;
const ContainerConfig = @import("config.zig").ContainerConfig;
const SpawnConfig = @import("spawn.zig").SpawnConfig;
const spawn_mod = @import("spawn.zig");
const net = @import("net.zig");

/// active_container_pgid is the process group of the most recently started
/// container (0 = none). The CLI's signal handler reads it to kill the
/// container when the user interrupts the process: the handler must stay
/// async-signal-safe, so it cannot walk the job tree.
pub var active_container_pgid = std.atomic.Value(i32).init(0);

pub const Executor = struct {
    runtime_dir: std.Io.Dir,

    pub fn init(runtime_dir: std.Io.Dir) Executor {
        return .{ .runtime_dir = runtime_dir };
    }

    pub const op_names = [_][]const u8{
        "linux.cspawn", // cspawn runs a container.
    };

    /// ops writes all the supported operations to out
    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myc.String)) !void {
        for (op_names) |name| {
            try out.append(try zigcelium.marshal([]const u8, io, s, name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !sys.Result {
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{.{ "cspawn", "linux.cspawn", CSpawnTask }},
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .cspawn => |t| try self.cspawn(jc, alloc, t),
        };
    }

    fn cspawn(self: *Executor, jc: *sys.JobCtx, alloc: std.mem.Allocator, task: CSpawnTask) !sys.Result {
        const io = jc.io;
        const ro = jc.store.ro();

        // A cspawn may declare at most one output mount. Count before any
        // staging, snapshotting, or forking so the error is observable without
        // ever launching a container.
        var output_mount_count: usize = 0;
        for (task.mounts) |m| {
            switch (m.src) {
                .output => output_mount_count += 1,
                else => {},
            }
        }
        if (output_mount_count > 1) return error.TooManyOutputMounts;

        // The container rootfs and the staging dirs seeded from snapshot
        // mounts (sync-in) or captured from output mounts (sync-out) are
        // scratch: they live only for the duration of the container run. Drop
        // them on the way out, success or failure, so repeated runs do not
        // accumulate whole rootfs copies in the runtime directory.
        defer {
            jc.job.dir.deleteTree(io, "rootfs") catch {};
            jc.job.dir.deleteTree(io, "sync-in") catch {};
            jc.job.dir.deleteTree(io, "sync-out") catch {};
        }

        // Resolve the main payload: the memfd variant reads the executable's
        // bytes out of the wantfs root (spawn copies them into a memfd); the
        // path variant is passed through and exec'd inside the container root.
        const main: spawn_mod.Main = switch (task.init) {
            .memfd => |root| blk: {
                const binary = try wantfs.readFileAlloc(io, alloc, ro, root, "");
                break :blk .{ .memfd = binary };
            },
            .path => |p| .{ .path = p },
        };

        // Create a rootfs directory within the job dir.
        try jc.job.dir.createDirPath(io, "rootfs");
        var rootfs_dir = try jc.job.dir.openDir(io, "rootfs", .{ .iterate = true });
        defer rootfs_dir.close(io);

        // Convert mounts.
        var mounts: std.ArrayList(MountConfig) = .empty;
        defer mounts.deinit(alloc);

        // Sync fds passed to the shim, and the staging dirs they reference.
        var fds: std.ArrayList(spawn_mod.FDConfig) = .empty;
        defer fds.deinit(alloc);

        // Cached snapshot base dirs opened for overlay mounting; kept open for
        // the container run so the shim's inherited fd stays valid.
        var overlay_dirs: std.ArrayList(std.Io.Dir) = .empty;
        defer {
            for (overlay_dirs.items) |*d| d.close(io);
            overlay_dirs.deinit(alloc);
        }

        // The single output staging dir to import into wantfs after the child
        // exits, and its absolute host path (captured at mount time; the path
        // is arena-allocated and lives for the duration of exec). A task
        // declares at most one output mount (validated above).
        var output_dir: ?std.Io.Dir = null;
        defer if (output_dir) |*d| d.close(io);
        var output_dir_path: ?[]const u8 = null;

        var sync_out_count: u32 = 0;

        for (task.mounts) |m| {
            const cfg: MountConfig = switch (m.src) {
                .empty_dir => .{ .dst = m.dst, .src = .empty_dir },
                .procfs => .{ .dst = m.dst, .src = .procfs },
                .sysfs => .{ .dst = m.dst, .src = .sysfs },
                .cgroup2fs => .{ .dst = m.dst, .src = .cgroup2fs },
                .devpts => .{ .dst = m.dst, .src = .devpts },
                .tmpfs => |max_size| .{ .dst = m.dst, .src = .{ .tmpfs = .{ .max_size = @intCast(max_size) } } },
                .devnull => .{ .dst = m.dst, .src = .devnull },
                .snapshot => |root| blk: {
                    const dir = try snapshotCacheDir(io, alloc, self.runtime_dir, ro, root);
                    try overlay_dirs.append(alloc, dir);
                    break :blk .{ .dst = m.dst, .src = .{ .overlay = @intCast(dir.handle) } };
                },
                .output => blk: {
                    const dir = try createStagingDir(io, alloc, jc.job.dir, "sync-out", sync_out_count);
                    sync_out_count += 1;
                    output_dir = dir;
                    // abs_path is arena-allocated and lives for the duration of exec().
                    const abs_path = try realDirPath(io, alloc, dir);
                    output_dir_path = abs_path;
                    break :blk .{ .dst = m.dst, .src = .{ .host_rw = abs_path } };
                },
                .port => |p| blk: {
                    const port = jc.job.system.get_port(p) orelse return error.UnknownPort;
                    break :blk switch (port) {
                        .host_ro => |path| .{ .dst = m.dst, .src = .{ .host_ro = path } },
                        .host_rw => |path| .{ .dst = m.dst, .src = .{ .host_rw = path } },
                        .wt_ro => return error.WorkTreeMountsNotImplemented,
                        .wt_rw => return error.WorkTreeMountsNotImplemented,
                        .sys => return error.SysPortNotImplemented,
                        .stdin => return error.StdinPortNotForMounts,
                        .stdout => return error.StdoutPortNotForMounts,
                        .stderr => return error.StderrPortNotForMounts,
                        .internet => return error.InternetPortNotForMounts,
                    };
                },
            };
            try mounts.append(alloc, cfg);
        }

        // Convert the task's network interfaces. A tun interface needs a
        // socketpair: the shim inherits one end and sends the TUN device fd
        // back over it; this process keeps the other end and runs the userspace
        // proxy on the resulting fd.
        var networks: std.ArrayList(config.NetworkConfig) = .empty;
        defer networks.deinit(alloc);
        var tuns: std.ArrayList(TunRuntime) = .empty;
        defer tuns.deinit(alloc);
        defer {
            for (tuns.items) |*t| {
                if (t.stop_fd >= 0) signalStop(t.stop_fd);
            }
            for (tuns.items) |*t| {
                if (t.thread) |th| {
                    th.join();
                    t.thread = null;
                }
                if (t.tun_fd >= 0) {
                    _ = linux.close(t.tun_fd);
                    t.tun_fd = -1;
                }
                if (t.stop_fd >= 0) {
                    _ = linux.close(t.stop_fd);
                    t.stop_fd = -1;
                }
                if (t.host_end >= 0) {
                    _ = linux.close(t.host_end);
                    t.host_end = -1;
                }
                if (t.shim_end >= 0) {
                    _ = linux.close(t.shim_end);
                    t.shim_end = -1;
                }
            }
        }

        for (task.network) |n| {
            switch (n.backend) {
                .loopback => {
                    // Loopback is self-contained: it needs no port or context,
                    // and the interface must be named "lo".
                    if (!std.mem.eql(u8, n.name, "lo")) return error.LoopbackNameMismatch;
                    try networks.append(alloc, .loopback);
                },
                .private => try setupTun(alloc, &networks, &tuns, n.name, false, -1),
                .internet => |token| {
                    const port = jc.job.system.get_port(token) orelse return error.UnknownPort;
                    switch (port) {
                        .internet => {},
                        else => return error.InvalidInternetPort,
                    }
                    try setupTun(alloc, &networks, &tuns, n.name, true, -1);
                },
                .log => |token| {
                    const port = jc.job.system.get_port(token) orelse return error.UnknownPort;
                    const file: std.Io.File = switch (port) {
                        .stdout => |f| f,
                        .stderr => |f| f,
                        else => return error.InvalidLogPort,
                    };
                    try setupTun(alloc, &networks, &tuns, n.name, false, @intCast(file.handle));
                },
            }
        }

        // Container stdio, built from the task's stdin/stdout/stderr. These occupy
        // fds[0]/[1]/[2] of the positional fd table handed to spawn().
        const stdin_fd: spawn_mod.FDConfig = switch (task.stdin) {
            .closed => .closed,
            .empty => .empty,
            .attach => |p| blk: {
                const port = jc.job.system.get_port(p) orelse return error.UnknownPort;
                break :blk switch (port) {
                    .stdin => .{ .host = 0 },
                    else => return error.InvalidStdinPort,
                };
            },
            .port => |p| blk: {
                const port = jc.job.system.get_port(p) orelse return error.UnknownPort;
                switch (port) {
                    .stdin => break :blk .{ .host = 0 },
                    else => return error.InvalidStdinPort,
                }
            },
        };
        try fds.append(alloc, stdin_fd);

        const stdout_fd: spawn_mod.FDConfig = switch (task.stdout) {
            .closed => .closed,
            .log => .{ .file = jc.job.openLog("stdout").file_writer.file },
            .port => |p| blk: {
                const port = jc.job.system.get_port(p) orelse return error.UnknownPort;
                break :blk switch (port) {
                    .stdout => |f| .{ .file = f },
                    else => .{ .file = jc.job.openLog("stdout").file_writer.file },
                };
            },
        };
        try fds.append(alloc, stdout_fd);

        const stderr_fd: spawn_mod.FDConfig = switch (task.stderr) {
            .closed => .closed,
            .log => .{ .file = jc.job.openLog("stderr").file_writer.file },
            .port => |p| blk: {
                const port = jc.job.system.get_port(p) orelse return error.UnknownPort;
                break :blk switch (port) {
                    .stderr => |f| .{ .file = f },
                    else => .{ .file = jc.job.openLog("stderr").file_writer.file },
                };
            },
        };
        try fds.append(alloc, stderr_fd);

        const cfg = SpawnConfig{
            .main = main,
            .args = task.args,
            .env = task.env,
            .root = rootfs_dir,
            .mounts = mounts.items,
            .network = networks.items,
            .wd = task.wd,
            .fds = fds.items,
        };

        var child = try spawn_mod.spawn(io, alloc, cfg);

        // The parent no longer holds the shim's end of each network socketpair:
        // the spawned shim inherited it. Closing here means the host end sees
        // EOF if the shim dies before sending the tun fd.
        for (tuns.items) |*t| {
            _ = linux.close(t.shim_end);
            t.shim_end = -1;
        }

        // Collect each TUN device fd and start its proxy thread.
        for (tuns.items) |*t| {
            t.tun_fd = try recvFd(t.host_end);
            t.stop_fd = try makeEventfd();
            t.thread = try std.Thread.spawn(.{}, net.run, .{ t.tun_fd, t.stop_fd, t.cfg });
        }

        // Register the container's process group so cancellation (a cancelled
        // job, or the CLI's signal handler) can kill it: the wait below is a
        // blocking waitpid that future cancellation cannot interrupt.
        const pgid: i32 = @intCast(child.id.?);
        jc.job.kill_pgid.store(pgid, .seq_cst);
        active_container_pgid.store(pgid, .seq_cst);
        const term = try child.wait(io);
        jc.job.kill_pgid.store(0, .seq_cst);
        active_container_pgid.store(0, .seq_cst);

        // The container is gone; stop and join each proxy thread so no work
        // outlives the run.
        for (tuns.items) |*t| {
            if (t.stop_fd >= 0) signalStop(t.stop_fd);
        }
        for (tuns.items) |*t| {
            if (t.thread) |th| {
                th.join();
                t.thread = null;
            }
        }

        const exit_code: u8 = switch (term) {
            .exited => |code| code,
            .signal => 255,
            else => return error.UnexpectedExit,
        };

        // Capture the output staging dir into wantfs, if the task declared one.
        const wo = jc.store.wo();
        const output: OutputRoot = if (output_dir_path) |path|
            .{ .root = try wantfs.importPath(io, alloc, wo, path) }
        else
            .none;

        const result = CSpawnResult{
            .exit_code = exit_code,
            .output = output,
        };
        return .{ .ok = try exec_root.task_marshaller.makeAnyValue(CSpawnResult, io, wo, result) };
    }
};

// createStagingDir allocates a fresh empty directory `sub/<n>` under the job
// dir and returns it opened for iteration.
fn createStagingDir(io: std.Io, alloc: std.mem.Allocator, job_dir: std.Io.Dir, sub: []const u8, n: u32) !std.Io.Dir {
    const path = try std.fmt.allocPrint(alloc, "{s}/{d}", .{ sub, n });
    defer alloc.free(path);
    try job_dir.createDirPath(io, path);
    return job_dir.openDir(io, path, .{ .iterate = true });
}

// realDirPath resolves `dir` to an absolute host filesystem path.
fn realDirPath(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.realPath(dir, io, &buf);
    const out = try alloc.dupe(u8, buf[0..n]);
    return out;
}

// Fixed addressing for container tun interfaces. The host userspace stack is
// the peer at tun_peer.
const tun_ip = "10.0.2.15";
const tun_peer = "10.0.2.2";
const tun_netmask = "255.255.255.0";
const tun_mtu: u32 = 1500;

/// TunRuntime is the host side of one container tun: the socketpair end used
/// to receive the device fd, the received fd, and the proxy thread.
const TunRuntime = struct {
    cfg: net.Config,
    host_end: i32,
    shim_end: i32,
    tun_fd: i32 = -1,
    stop_fd: i32 = -1,
    thread: ?std.Thread = null,
};

// setupTun adds a tun interface `name` to the shim config and records its host
// runtime. `forward` selects internet relaying; `log_fd` (when >= 0) receives
// packet summaries.
fn setupTun(
    alloc: std.mem.Allocator,
    networks: *std.ArrayList(config.NetworkConfig),
    tuns: *std.ArrayList(TunRuntime),
    name: []const u8,
    forward: bool,
    log_fd: i32,
) !void {
    if (name.len == 0 or name.len >= linux.IFNAMESIZE) return error.InvalidInterfaceName;
    const ip = try parseIpv4(tun_ip);
    const peer = try parseIpv4(tun_peer);
    const netmask = try parseIpv4(tun_netmask);
    var pair: [2]i32 = undefined;
    switch (std.posix.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0, &pair))) {
        .SUCCESS => {},
        else => return error.SocketPairFailed,
    }
    errdefer _ = linux.close(pair[0]);
    errdefer _ = linux.close(pair[1]);
    try networks.append(alloc, .{ .tun = .{
        .name = name,
        .fd = @intCast(pair[1]),
        .ip = ip,
        .peer = peer,
        .netmask = netmask,
        .mtu = tun_mtu,
    } });
    try tuns.append(alloc, .{
        .cfg = .{ .ip = ip, .peer = peer, .mtu = tun_mtu, .log_fd = log_fd, .forward = forward },
        .host_end = pair[0],
        .shim_end = pair[1],
    });
}

// parseIpv4 parses a dotted-quad address into its four wire bytes.
fn parseIpv4(s: []const u8) ![4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i >= 4) return error.InvalidAddress;
        out[i] = try std.fmt.parseInt(u8, part, 10);
    }
    if (i != 4) return error.InvalidAddress;
    return out;
}

fn cmsgAlign(comptime len: usize) usize {
    const a: usize = @sizeOf(usize);
    return (len + a - 1) & ~(a - 1);
}

fn cmsgSpace(comptime len: usize) usize {
    return cmsgAlign(@sizeOf(linux.cmsghdr)) + cmsgAlign(len);
}

// recvFd receives one file descriptor over a unix socketpair. A peer close
// (EOF) means the shim failed before sending the tun fd, so this reports a
// setup failure rather than hanging.
fn recvFd(sock: i32) !i32 {
    while (true) {
        var payload = [1]u8{0};
        var iov = [1]std.posix.iovec{.{ .base = payload[0..].ptr, .len = payload.len }};
        var control: [cmsgSpace(@sizeOf(i32))]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        @memset(&control, 0);
        var msg = linux.msghdr{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = iov.len,
            .control = &control,
            .controllen = control.len,
            .flags = 0,
        };
        const n = linux.recvmsg(sock, &msg, 0);
        switch (std.posix.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.RecvFdFailed,
        }
        if (n == 0) return error.NetworkSetupFailed;

        const c = @as(*const linux.cmsghdr, @ptrCast(@alignCast(&control)));
        if (c.level != linux.SOL.SOCKET or c.type != linux.SCM.RIGHTS) return error.MissingFd;
        const data_ptr: *const i32 = @ptrCast(@alignCast(@as([*]const u8, @ptrCast(c)) + cmsgAlign(@sizeOf(linux.cmsghdr))));
        return data_ptr.*;
    }
}

fn makeEventfd() !i32 {
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (std.posix.errno(rc) != .SUCCESS) return error.EventfdFailed;
    return @intCast(rc);
}

fn signalStop(fd: i32) void {
    var one: u64 = 1;
    _ = linux.write(fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
}

// snapshotCacheDir returns an open directory holding the materialized contents
// of `root`, cached under the executor's runtime dir keyed by the root's
// content hash. The first caller materializes into a temporary directory and
// atomically renames it into place; a caller that loses a race (in this process
// or another) opens the winner's directory. The returned directory is the
// read-only lower layer of an overlayfs mount: once published, nothing writes
// to it again.
fn snapshotCacheDir(io: std.Io, alloc: std.mem.Allocator, runtime_dir: std.Io.Dir, ro: stores.RO, seg: wantfs.Segment) !std.Io.Dir {
    // Hash the Segment value itself, not its contents: every field is a content-
    // addressed reference, so equal trees produce equal Segment bytes. The Null
    // store computes the hash without writing anything.
    const av = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, io, stores.Null.wo(), seg);
    var key_buf: [64]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buf, "{x:0>64}", .{av.ref.cid});

    const cache_path = "snapshots/v1";
    try runtime_dir.createDirPath(io, cache_path);
    var snaps = try runtime_dir.openDir(io, cache_path, .{});
    defer snaps.close(io);

    if (snaps.statFile(io, key, .{})) |_| {
        return snaps.openDir(io, key, .{});
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var tmp_buf: [64]u8 = undefined;
    var nonce_bytes: [8]u8 = undefined;
    std.Io.random(io, &nonce_bytes);
    const nonce = std.mem.readInt(u64, &nonce_bytes, .little);
    const tmp = try std.fmt.bufPrint(&tmp_buf, ".tmp-{x}", .{nonce});
    try snaps.createDirPath(io, tmp);
    errdefer snaps.deleteTree(io, tmp) catch {};

    {
        var tmp_dir = try snaps.openDir(io, tmp, .{});
        defer tmp_dir.close(io);
        try wantfs.materialize(io, alloc, ro, seg, tmp_dir);
    }

    snaps.rename(tmp, snaps, key, io) catch |err| switch (err) {
        // Another materializer published the entry first; discard ours and use
        // theirs. Directory-exists means complete: rename only happens after a
        // full materialization.
        error.DirNotEmpty, error.IsDir => {
            snaps.deleteTree(io, tmp) catch {};
            return snaps.openDir(io, key, .{});
        },
        else => return err,
    };
    return snaps.openDir(io, key, .{});
}

/// OutputRoot is the wantfs tree captured from the container's output mount,
/// or none when the task declared no output mount.
pub const OutputRoot = union(enum) {
    none,
    root: wantfs.Segment,
};

// CSpawnResult is the result of a cspawn: the payload's exit code plus the
// wantfs tree captured from the task's output mount, if any.
pub const CSpawnResult = struct {
    exit_code: u8,
    output: OutputRoot,
};

// CSpawn is a task for the linux executor
// it contains data and resources used to launch an init process in linux.
pub const CSpawnTask = struct {
    pub const Mount = struct {
        pub const Src = union(enum) {
            snapshot: wantfs.Segment,
            output,
            port: myc.Port(void, void),
            empty_dir,
            procfs,
            sysfs,
            cgroup2fs,
            devpts,
            /// tmpfs mounts a fresh tmpfs limited to this many bytes.
            tmpfs: u32,
            /// devnull binds the shim's own /dev/null onto the mount point.
            devnull,
        };

        dst: []const u8,
        src: Src,
    };
    /// NetBackend is what a container tun interface is connected to. Loopback
    /// and private need no capability; internet and log each require a
    /// capability port (`.internet` and `.stdout` respectively).
    pub const NetBackend = union(enum) {
        loopback,
        private,
        internet: sys.System.MycPort,
        log: sys.System.MycPort,
    };
    /// NetworkConfig brings up one interface: a name plus its backend.
    pub const NetworkConfig = struct {
        name: []const u8,
        backend: NetBackend,
    };
    pub const Input = union(enum) {
        closed,
        attach: sys.System.MycPort,
        port: sys.System.MycPort,
        /// empty is an open empty stream like /dev/null
        empty,
    };
    pub const Output = union(enum) {
        closed,
        log,
        port: sys.System.MycPort,
    };
    /// Init is what the container's main process executes: either the
    /// executable's bytes as a flat wantfs.Segment (exec'd from an anonymous
    /// memfd), or an absolute path of an executable already within the
    /// container root (exec'd after chroot, so /proc/self/exe names a real
    /// file — required by self re-execing payloads like zig).
    pub const Init = union(enum) {
        memfd: wantfs.Segment,
        path: []const u8,
    };
    init: Init,
    args: []const []const u8,
    env: []const []const u8,
    /// wd is the working directory within the root.
    /// the shim will set this after entring the root before execing the child process.
    wd: []const u8,
    mounts: []Mount,
    network: []NetworkConfig = &.{},
    stdin: Input,
    stderr: Output,
    stdout: Output,
};

// cspawn spawns a container
pub fn cspawn(io: std.Io, bsys: *sys.System, s: stores.RW, x: CSpawnTask) !struct { sys.FQJobID, *sys.Job } {
    const wo = s.wo();
    const task = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, wo, "linux.cspawn"),
        .input = try exec_root.task_marshaller.makeAnyValue(CSpawnTask, io, wo, x),
    };
    return try bsys.spawn(s.ro(), task);
}

pub fn createWorkTreeMountSrc(s: *sys.System, wt: *sys.WorkTree, perm: enum { wtrw, wtro }) !CSpawnTask.Mount.Src {
    const mport = try s.add_port(switch (perm) {
        .wtro => .{ .wt_ro = wt },
        .wtrw => .{ .wt_rw = wt },
    });
    return .{ .port = mport };
}

pub fn createHostPathMountSrc(s: *sys.System, p: []const u8, perm: enum { host_rw, host_ro }) !CSpawnTask.Mount.Src {
    const mport = try s.add_port(switch (perm) {
        .host_ro => .{ .host_ro = p },
        .host_rw => .{ .host_rw = p },
    });
    return .{ .port = mport };
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("spawn_test.zig");
}
