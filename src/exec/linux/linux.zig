const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");
const zigcelium = @import("zigcelium");

const nnc = @import("nnc");
const MountConfig = nnc.MountConfig;
const ContainerConfig = nnc.ContainerConfig;
const SpawnConfig = nnc.SpawnConfig;

const net = @import("usnet");
const cache_dir = @import("../cache_dir.zig");

/// warn prints a best-effort container diagnostic the caller recovers from
/// (budget not applied, scratch not removed). Suppressed in test builds: the
/// container tests drive these recovery paths on purpose, and stderr written
/// by a passing test is captured by the build runner and reported as a
/// phantom failure (see DEV.md).
fn warn(comptime fmt: []const u8, args: anytype) void {
    if (comptime builtin.is_test) return;
    std.debug.print(fmt, args);
}

/// CacheMode selects how `cache` mounts are backed. `.empty` gives each cache
/// mount a fresh, empty directory, so a run is hermetic with respect to
/// caches; `.dirty` binds a persistent directory under the executor's state
/// dir, shared by name across runs. See DESIGN.md.
pub const CacheMode = enum { empty, dirty };

pub const Executor = struct {
    state_dir: std.Io.Dir,
    /// cache_mode is the policy for `cache` mounts. It defaults to `.dirty`:
    /// only a task that explicitly declares a cache mount opts into state
    /// shared across runs, and naming a cache is that opt-in.
    cache_mode: CacheMode = .dirty,

    pub fn init(state_dir: std.Io.Dir) Executor {
        return .{ .state_dir = state_dir };
    }

    pub const op_names = [_][]const u8{OP_CSPAWN};

    /// OP_CSPAWN is the cspawn op name. The admission queue recognizes it to
    /// reserve the job's whole resource ceiling before the job starts (see
    /// Executor.resourcesFor).
    pub const OP_CSPAWN = "linux.cspawn";

    /// ops writes all the supported operations to out
    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myccanon.SmallString)) !void {
        _ = io;
        _ = s;
        for (op_names) |name| {
            try out.append(try myccanon.SmallString.init(name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.Ctx, task: sys.Task) !sys.Result {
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

    fn cspawn(self: *Executor, jc: *sys.Ctx, alloc: std.mem.Allocator, task: CSpawnTask) !sys.Result {
        const io = jc.io;
        const ro = jc.store.ro();
        // The job's scratch dir is set up lazily; blocks until ready.
        const job_dir = try jc.dir();

        // Claim a slice of the job's budget for the container's run; the same
        // values become the container's cgroup caps. The rest stays available
        // for this executor's own Ctx.allocator scratch.
        const budget = sys.executorClaim(jc.budget);
        try jc.claim(budget);
        // The claim is released as soon as the container has exited, before the
        // output tree is imported: the import is host scratch that can be much
        // larger than the 10% reserve executorClaim leaves under the job budget
        // (a big rootfs like Arch's needs a couple hundred MiB), while the
        // container is no longer using its share.
        var container_claimed = true;
        defer if (container_claimed) jc.release(budget);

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

        // drive_count is how many `drive-<n>` scratch dirs have been created so
        // far. It is declared before the cleanup defer below, which removes
        // each of them.
        var drive_count: u32 = 0;

        // The container rootfs and the staging dirs seeded from snapshot
        // mounts (sync-in), captured from output mounts (sync-out), or mounted
        // as disk-backed drives are scratch: they live only for the duration of
        // the container run. Drop them on the way out, success or failure, so
        // repeated runs do not accumulate whole rootfs copies in the runtime
        // directory. Files written by container ids mapped from subordinate
        // ids cannot be removed by this process; cleanupScratch falls back to
        // the shim's cleanup mode for those.
        defer cleanupScratch(io, alloc, job_dir, drive_count);

        // Resolve the main payload: the memfd variant reads the executable's
        // bytes out of the wantfs root (spawn copies them into a memfd); the
        // path variant is passed through and exec'd inside the container root.
        const main: nnc.Main = switch (task.init) {
            .memfd => |root| blk: {
                const binary = try wantfs.readFileAlloc(io, alloc, ro, root, "");
                break :blk .{ .memfd = binary };
            },
            .path => |p| .{ .path = p },
        };

        // Create a rootfs directory within the job dir.
        try job_dir.createDirPath(io, "rootfs");
        var rootfs_dir = try job_dir.openDir(io, "rootfs", .{ .iterate = true });
        defer rootfs_dir.close(io);

        // Convert mounts.
        var mounts: std.ArrayList(MountConfig) = .empty;
        defer mounts.deinit(alloc);

        // Sync fds passed to the shim, and the staging dirs they reference.
        var fds: std.ArrayList(nnc.FDConfig) = .empty;
        defer fds.deinit(alloc);

        // Overlay layer dirs (cached snapshot lowers, drive uppers, ...) opened
        // for overlay mounting; kept open for the container run so the shim's
        // inherited fds stay valid.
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
        var secrets_count: u32 = 0;

        // Staging dirs holding materialized secrets mounts. The dirs live on a
        // tmpfs where available (/dev/shm) so the bytes stay in memory, and the
        // fds must outlive the spawn (the shim inherits them for the copy-in).
        // Each dir is closed and removed after the run.
        var secrets_staging: std.ArrayList(StagedSecrets) = .empty;
        defer {
            for (secrets_staging.items) |s| {
                s.dir.close(io);
                if (s.path) |path| std.Io.Dir.cwd().deleteTree(io, path) catch {};
            }
            secrets_staging.deinit(alloc);
        }

        for (task.mounts) |m| {
            const cfg: MountConfig = switch (m.src) {
                .empty_dir => .{ .dst = m.dst, .src = .empty_dir },
                .procfs => .{ .dst = m.dst, .src = .procfs },
                .sysfs => .{ .dst = m.dst, .src = .sysfs },
                .cgroup2fs => .{ .dst = m.dst, .src = .cgroup2fs },
                .devpts => .{ .dst = m.dst, .src = .devpts },
                .tmpfs => |max_size| .{ .dst = m.dst, .src = .{ .tmpfs = .{ .max_size = @intCast(max_size) } } },
                .devnull => .{ .dst = m.dst, .src = .devnull },
                .devnodes => .{ .dst = m.dst, .src = .devnodes },
                // A drive becomes a bind of a fresh, empty host-disk directory.
                // The shim never learns it was a drive: it is presented as
                // host_rw, which is exactly what it is. `size` is advisory.
                .drive => blk: {
                    const dir = try createDriveDir(io, job_dir, drive_count);
                    defer dir.close(io);
                    drive_count += 1;
                    const abs_path = try realDirPath(io, alloc, dir);
                    break :blk .{ .dst = m.dst, .src = .{ .host_rw = abs_path } };
                },
                // A cache is a shared volume behind a cache port. In empty
                // mode it becomes a fresh empty directory each run; in dirty
                // mode it is a bind of a persistent directory named by the
                // capability under the executor's state dir, shared across
                // runs. As with a drive, the shim only ever sees the resolved
                // source (empty_dir or host_rw).
                .cache => |p| blk: {
                    const port = jc.lookupPort(p) orelse return error.UnknownPort;
                    const name = switch (port) {
                        .cache => |n| n,
                        else => return error.InvalidCachePort,
                    };
                    break :blk switch (self.cache_mode) {
                        .empty => .{ .dst = m.dst, .src = .empty_dir },
                        .dirty => dirty_blk: {
                            const dir = try cache_dir.openCacheDir(io, self.state_dir, name);
                            defer dir.close(io);
                            const abs_path = try realDirPath(io, alloc, dir);
                            break :dirty_blk .{ .dst = m.dst, .src = .{ .host_rw = abs_path } };
                        },
                    };
                },
                .snapshot => |root| blk: {
                    // A snapshot is read-only: bind its cached materialization
                    // read-only. Callers that need to write into it compose an
                    // overlay over the snapshot (see .overlay), so additions
                    // land on an explicit upper rather than a hidden tmpfs.
                    const dir = try snapshotCacheDir(io, alloc, self.state_dir, ro, root);
                    const abs_path = try realDirPath(io, alloc, dir);
                    dir.close(io);
                    break :blk .{ .dst = m.dst, .src = .{ .host_ro = abs_path } };
                },
                .overlay => |ov| blk: {
                    // The layers are recursive mount sources carried as
                    // AnyValues; decode each and resolve it by role to a lower
                    // directory and a writable upper. Directories stay open for
                    // the run so their inherited fds outlive the spawn.
                    const rlayer = try exec_root.task_marshaller.unwrapAnyValue(CSpawnTask.Mount.Src, io, alloc, ro, ov.rlayer);
                    const wlayer = try exec_root.task_marshaller.unwrapAnyValue(CSpawnTask.Mount.Src, io, alloc, ro, ov.wlayer);
                    const lower = try resolveLowerLayer(io, alloc, self.state_dir, jc, ro, rlayer, &overlay_dirs);
                    const upper = try resolveUpperLayer(io, alloc, jc, wlayer, &overlay_dirs, &drive_count);
                    break :blk .{ .dst = m.dst, .src = .{ .overlay = .{
                        .lower = @intCast(lower.handle),
                        .upper = upper,
                    } } };
                },
                .output => blk: {
                    const dir = try createStagingDir(io, alloc, job_dir, "sync-out", sync_out_count);
                    sync_out_count += 1;
                    output_dir = dir;
                    // abs_path is arena-allocated and lives for the duration of exec().
                    const abs_path = try realDirPath(io, alloc, dir);
                    output_dir_path = abs_path;
                    break :blk .{ .dst = m.dst, .src = .{ .host_rw = abs_path } };
                },
                .port => |p| blk: {
                    const port = jc.lookupPort(p) orelse return error.UnknownPort;
                    break :blk switch (port) {
                        .fs => |f| fs_blk: {
                            const path = try fsHostPath(io, alloc, f);
                            const backend: MountConfig.Backend = if (f.flags.allow_write)
                                .{ .host_rw = path }
                            else
                                .{ .host_ro = path };
                            break :fs_blk .{ .dst = m.dst, .src = backend };
                        },
                        .sys => return error.SysPortNotImplemented,
                        .bytes_in => return error.BytesInPortNotForMounts,
                        .bytes_out => return error.BytesOutPortNotForMounts,
                        .internet => return error.InternetPortNotForMounts,
                        .http_client => return error.HttpPortNotForMounts,
                        .secret => return error.SecretPortNotForMounts,
                        .cache => return error.CachePortNotForMounts,
                        // A secrets port becomes a directory of files inside
                        // the container: materialize the map into a staging dir
                        // (on a host tmpfs where available, so the bytes stay
                        // in memory) and seed it into a container tmpfs. The
                        // shim's seeded copy recreates the files as the
                        // container's root, so private modes survive the id
                        // mapping and the payload holds no handle to the host
                        // staging dir.
                        .secrets => |map| secrets_blk: {
                            const staged = try createSecretsStagingDir(io, alloc, job_dir, secrets_count);
                            secrets_count += 1;
                            errdefer {
                                staged.dir.close(io);
                                if (staged.path) |path| std.Io.Dir.cwd().deleteTree(io, path) catch {};
                            }
                            try writeSecretsDir(io, staged.dir, map);
                            try secrets_staging.append(alloc, staged);
                            break :secrets_blk .{ .dst = m.dst, .src = .{ .seeded = @intCast(staged.dir.handle) } };
                        },
                    };
                },
            };
            try mounts.append(alloc, cfg);
        }

        // Convert the task's network interfaces. A tun interface needs a
        // socketpair: the shim inherits one end and sends the TUN device fd
        // back over it; this process keeps the other end and runs the userspace
        // proxy on the resulting fd.
        var networks: std.ArrayList(nnc.NetworkConfig) = .empty;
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
                    const port = jc.lookupPort(token) orelse return error.UnknownPort;
                    switch (port) {
                        .internet => {},
                        else => return error.InvalidInternetPort,
                    }
                    try setupTun(alloc, &networks, &tuns, n.name, true, -1);
                },
                .log => |token| {
                    const port = jc.lookupPort(token) orelse return error.UnknownPort;
                    const file: std.Io.File = switch (port) {
                        .bytes_out => |w| fileOfWriter(w),
                        else => return error.InvalidLogPort,
                    };
                    try setupTun(alloc, &networks, &tuns, n.name, false, @intCast(file.handle));
                },
            }
        }

        // Container stdio, built from the task's stdin/stdout/stderr. These occupy
        // fds[0]/[1]/[2] of the positional fd table handed to spawn(). A stdin
        // port carries the actual stream the capability resolves to (the
        // caller's fd 0 in the common case), so the container reads exactly
        // that file.
        const stdin_fd: nnc.FDConfig = switch (task.stdin) {
            .closed => .closed,
            .empty => .empty,
            .attach => |p| blk: {
                const port = jc.lookupPort(p) orelse return error.UnknownPort;
                break :blk switch (port) {
                    .bytes_in => |r| .{ .file = fileOfReader(r) },
                    else => return error.InvalidStdinPort,
                };
            },
            .port => |p| blk: {
                const port = jc.lookupPort(p) orelse return error.UnknownPort;
                switch (port) {
                    .bytes_in => |r| break :blk .{ .file = fileOfReader(r) },
                    else => return error.InvalidStdinPort,
                }
            },
        };
        try fds.append(alloc, stdin_fd);

        const stdout_fd: nnc.FDConfig = switch (task.stdout) {
            .closed => .closed,
            .log => .{ .file = jc.openLog(sys.logName("stdout")).file_writer.file },
            .port => |p| blk: {
                const port = jc.lookupPort(p) orelse return error.UnknownPort;
                break :blk switch (port) {
                    .bytes_out => |w| .{ .file = fileOfWriter(w) },
                    else => .{ .file = jc.openLog(sys.logName("stdout")).file_writer.file },
                };
            },
        };
        try fds.append(alloc, stdout_fd);

        const stderr_fd: nnc.FDConfig = switch (task.stderr) {
            .closed => .closed,
            .log => .{ .file = jc.openLog(sys.logName("stderr")).file_writer.file },
            .port => |p| blk: {
                const port = jc.lookupPort(p) orelse return error.UnknownPort;
                break :blk switch (port) {
                    .bytes_out => |w| .{ .file = fileOfWriter(w) },
                    else => .{ .file = jc.openLog(sys.logName("stderr")).file_writer.file },
                };
            },
        };
        try fds.append(alloc, stderr_fd);

        // Fork gate: the shim blocks before forking the init until we have
        // placed it in a cgroup with the task's memory and CPU caps, so the
        // init cannot race into an uncapped cgroup. We release the gate by
        // closing the pipe write end after the scope is (or is not) applied.
        var gate: ?[2]std.posix.fd_t = null;
        var pipe_fds: [2]std.posix.fd_t = undefined;
        switch (std.posix.errno(linux.pipe(&pipe_fds))) {
            .SUCCESS => gate = pipe_fds,
            else => |e| warn(
                "warning: container budget (memory {d} bytes, cpu {d} us/s) not enforced: cannot create fork gate: {s}\n",
                .{ budget.memory, budget.cpu, @tagName(e) },
            ),
        }
        if (gate) |g| _ = linux.fcntl(g[1], linux.F.SETFD, linux.FD_CLOEXEC);

        const cfg = SpawnConfig{
            .main = main,
            .args = task.args,
            .env = task.env,
            .root = rootfs_dir,
            .mounts = mounts.items,
            .network = networks.items,
            .wd = task.wd,
            .fds = fds.items,
            .gate_fd = if (gate) |g| g[0] else null,
        };

        // spawn() closes the read end in this process once the shim holds a
        // copy. On spawn failure, close both ends here.
        var child = nnc.spawn(io, alloc, cfg) catch |err| {
            if (gate) |g| {
                _ = linux.close(g[0]);
                _ = linux.close(g[1]);
            }
            return err;
        };

        // Place the shim in a cgroup with the task's hard memory and CPU caps,
        // then release the gate. Best-effort: a host without a systemd user
        // manager gets a loud warning and runs the container uncapped.
        if (gate) |g| {
            applyBudgetScope(io, jc, @intCast(child.id.?), budget);
            _ = linux.close(g[1]);
        }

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
            t.thread = try std.Thread.spawn(.{}, net.run, .{ alloc, net.tunTransport(t.tun_fd), t.stop_fd, t.cfg });
        }

        // Register the container's process group so cancellation (a cancelled
        // job, or the CLI's signal handler) can kill it: the wait below is a
        // blocking waitpid that future cancellation cannot interrupt.
        const pgid: i32 = @intCast(child.id.?);
        jc.kill_pgid().store(pgid, .seq_cst);
        const term = child.wait(io) catch |err| {
            // The wait failed rather than observing an exit: stop advertising
            // the container for cancellation (the pgid must not outlive the
            // wait, and could be reused) and join the proxy threads, which
            // would otherwise keep polling sockets of a container nobody is
            // reading.
            jc.kill_pgid().store(0, .seq_cst);
            stopProxyThreads(tuns.items);
            return err;
        };
        jc.kill_pgid().store(0, .seq_cst);

        // The container is gone; stop and join each proxy thread so no work
        // outlives the run.
        stopProxyThreads(tuns.items);

        const exit_code: u8 = switch (term) {
            .exited => |code| code,
            .signal => 255,
            else => return error.UnexpectedExit,
        };

        // The container is gone; return its budget before capturing the output
        // so the import can use the whole job budget.
        jc.release(budget);
        container_claimed = false;

        // Capture the output staging dir into wantfs, if the task declared one.
        // The import's scratch and staging are allocated from jc.allocator,
        // not the task arena: the arena never frees, so a large tree's node
        // buffers would accumulate and blow the job's host-scratch budget
        // (the container already claimed most of it).
        const wo = jc.store.wo();
        const output: OutputRoot = if (output_dir_path) |path|
            .{ .root = try wantfs.importPath(io, jc.allocator, wo, path) }
        else
            .none;

        const result = CSpawnResult{
            .exit_code = exit_code,
            .output = output,
        };
        const value = try exec_root.task_marshaller.makeAnyValue(CSpawnResult, io, wo, result);
        // The output Segment's paths were only needed to marshal the result.
        switch (output) {
            .none => {},
            .root => |seg| seg.deinit(jc.allocator),
        }
        return .{ .ok = .{ .value = value } };
    }
};

/// applyBudgetScope places `pid` (the container shim) in a transient systemd
/// user scope with hard MemoryMax, MemorySwapMax=0, and CPUQuotaPerSecUSec
/// caps, so the kernel enforces `budget` on the container and all of its
/// descendants. MemorySwapMax=0 is what makes the memory cap biting: without
/// it the cgroup swaps instead of being OOM-killed. This is how
/// rootless podman applies budget: the systemd user manager, not the
/// container's user namespace, owns the cgroup (the kernel forbids cgroup
/// management from a non-initial user namespace). On any failure it prints an
/// obvious warning and returns; the container then runs uncapped.
fn applyBudgetScope(io: std.Io, jc: *sys.Ctx, pid: i32, budget: sys.Cost) void {
    applyBudgetScopeInner(io, jc, pid, budget) catch |err| {
        warn(
            "warning: container {d} budget (memory {d} bytes, cpu {d} us/s) not enforced: {s}\n",
            .{ pid, budget.memory, budget.cpu, @errorName(err) },
        );
    };
}

fn applyBudgetScopeInner(io: std.Io, jc: *sys.Ctx, pid: i32, budget: sys.Cost) !void {
    const uid = linux.getuid();
    var addr_arg_buf: [80]u8 = undefined;
    const addr_arg = try std.fmt.bufPrint(&addr_arg_buf, "--address=unix:path=/run/user/{d}/bus", .{uid});

    // A unique, valid unit name derived from the job id; CollectMode reaps it
    // once the container exits.
    const hex = jc.fqid().toString();
    var unit_buf: [64]u8 = undefined;
    const unit = try std.fmt.bufPrint(&unit_buf, "want-{s}.scope", .{hex[0..]});

    var pid_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_buf, "{d}", .{pid});
    var mem_buf: [24]u8 = undefined;
    const mem_str = try std.fmt.bufPrint(&mem_buf, "{d}", .{budget.memory});
    var cpu_buf: [24]u8 = undefined;
    const cpu_str = try std.fmt.bufPrint(&cpu_buf, "{d}", .{sys.roundCpuQuota(budget.cpu)});

    // A property is only sent when it is set to a positive value: systemd
    // rejects CPUQuotaPerSecUSec=0, and a zero memory cap would be meaningless.
    // Count the properties we will actually send so the `a(sv)` array length
    // matches; PIDs and CollectMode are always present.
    var prop_count: usize = 2;
    if (budget.memory > 0) prop_count += 2;
    if (budget.cpu > 0) prop_count += 1;
    var count_buf: [8]u8 = undefined;
    const count_str = try std.fmt.bufPrint(&count_buf, "{d}", .{prop_count});

    // StartTransientUnit(name, mode, properties, aux): a scope holding `pid`
    // with MemoryMax and CPUQuotaPerSecUSec set, plus CollectMode so systemd
    // removes it when it empties. Properties are (name, variant-type, value)
    // triples; the fixed prefix is followed by `prop_count` triples and the
    // empty `aux` array ("0").
    const prefix = [_][]const u8{
        "busctl",
        addr_arg,
        "call",
        "org.freedesktop.systemd1",
        "/org/freedesktop/systemd1",
        "org.freedesktop.systemd1.Manager",
        "StartTransientUnit",
        "ssa(sv)a(sa(sv))",
        unit,
        "fail",
    };
    var argv: [32][]const u8 = undefined;
    var n: usize = 0;
    for (prefix) |a| {
        argv[n] = a;
        n += 1;
    }
    argv[n] = count_str;
    n += 1;
    argv[n] = "PIDs";
    argv[n + 1] = "au";
    argv[n + 2] = "1";
    argv[n + 3] = pid_str;
    n += 4;
    if (budget.memory > 0) {
        argv[n] = "MemoryMax";
        argv[n + 1] = "t";
        argv[n + 2] = mem_str;
        n += 3;
        // MemorySwapMax=0 makes the cap hard. Without it the cgroup can push
        // pages to swap instead of hitting MemoryMax, so an over-allocating
        // payload is never OOM-killed and can drive the host into swap thrash
        // or a host-wide OOM. With it, the kernel kills the container.
        argv[n] = "MemorySwapMax";
        argv[n + 1] = "t";
        argv[n + 2] = "0";
        n += 3;
    }
    if (budget.cpu > 0) {
        argv[n] = "CPUQuotaPerSecUSec";
        argv[n + 1] = "t";
        argv[n + 2] = cpu_str;
        n += 3;
    }
    argv[n] = "CollectMode";
    argv[n + 1] = "s";
    argv[n + 2] = "inactive-or-failed";
    n += 3;
    argv[n] = "0";
    n += 1;

    var child = try std.process.spawn(io, .{
        .argv = argv[0..n],
        .stdin = .ignore,
        .stdout = .ignore,
        // The container tests run this on hosts where the scope may fail;
        // busctl's error output must not land on the test process's stderr
        // (see DEV.md). Production keeps stderr, and applyBudgetScope's own
        // warning covers the failure.
        .stderr = if (comptime builtin.is_test) .ignore else .inherit,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return error.SystemdScopeFailed,
        else => return error.SystemdScopeFailed,
    }

    // StartTransientUnit only enqueues a job; wait until the shim actually
    // shows up in the scope before the caller releases the fork gate, so the
    // container init cannot be forked into the old, uncapped cgroup.
    try waitForScope(io, pid, unit);
}

fn waitForScope(io: std.Io, pid: i32, unit: []const u8) !void {
    var path_buf: [64]u8 = undefined;
    const proc_path = try std.fmt.bufPrint(&path_buf, "/proc/{d}/cgroup", .{pid});
    var attempts: usize = 0;
    while (attempts < 200) : (attempts += 1) {
        var buf: [512]u8 = undefined;
        var f = std.Io.Dir.openFileAbsolute(io, proc_path, .{}) catch return error.ShimGone;
        const n = f.readStreaming(io, &.{&buf}) catch 0;
        f.close(io);
        if (std.mem.indexOf(u8, buf[0..n], unit) != null) return;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    return error.ScopeNotApplied;
}

/// StagedSecrets is one materialized secrets mount: the open staging dir
/// (whose fd the shim inherits) and, when staged on a host tmpfs, the absolute
/// path to remove afterwards. A null path means the dir lives under the job
/// scratch, which cleanupScratch removes with the rest of the run's scratch.
const StagedSecrets = struct {
    dir: std.Io.Dir,
    path: ?[]const u8,
};

/// createSecretsStagingDir creates a fresh 0700 directory for one secrets
/// mount. It prefers /dev/shm so the secret bytes never land on disk-backed
/// storage, and falls back to the job scratch when no tmpfs is available
/// there.
fn createSecretsStagingDir(io: std.Io, alloc: std.mem.Allocator, job_dir: std.Io.Dir, n: u32) !StagedSecrets {
    // The staging name must not collide with a concurrent job's (the old name
    // embedded the job id); carry a fresh random nonce instead.
    var nonce_bytes: [8]u8 = undefined;
    std.Io.random(io, &nonce_bytes);
    const nonce = std.mem.readInt(u64, &nonce_bytes, .little);
    const name = try std.fmt.allocPrint(alloc, "secrets-{x}-{d}", .{ nonce, n });
    defer alloc.free(name);

    // A stale dir from a crashed run would otherwise be reused; remove it
    // before recreating.
    const shm_path = try std.fs.path.join(alloc, &.{ "/dev/shm", name });
    std.Io.Dir.cwd().deleteTree(io, shm_path) catch {};
    if (std.Io.Dir.cwd().createDirPath(io, shm_path)) |_| {
        std.Io.Dir.cwd().setFilePermissions(io, shm_path, .fromMode(0o700), .{}) catch {};
        const dir = std.Io.Dir.cwd().openDir(io, shm_path, .{ .iterate = true }) catch |err| {
            alloc.free(shm_path);
            return err;
        };
        return .{ .dir = dir, .path = shm_path };
    } else |_| {
        // No tmpfs at /dev/shm: stage under the job scratch instead. The
        // secrets are still copied into container RAM by the seeded mount; the
        // staging copy goes away with the rest of the job scratch.
        alloc.free(shm_path);
        const local = try std.fmt.allocPrint(alloc, "sync-in/{s}", .{name});
        defer alloc.free(local);
        try job_dir.createDirPath(io, local);
        try job_dir.setFilePermissions(io, local, .fromMode(0o700), .{});
        const dir = try job_dir.openDir(io, local, .{ .iterate = true });
        return .{ .dir = dir, .path = null };
    }
}

/// writeSecretsDir writes a secrets map into `dir`: one file per entry, mode
/// 0700 (OpenSSH accepts no-access-for-others keys, and an executable entry
/// can ship a helper). Names must be simple file names.
fn writeSecretsDir(io: std.Io, dir: std.Io.Dir, secrets: std.StringHashMap([]const u8)) !void {
    var it = secrets.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (name.len == 0) return error.InvalidSecretName;
        if (std.mem.indexOfScalar(u8, name, '/') != null) return error.InvalidSecretName;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidSecretName;
        const file = try dir.createFile(io, name, .{
            .read = true,
            .truncate = true,
            .permissions = .fromMode(0o700),
        });
        defer file.close(io);
        try file.writeStreamingAll(io, entry.value_ptr.*);
    }
}

// createStagingDir allocates a fresh empty directory `sub/<n>` under the job
// dir and returns it opened for iteration.

fn createStagingDir(io: std.Io, alloc: std.mem.Allocator, job_dir: std.Io.Dir, sub: []const u8, n: u32) !std.Io.Dir {
    const path = try std.fmt.allocPrint(alloc, "{s}/{d}", .{ sub, n });
    defer alloc.free(path);
    try job_dir.createDirPath(io, path);
    return job_dir.openDir(io, path, .{ .iterate = true });
}

// resolveLowerLayer turns a mount source used as an overlay's read-only lower
// into an open host directory. A snapshot resolves through its cached
// materialization (reused across runs); a port opens the host directory it
// names. The returned directory is appended to `keep` so its fd stays open
// until the container has been spawned and the shim has mounted the overlay.
// A `drive` is rejected: an overlay's lower is read-only, so a fresh writable
// scratch dir there would only be wasted.
fn resolveLowerLayer(
    io: std.Io,
    alloc: std.mem.Allocator,
    state_dir: std.Io.Dir,
    jc: *sys.Ctx,
    ro: stores.RO,
    src: CSpawnTask.Mount.Src,
    keep: *std.ArrayList(std.Io.Dir),
) !std.Io.Dir {
    switch (src) {
        .snapshot => |root| {
            const dir = try snapshotCacheDir(io, alloc, state_dir, ro, root);
            try keep.append(alloc, dir);
            return dir;
        },
        .port => |p| {
            const port = jc.lookupPort(p) orelse return error.UnknownPort;
            const f = switch (port) {
                .fs => |f| f,
                else => return error.UnsupportedOverlayLower,
            };
            const path = try fsHostPath(io, alloc, f);
            const dir = try std.Io.Dir.openDirAbsolute(io, path, .{});
            try keep.append(alloc, dir);
            return dir;
        },
        else => return error.UnsupportedOverlayLower,
    }
}

// resolveUpperLayer turns a mount source used as an overlay's writable upper
// into the shim's upper spec: a drive (or a writable fs port) becomes a host
// directory kept open for the run; a tmpfs becomes a bounded tmpfs the shim
// mounts at the destination. A snapshot is rejected: snapshots are read-only.
fn resolveUpperLayer(
    io: std.Io,
    alloc: std.mem.Allocator,
    jc: *sys.Ctx,
    src: CSpawnTask.Mount.Src,
    keep: *std.ArrayList(std.Io.Dir),
    drive_count: *u32,
) !nnc.OverlayConfig.Upper {
    switch (src) {
        .drive => {
            const dir = try createDriveDir(io, try jc.dir(), drive_count.*);
            drive_count.* += 1;
            try keep.append(alloc, dir);
            return .{ .dir = @intCast(dir.handle) };
        },
        .tmpfs => |max_size| return .{ .tmpfs = max_size },
        .port => |p| {
            const port = jc.lookupPort(p) orelse return error.UnknownPort;
            const f = switch (port) {
                .fs => |f| f,
                else => return error.UnsupportedOverlayUpper,
            };
            if (!f.flags.allow_write) return error.UnsupportedOverlayUpper;
            const path = try fsHostPath(io, alloc, f);
            const dir = try std.Io.Dir.openDirAbsolute(io, path, .{});
            try keep.append(alloc, dir);
            return .{ .dir = @intCast(dir.handle) };
        },
        else => return error.UnsupportedOverlayUpper,
    }
}

// createDriveDir allocates a fresh empty `drive-<n>` directory under the job
// dir and returns it opened for iteration. Drives are numbered so a task may
// declare more than one; the cleanup defer removes each `drive-<n>`.
fn createDriveDir(io: std.Io, job_dir: std.Io.Dir, n: u32) !std.Io.Dir {
    var name_buf: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "drive-{d}", .{n});
    try job_dir.createDirPath(io, name);
    return job_dir.openDir(io, name, .{ .iterate = true });
}

// cleanupScratch removes the job's container scratch dirs: `rootfs` (the
// shim's cwd mountpoint; the root filesystem itself lives on a tmpfs in RAM),
// the legacy `sync-in`, the `sync-out` output staging dir, and each
// `drive-<n>`. A plain deleteTree handles everything the caller owns; a path
// it cannot remove is retried by the shim's cleanup mode, because files the
// container wrote through a mapped subordinate id are owned by that subuid on
// the host, and a directory owned by a subuid denies the caller entry. Either
// way cleanup is best-effort: the job's result is already computed, so a
// failure is reported and leaves the path in place rather than failing the
// job.
fn cleanupScratch(io: std.Io, alloc: std.mem.Allocator, job_dir: std.Io.Dir, drive_count: u32) void {
    // The caller is usually unwinding from a canceled job, and the first io
    // call here would otherwise take the delivery of that cancellation and
    // abort the cleanup, leaving the scratch behind. A shielded region defers
    // the delivery until the scratch is gone; a directory the container wrote
    // through a mapped subordinate id cannot be removed by anyone else.
    sys.beginShield();
    defer sys.endShield();

    // The cleanup shim resolves the paths itself, after entering the user
    // namespace, so build absolute paths rather than passing dir handles.
    const job_path = realDirPath(io, alloc, job_dir) catch |err| {
        warn("warning: container scratch not cleaned: cannot resolve job dir: {s}\n", .{@errorName(err)});
        return;
    };

    var paths: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "rootfs", "sync-in", "sync-out" }) |name| {
        const path = std.fs.path.join(alloc, &.{ job_path, name }) catch return;
        paths.append(alloc, path) catch return;
    }
    var d: u32 = 0;
    while (d < drive_count) : (d += 1) {
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "drive-{d}", .{d}) catch break;
        const path = std.fs.path.join(alloc, &.{ job_path, name }) catch return;
        paths.append(alloc, path) catch return;
    }

    // First pass: delete directly. This is the common case, and it covers
    // every path the caller owns without paying for a namespace setup. A path
    // that is already gone is not an error (deleteTree reports missing paths
    // as success).
    var stuck: std.ArrayList([]const u8) = .empty;
    for (paths.items) |path| {
        std.Io.Dir.cwd().deleteTree(io, path) catch stuck.append(alloc, path) catch {};
    }
    if (stuck.items.len == 0) return;

    // Second pass: hand the leftovers to a shim in cleanup mode, which enters
    // the container's id mapping and removes them as mapped root. If this
    // still fails, name what is left so it can be removed by hand.
    nnc.cleanup(io, alloc, stuck.items) catch |err| {
        warn("warning: container scratch not fully removed: {s}\n", .{@errorName(err)});
        for (stuck.items) |path| warn("  left behind: {s}\n", .{path});
    };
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
    networks: *std.ArrayList(nnc.NetworkConfig),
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
    // A stream socketpair, not a datagram one: the host blocks in recvFd until
    // the shim sends the tun fd, and only a stream pair reports EOF when the
    // shim dies before sending (a datagram pair just blocks forever, leaving
    // the host hung and the shim a zombie). See recvFd.
    switch (std.posix.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair))) {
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

/// stopProxyThreads signals and joins every tun proxy thread, so no proxy
/// outlives the container it served. Safe to call more than once: a joined
/// thread is cleared, and signaling a stop twice is harmless. Used on the
/// normal path (after the container's wait returns) and when that wait fails,
/// where the threads would otherwise stay parked on a container that is gone.
fn stopProxyThreads(tuns: []TunRuntime) void {
    for (tuns) |*t| {
        if (t.stop_fd >= 0) signalStop(t.stop_fd);
    }
    for (tuns) |*t| {
        if (t.thread) |th| {
            th.join();
            t.thread = null;
        }
    }
}

// snapshotCacheDir returns an open directory holding the materialized contents
// of `root`, cached under the executor's runtime dir keyed by the root's
// content hash. The first caller materializes into a temporary directory and
// atomically renames it into place; a caller that loses a race (in this process
// or another) opens the winner's directory. The returned directory is the
// read-only lower layer of an overlayfs mount: once published, nothing writes
// to it again.
fn snapshotCacheDir(io: std.Io, alloc: std.mem.Allocator, state_dir: std.Io.Dir, ro: stores.RO, seg: wantfs.Segment) !std.Io.Dir {
    // Hash the Segment value itself, not its contents: every field is a content-
    // addressed reference, so equal trees produce equal Segment bytes. The Null
    // store computes the hash without writing anything.
    const av = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, io, stores.Null.wo(), seg);
    var key_buf: [64]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buf, "{x:0>64}", .{av.ref.cid});

    // The generation suffix is part of the on-disk materialization format: a
    // directory written by an older materializer can be wrong even though it
    // is keyed by the right cid, and a published entry is never
    // re-materialized.
    const cache_path = "snapshot";
    try state_dir.createDirPath(io, cache_path);
    var snaps = try state_dir.openDir(io, cache_path, .{});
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
            /// devnodes binds the standard host device nodes and mqueue.
            devnodes,
            /// drive mounts a fresh, empty, writable directory backed by the
            /// host disk (created under the job's runtime dir as `drive-<n>`)
            /// and removed when the task ends. `size` is the intended capacity
            /// in bytes (currently advisory; see DESIGN.md). Unlike tmpfs, its
            /// contents never occupy RAM, so jobs that need scratch space
            /// should use a drive rather than a large root tmpfs.
            drive: u64,
            /// cache mounts a shared cache volume behind a cache capability
            /// port. The executor's cache_mode decides the backing: `.empty`
            /// gives a fresh, empty directory (hermetic); `.dirty` binds a
            /// persistent directory under the executor's state dir, shared by
            /// name across runs and tasks. See DESIGN.md.
            cache: myc.Port(void, void),
            /// overlay mounts an overlayfs: `rlayer` is the read-only lower
            /// layer and `wlayer` is the writable upper, both themselves mount
            /// sources (e.g. a snapshot lower with a drive upper). The layers
            /// are carried as AnyValues so the source is recursive without a
            /// recursive Zig type; the executor decodes each into a Src.
            overlay: Overlay,
        };

        /// Overlay is the payload of an `.overlay` mount: the read-only and
        /// writable layers, each the marshalled `Src` of the recursive mount.
        pub const Overlay = struct {
            rlayer: myc.AnyValue,
            wlayer: myc.AnyValue,
        };

        dst: []const u8,
        src: Src,
    };
    /// NetBackend is what a container tun interface is connected to. Loopback
    /// and private need no capability; internet and log each require a
    /// capability port (`.internet` and `.bytes_out` respectively).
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

/// fileOfWriter returns the std.Io.File behind a stdio capability writer.
/// `w` must point at the `interface` field of a live std.Io.File.Writer (e.g.
/// init/initStreaming/initDetect), not at a copy of the interface: the
/// concrete type is recovered the same way File.Writer's own vtable functions
/// recover it. The writer may hold buffered bytes; flush the interface before
/// using the file directly.
fn fileOfWriter(w: *std.Io.Writer) std.Io.File {
    // File.Writer.drain is public, so it doubles as the concrete-type tag.
    std.debug.assert(w.vtable.drain == &std.Io.File.Writer.drain);
    const fw: *std.Io.File.Writer = @alignCast(@fieldParentPtr("interface", w));
    return fw.file;
}

/// fileOfReader returns the std.Io.File behind a stdio capability reader.
/// `r` must point at the `interface` field of a live std.Io.File.Reader, like
/// fileOfWriter. File.Reader's vtable functions are private, so the concrete
/// type is identified by its vtable (a comptime constant built by
/// initInterface) rather than by a function pointer.
fn fileOfReader(r: *std.Io.Reader) std.Io.File {
    const ref = std.Io.File.Reader.initInterface(undefined);
    std.debug.assert(r.vtable == ref.vtable);
    const fr: *std.Io.File.Reader = @alignCast(@fieldParentPtr("interface", r));
    return fr.file;
}

/// fsHostPath resolves an fs capability's handle to the absolute host path it
/// names. The system owns the handle for the port's lifetime, so /proc/self/fd
/// resolves while the container is built. `alloc` owns the returned slice.
fn fsHostPath(io: std.Io, alloc: std.mem.Allocator, f: sys.Capability.FS) ![]const u8 {
    var proc_buf: [32]u8 = undefined;
    const proc_path = try std.fmt.bufPrint(&proc_buf, "/proc/self/fd/{d}", .{f.handle});
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.readLinkAbsolute(io, proc_path, &buf);
    return alloc.dupe(u8, buf[0..n]);
}

// cspawn spawns a container
pub fn cspawn(io: std.Io, bsys: *sys.System, s: stores.RW, x: CSpawnTask) !struct { sys.FQJobID, *sys.Job } {
    const wo = s.wo();
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init("linux.cspawn"),
        .input = try exec_root.task_marshaller.makeAnyValue(CSpawnTask, io, wo, x),
    };
    return try bsys.spawn(s.ro(), task);
}

pub fn createHostPathMountSrc(s: *sys.System, p: []const u8, perm: enum { host_rw, host_ro }) !CSpawnTask.Mount.Src {
    const io = s.io;
    const st = try std.Io.Dir.cwd().statFile(io, p, .{});
    if (st.kind == .directory) {
        const dir = try std.Io.Dir.openDirAbsolute(io, p, .{});
        defer dir.close(io);
        const mport = try s.add_port(.{ .fs = sys.Capability.FS.init(dir, perm == .host_rw) });
        return .{ .port = mport };
    }
    const file = try std.Io.Dir.openFileAbsolute(io, p, .{ .mode = if (perm == .host_rw) .read_write else .read_only });
    defer file.close(io);
    const mport = try s.add_port(.{ .fs = sys.Capability.FS.init(file, perm == .host_rw) });
    return .{ .port = mport };
}

/// taskUsesCache reports whether a linux.cspawn task declares any `cache`
/// mount. Such a task is non-hermetic: its result may depend on state that
/// persists across runs, so it must not be served from (or stored in) the
/// executor's result cache. The input is decoded into a scratch arena; an
/// input that cannot be decoded is reported as using a cache so a malformed
/// task is never cached.
pub fn taskUsesCache(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, task: sys.Task) bool {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const t = sys.unmarshalTask(
        .{.{ "cspawn", "linux.cspawn", CSpawnTask }},
        exec_root.task_marshaller,
        arena.allocator(),
        io,
        ro,
        task,
    ) catch return true;
    switch (t) {
        .cspawn => |spawn_task| {
            for (spawn_task.mounts) |m| {
                switch (m.src) {
                    .cache => return true,
                    else => {},
                }
            }
            // A network interface makes the result depend on traffic outside
            // the task, so it must never be cached.
            if (spawn_task.network.len > 0) return true;
        },
    }
    return false;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("linux_test.zig");
    _ = @import("../cache_dir.zig");
}
