const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");
const qemu = @import("qemu");
const cache_dir = @import("../cache_dir.zig");
const vhost_net = @import("vhost_net.zig");
const vhost_user = @import("vhost_user.zig");

/// AMD64Task is the input to every vm.<arch> operator: the kernel and optional
/// initrd to boot, extra kernel command line arguments, the block devices to
/// attach, and the virtio-fs shares to expose. The guest architecture is the
/// op name, not the task: the same shape boots amd64, arm64, and riscv64
/// guests. Every input is a wantfs.Segment, so a task is exactly the bytes the
/// VM boots with, and the result depends on nothing else. A read-write input
/// is staged as a fresh copy per run, so guest writes never persist.
/// NetBackend is what a guest network interface is connected to, mirroring
/// linux.cspawn's NetBackend. `loopback` and `private` need no capability;
/// `internet` requires an internet port and forwards to the host network;
/// `log` requires a stdio port and only observes.
pub const NetBackend = union(enum) {
    loopback,
    private,
    internet: sys.System.MycPort,
    log: sys.System.MycPort,
};

/// NetworkConfig brings up one guest interface backed by a vhost-user-net
/// device. The guest names and configures the interface itself; `name` is
/// carried for diagnostics.
pub const NetworkConfig = struct {
    name: []const u8,
    backend: NetBackend,
};

// MachineTask is a task that runs on a full machine.
// This Task is suitable for running operating systems that expect to
// run in the most privellged mode.
pub const MachineTask = struct {
    /// kernel is the kernel image to boot for the op's guest architecture (a
    /// bzImage on amd64, an Image on arm64 and riscv64), a flat single-file
    /// Segment.
    kernel: wantfs.Segment,
    /// kargs are extra kernel command line arguments, passed to the VMM in
    /// order.
    kargs: []const []const u8,
    /// initrd is the initial ramdisk image, if any.
    initrd: ?wantfs.Segment,
    /// block lists the block devices to attach, in order: the guest sees them
    /// as vda, vdb, ... A read-write device is a fresh copy per run, staged
    /// from the task's Segment, so guest writes never persist. An `output`
    /// device is created empty instead, and captured when the guest stops.
    block: []const BlockDev,
    /// fs lists the virtio-fs shares, in order: the guest sees them tagged
    /// fs0, fs1, ... (the tag a guest mounts, e.g. `mount -t virtiofs fs0
    /// /mnt`). A share is either a read-only snapshot of a stored tree or the
    /// run's output directory.
    fs: []const FSDev,
    /// network lists the guest's virtio-net interfaces, in order. Each gets a
    /// vhost-user-net backend the executor listens on and QEMU connects to;
    /// the backend moves the frames to the userspace stack (usnet).
    network: []const NetworkConfig = &.{},
};

/// BlockDev is a spec for a Block device.
pub const BlockDev = struct {
    read_only: bool,
    source: Source,

    pub const Source = union(enum) {
        raw: wantfs.Segment,
        qcow2: wantfs.Segment,
        /// output is a fresh, empty disk of `size` bytes: sparse on the
        /// host, so the guest sees `size` zero bytes and the host stores
        /// only what the guest writes. The device is read-write (whatever
        /// `read_only` says) and its contents are the run's output when the
        /// guest stops. At most one output is allowed per task, counting
        /// `fs` outputs too.
        output: u64,
    };
};

/// FSDev is a virtio-fs device: a directory shared with the guest.
pub const FSDev = union(enum) {
    /// snapshot is a read-only copy of a stored tree. The staged copy is
    /// made unwritable, so the guest cannot change its own inputs; writes
    /// would be discarded anyway, since only an output share is captured.
    snapshot: wantfs.Segment,
    /// output is a fresh, empty, writable directory: the guest fills it and
    /// it is captured as the run's output when the guest stops. `size` is
    /// the intended capacity in bytes, advisory today (as for linux.cspawn
    /// drives): the directory is not size-limited by the executor.
    output: struct { size: u64 },
    /// drive is a fresh, empty, writable directory backed by the host disk,
    /// created under the job's scratch dir and removed when the task ends.
    /// It is shared over virtio-fs, so its contents never occupy guest RAM;
    /// `size` is advisory (as for linux.cspawn drives). Use it for scratch
    /// space too large for a tmpfs.
    drive: u64,
    /// cache is a named, writable directory under the executor's state dir,
    /// shared over virtio-fs by name across runs. It persists: the executor
    /// never removes it when the task ends, so a later task naming the same
    /// cache observes the earlier one's writes. A task with a cache mount is
    /// not hermetic, and the build system never caches its result (see
    /// taskUsesCache). The name is validated like linux.cspawn's cache names.
    cache: []const u8,
    /// root is a materialized copy of a stored tree shared **writable**, tagged
    /// `root` (not fsN) so the guest can pick it out and make it its real root.
    /// A guest `mount -t virtiofs root /` then `chroot("/")` so the real root
    /// is at `/` (not a subdirectory): the process is then not "chrooted" (see
    /// the kernel's current_chrooted), and a container inside can pivot_root,
    /// which a nested unshare(CLONE_NEWUSER) needs. Writes land in the job dir
    /// and are discarded, like a drive.
    root: wantfs.Segment,
};

/// OP_AMD64 is the vm.amd64 op name. The name carries the guest architecture:
/// an amd64 guest uses KVM on an amd64 host and TCG emulation elsewhere.
pub const OP_AMD64 = "vm.amd64";

/// OP_ARM64 is the vm.arm64 op name: an arm64 guest, accelerated on an arm64
/// host and TCG-emulated elsewhere.
pub const OP_ARM64 = "vm.arm64";

/// OP_RISCV64 is the vm.riscv64 op name: a riscv64 guest, accelerated on a
/// riscv64 host and TCG-emulated elsewhere.
pub const OP_RISCV64 = "vm.riscv64";

/// ENV_QEMU names the QEMU binary the vm executor runs, overriding the PATH
/// lookup. `want config` reports the resolved value.
pub const ENV_QEMU = qemu.ENV_QEMU;

/// Output is what a run produced: nothing, a disk image the guest wrote (a
/// flat single-file Segment), or a directory the guest wrote (a tree
/// Segment). The variant names the device the bytes came from, so a consumer
/// knows whether to treat the Segment as a file or a tree.
pub const Output = union(enum) {
    none,
    block: wantfs.Segment,
    virtiofs: wantfs.Segment,
};

/// VmResult is the result of a successful vm run: the VMM's exit status and
/// the task's output. The status is always 0 here; any other status is an
/// application failure whose value is the status itself, and the build system
/// never caches a failure. The field is kept because the status is free and
/// keeps the result self-describing.
pub const VmResult = struct {
    exit_code: u8,
    output: Output,
};

/// Executor runs guest VMs with QEMU (https://www.qemu.org): one VM per Task,
/// for the guest architecture the op name selects. The executor stages the
/// task's Segments into the job's scratch dir, starts a virtiofsd daemon per
/// share, starts the arch's QEMU system emulator, streams the serial console,
/// the guest's stdout/stderr, and QEMU's own logs to the job logs, and
/// captures the task's output device, if any, once the guest stops.
pub const Executor = struct {
    state_dir: std.Io.Dir,
    /// qemu_path overrides the QEMU binary to run; null resolves the
    /// WANT_QEMU environment variable, then "qemu-system-x86_64" on PATH. An
    /// explicit binary also skips the /dev/kvm pre-check: the caller chose it,
    /// so it owns the host's suitability (tests use this hook for the path
    /// that cannot be run at all).
    qemu_path: ?[]const u8 = null,
    /// virtiofsd_path overrides the virtiofsd binary behind the virtio-fs
    /// shares; null resolves WANT_VIRTIOFSD, then "virtiofsd" on PATH, then
    /// the usual libexec locations.
    virtiofsd_path: ?[]const u8 = null,

    pub fn init(state_dir: std.Io.Dir) Executor {
        return .{ .state_dir = state_dir };
    }

    /// op_names is offered on Linux for every guest architecture. A guest that
    /// matches the host runs under KVM; the others run under QEMU's TCG
    /// emulation, so there is no host-arch gate.
    pub const op_names: []const []const u8 = if (builtin.os.tag == .linux)
        &.{ OP_AMD64, OP_ARM64, OP_RISCV64 }
    else
        &.{};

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
            .{
                .{ "amd64", OP_AMD64, MachineTask },
                .{ "arm64", OP_ARM64, MachineTask },
                .{ "riscv64", OP_RISCV64, MachineTask },
            },
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .amd64 => |t| self.run(jc, alloc, .amd64, t),
            .arm64 => |t| self.run(jc, alloc, .arm64, t),
            .riscv64 => |t| self.run(jc, alloc, .riscv64, t),
        };
    }

    fn run(self: *Executor, jc: *sys.Ctx, alloc: std.mem.Allocator, arch: qemu.Arch, task: MachineTask) !sys.Result {
        const io = jc.io;
        const ro = jc.store.ro();
        // The job's scratch dir is set up lazily; blocks until ready.
        const job_dir = try jc.dir();

        // Claim a slice of the job's budget for the guest; the rest stays
        // available for this executor's own Ctx.allocator scratch. The guest's
        // RAM and cores are exactly what the task's budget carries: sizing is
        // the caller's policy (see build.downloadBudget / build.buildBudget),
        // not the executor's.
        const budget = sys.executorClaim(jc.budget);
        try jc.claim(budget);
        defer jc.release(budget);

        // Which device, if any, the run's output comes from. Validating here
        // keeps a task that declares two outputs from booting a VM at all.
        const out = try selectOutput(task);

        // Inputs are staged into the job dir as plain files and dirs: QEMU
        // opens paths, and the Segments are content addressed, so the staged
        // bytes are exactly the task's inputs. They are removed when the task
        // ends: a block image can far exceed the rest of the job dir in size.
        var staged: std.ArrayList(Staged) = .empty;
        defer cleanupStaged(io, alloc, job_dir, staged.items);

        try stageFile(jc, alloc, ro, task.kernel, job_dir, "kernel");
        try staged.append(alloc, .{ .name = "kernel" });

        var initrd: ?[]const u8 = null;
        if (task.initrd) |seg| {
            try stageFile(jc, alloc, ro, seg, job_dir, "initrd");
            try staged.append(alloc, .{ .name = "initrd" });
            initrd = "initrd";
        }

        // Absolute paths: the child inherits want's working directory, not
        // the job dir, so relative names would resolve somewhere else. Share
        // paths in particular may point outside the job dir (a cache volume),
        // so they are absolute from here on.
        const job_abs = try realDirPath(io, alloc, job_dir);

        // The vhost-user backends (virtiofsd and net) listen on AF_UNIX
        // sockets under this directory before QEMU starts. Prefer the job's
        // scratch dir, removed with the rest of the job when the run ends; see
        // openSockDir for the path-length fallback.
        var sock_threads: std.ArrayList(std.Thread) = .empty;
        var sock_listeners: std.ArrayList(i32) = .empty;
        var sock_stops: std.ArrayList(i32) = .empty;
        var sock_dir: ?[]const u8 = null;
        defer {
            for (sock_stops.items) |fd| vhost_user.wake(fd);
            for (sock_threads.items) |th| th.join();
            for (sock_stops.items) |fd| _ = linux.close(fd);
            for (sock_listeners.items) |fd| _ = linux.close(fd);
            if (sock_dir) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
        }
        sock_dir = try openSockDir(io, alloc, job_abs);

        // The guest's stdout and stderr are virtio-serial ports whose chardevs
        // write straight to these job logs; the kernel serial console writes
        // to log/console, so boot and panic output does not interleave with
        // the process logs. Opening the vmm log creates the log directory
        // before QEMU does.
        const vmm_log = jc.openLog(sys.logName("vmm")).file_writer.file;
        const stdout_path = try std.fs.path.join(alloc, &.{ job_abs, "log/stdout" });
        const stderr_path = try std.fs.path.join(alloc, &.{ job_abs, "log/stderr" });
        const console_path = try std.fs.path.join(alloc, &.{ job_abs, "log/console" });
        // QEMU's QMP monitor classifies a stop: a guest shutdown is the success
        // signal, a reset or panic a failure. It is shorter than the longest
        // vhost-user socket name, so openSockDir's length check covers it too.
        const qmp_path = try std.fmt.allocPrint(alloc, "{s}/qmp.sock", .{sock_dir.?});

        var block_names: std.ArrayList([]const u8) = .empty;
        for (task.block, 0..) |dev, i| {
            const name = try std.fmt.allocPrint(alloc, "blk-{d}", .{i});
            switch (dev.source) {
                .raw => |seg| try stageFile(jc, alloc, ro, seg, job_dir, name),
                .qcow2 => |seg| try stageFile(jc, alloc, ro, seg, job_dir, name),
                // The output disk starts empty; its holes cost nothing.
                .output => |size| try createSparse(io, job_dir, name, size),
            }
            try staged.append(alloc, .{ .name = name });
            try block_names.append(alloc, name);
        }

        // Virtio-fs shares, each with the tag its guest mounts. A snapshot is
        // materialized into the job dir and stripped of write bits; an output
        // or drive is a fresh, writable job-dir directory; a cache is a
        // persistent volume outside the job dir that cleanup must not touch.
        // QEMU has no built-in virtio-fs, so every share gets its own virtiofsd
        // daemon listening on a socket that QEMU connects to.
        const virtiofsd_bin: ?[]const u8 = if (task.fs.len > 0)
            try qemu.virtiofsd.resolve(alloc, io, self.virtiofsd_path)
        else
            null;
        var fs_daemons: std.ArrayList(qemu.virtiofsd.Daemon) = .empty;
        defer for (fs_daemons.items) |*daemon| daemon.deinit(io);
        var shares: std.ArrayList(qemu.Share) = .empty;
        var fs_names: std.ArrayList([]const u8) = .empty;
        for (task.fs, 0..) |dev, i| {
            const name = try std.fmt.allocPrint(alloc, "fs-{d}", .{i});
            const tag = switch (dev) {
                .root => "root",
                else => try std.fmt.allocPrint(alloc, "fs{d}", .{i}),
            };
            const path = switch (dev) {
                // The root share is a writable materialization: the guest
                // mounts it at / and chroots, so its own root becomes a real
                // (attached) mount and a container can pivot_root. Write bits
                // stay on so the guest can create /run, /spec, ...
                .root => |seg| blk: {
                    var dir = try job_dir.createDirPathOpen(io, name, .{ .open_options = .{ .iterate = true } });
                    try wantfs.materialize(io, alloc, ro, seg, dir);
                    dir.close(io);
                    try staged.append(alloc, .{ .name = name, .is_dir = true });
                    break :blk try std.fs.path.join(alloc, &.{ job_abs, name });
                },
                .snapshot => |seg| blk: {
                    var dir = try job_dir.createDirPathOpen(io, name, .{ .open_options = .{ .iterate = true } });
                    try wantfs.materialize(io, alloc, ro, seg, dir);
                    setTreeReadOnly(io, alloc, dir);
                    dir.close(io);
                    try staged.append(alloc, .{ .name = name, .is_dir = true });
                    break :blk try std.fs.path.join(alloc, &.{ job_abs, name });
                },
                .output => blk: {
                    var dir = try job_dir.createDirPathOpen(io, name, .{ .open_options = .{ .iterate = true } });
                    dir.close(io);
                    try staged.append(alloc, .{ .name = name, .is_dir = true });
                    break :blk try std.fs.path.join(alloc, &.{ job_abs, name });
                },
                // A drive is scratch: a fresh host-disk directory shared over
                // virtio-fs, removed with the job. `size` is advisory.
                .drive => blk: {
                    var dir = try job_dir.createDirPathOpen(io, name, .{ .open_options = .{ .iterate = true } });
                    dir.close(io);
                    try staged.append(alloc, .{ .name = name, .is_dir = true });
                    break :blk try std.fs.path.join(alloc, &.{ job_abs, name });
                },
                // A cache is persistent: create it if needed and share its
                // absolute path. It is deliberately not staged, so cleanup
                // leaves it for the next run.
                .cache => |cache_name| blk: {
                    var dir = try cache_dir.openCacheDir(io, self.state_dir, cache_name);
                    const abs = try realDirPath(io, alloc, dir);
                    dir.close(io);
                    break :blk abs;
                },
            };
            const sock_path = try std.fmt.allocPrint(alloc, "{s}/fs-{d}.sock", .{ sock_dir.?, i });
            try fs_daemons.append(alloc, try qemu.virtiofsd.start(alloc, io, virtiofsd_bin.?, sock_path, path, vmm_log));
            try shares.append(alloc, .{ .path = path, .socket = sock_path, .tag = tag });
            try fs_names.append(alloc, name);
        }

        // The guest's ceilings come from the claimed slice: guest RAM maps to
        // the memory claim and the CPU bandwidth to the vCPU count. Zero means
        // no ceiling was set, so QEMU's defaults stand.
        const cpus: u64 = if (budget.cpu == 0) 0 else @max(@as(u64, 1), budget.cpu / sys.cpu_per_core);

        var block_specs: std.ArrayList(qemu.Block) = .empty;
        for (block_names.items, task.block) |name, dev| {
            const format: qemu.Format = switch (dev.source) {
                .qcow2 => .qcow2,
                else => .raw,
            };
            try block_specs.append(alloc, .{ .name = name, .read_only = dev.read_only, .format = format });
        }

        // Network interfaces: one vhost-user-net backend per task entry. The
        // backend listens on a socket under the run dir before QEMU starts,
        // and QEMU connects to it as a virtio-net frontend. The guest sees
        // the fixed addressing the userspace stack (usnet) expects: guest
        // 10.0.2.15, gateway 10.0.2.2.
        var net_socks: std.ArrayList([]const u8) = .empty;
        for (task.network, 0..) |n, i| {
            if (n.name.len == 0) return error.InvalidInterfaceName;
            const forward = switch (n.backend) {
                .loopback, .private => false,
                .internet => |token| blk: {
                    const port = jc.lookupPort(token) orelse return error.UnknownPort;
                    switch (port) {
                        .internet => {},
                        else => return error.InvalidInternetPort,
                    }
                    break :blk true;
                },
                .log => |token| blk: {
                    const port = jc.lookupPort(token) orelse return error.UnknownPort;
                    switch (port) {
                        .stdout, .stderr => {},
                        else => return error.InvalidLogPort,
                    }
                    break :blk false;
                },
            };
            const sock_path = try std.fmt.allocPrint(alloc, "{s}/net-{d}.sock", .{ sock_dir.?, i });
            const listen_fd = try vhost_user.listenUnix(sock_path);
            try sock_listeners.append(alloc, listen_fd);
            const stop_fd = try vhost_user.makeWakeFd();
            try sock_stops.append(alloc, stop_fd);
            const net_cfg = vhost_net.Config{
                .ip = .{ 10, 0, 2, 15 },
                .peer = .{ 10, 0, 2, 2 },
                .log_fd = -1,
                .forward = forward,
            };
            const th = try std.Thread.spawn(.{}, serveNet, .{ alloc, listen_fd, net_cfg, stop_fd });
            try sock_threads.append(alloc, th);
            try net_socks.append(alloc, sock_path);
        }

        // Resolve QEMU now that the task is known to be well-formed. A
        // malformed task (a tree handed in as a file, two outputs, ...) must
        // fail as such on every host, whether or not a QEMU exists: the
        // host's missing VMM cannot mask a task bug. The binary is resolved
        // before the fork so a missing one fails as QemuNotFound without
        // leaving a child unreaped.
        const command = try qemu.command(alloc, io, .{
            .arch = arch,
            .explicit_path = self.qemu_path,
            .job_dir = job_abs,
            .kernel = "kernel",
            .initrd = initrd,
            .blocks = block_specs.items,
            .shares = shares.items,
            .nets = net_socks.items,
            .stdout_path = stdout_path,
            .stderr_path = stderr_path,
            .console_path = console_path,
            .qmp_socket = qmp_path,
            .kargs = task.kargs,
            .memory_bytes = budget.memory,
            .cpus = cpus,
        });

        // stdin is /dev/null: there is no console to feed a build. The child
        // leads a fresh process group, so the job's cancellation path
        // (kill_pgid below) kills the VM and everything QEMU spawned. QEMU's
        // own stdout and stderr both go to the vmm log; the guest's serial
        // console and process streams go to their own logs through the
        // chardevs built above.
        const child = spawnChild(io, alloc, command.argv, vmm_log, vmm_log) catch |err| switch (err) {
            // The binary resolved above, but it can disappear (or stop being
            // executable) before the fork.
            error.FileNotFound => return error.QemuNotFound,
            else => return err,
        };

        // Register the VM's process group so cancellation (a cancelled job,
        // or the CLI's signal handler) can kill it. The wait is an async
        // child wait (a zio/io_uring waitid): it does not block the runtime
        // thread, and it is a cancellation point, so a cancelled job
        // interrupts it after killContainer has killed QEMU's group.
        jc.kill_pgid().store(child.pid, .seq_cst);
        // Watch QEMU's QMP monitor so a guest shutdown (success) can be told
        // from a reset or panic (failure). The watcher stops QEMU once it has
        // an answer, which releases the wait below.
        var qmp_outcome = std.atomic.Value(u8).init(@backingInt(qemu.qmp.Outcome.unknown));
        const qmp_thread = try std.Thread.spawn(.{}, qmpWatch, .{ io, qmp_path, &qmp_outcome, child.pid });
        defer qmp_thread.join();

        const term = child.wait(io) catch |err| {
            jc.kill_pgid().store(0, .seq_cst);
            return err;
        };
        jc.kill_pgid().store(0, .seq_cst);

        // A guest shutdown is the only success. A status of 0 without that
        // event means QEMU stopped for some other reason, so it fails too.
        const outcome: qemu.qmp.Outcome = @fromBackingInt(@intCast(qmp_outcome.load(.acquire)));
        const exit_code: u8 = if (outcome == .success) 0 else switch (term) {
            .exited => |code| if (code == 0) 1 else code,
            .signal => 255,
            else => return error.UnexpectedExit,
        };

        // Only a clean stop is a result. Any other status is an application
        // failure carrying the VMM's status: the VMM or the host failed, so
        // the failure is never cached. A failed run produces no output, the
        // staged devices go away with the job.
        if (exit_code != 0) {
            // warn, not err: a non-zero status is a legitimate failure value
            // this path returns on purpose (e.g. the bogus-kernel test), so it
            // must not trip the test harness's error-log accounting.
            std.log.warn("vm.{s}: QEMU exited with status {d} (see this job's vmm log for its output)", .{ @tagName(arch), exit_code });
            return .{ .err = try exec_root.task_marshaller.makeAnyValue(u8, io, jc.store.wo(), exit_code) };
        }

        // Capture the output device the task declared, if any. A block
        // output is a disk image (flat file); a virtio-fs output is the
        // share directory (tree).
        const wo = jc.store.wo();
        const output: Output = switch (out) {
            .none => .none,
            .block => |i| .{ .block = try importStaged(io, alloc, wo, job_abs, block_names.items[i]) },
            .fs => |i| .{ .virtiofs = try importStaged(io, alloc, wo, job_abs, fs_names.items[i]) },
        };

        const result = VmResult{ .exit_code = exit_code, .output = output };
        const value = try exec_root.task_marshaller.makeAnyValue(VmResult, io, wo, result);
        // The output Segment's paths were only needed to marshal the result.
        switch (output) {
            .none => {},
            .block, .virtiofs => |seg| seg.deinit(alloc),
        }
        return .{ .ok = .{ .value = value } };
    }
};

/// serveNet runs one vhost-user-net backend, reporting a failure to the vmm
/// log so a protocol or mapping error is not silently swallowed by the thread.
fn serveNet(alloc: std.mem.Allocator, listen_fd: i32, cfg: vhost_net.Config, stop_fd: i32) void {
    vhost_net.serve(alloc, listen_fd, cfg, stop_fd) catch |err| {
        std.log.err("vm: vhost-user-net backend failed: {s}", .{@errorName(err)});
    };
}

/// qmpWatch reads QEMU's QMP monitor and records why the VM stopped, then stops
/// QEMU so the executor's child wait returns. It always stops QEMU, so a
/// monitor that cannot be reached does not leave a guest-shutdown VM running.
fn qmpWatch(io: std.Io, socket_path: []const u8, outcome: *std.atomic.Value(u8), pid: linux.pid_t) void {
    const result = qemu.qmp.watch(io, socket_path);
    outcome.store(@backingInt(result), .release);
    _ = linux.kill(-pid, linux.SIG.TERM);
}

/// openSockDir chooses the directory for the vhost-user sockets. The job's
/// scratch dir is preferred, so the sockets are removed with the rest of the
/// job. An AF_UNIX pathname is capped near 108 bytes, though, and a deep state
/// dir can exceed that, so fall back to a short per-run directory under /tmp
/// when the preferred path leaves too little room for the longest socket name.
/// The caller removes the returned directory (best effort) when the run ends.
fn openSockDir(io: std.Io, alloc: std.mem.Allocator, job_abs: []const u8) ![]const u8 {
    const preferred = try std.fs.path.join(alloc, &.{ job_abs, "sock" });
    // "net-<n>.sock" is the longest name the executor creates; leave room for
    // the slash, the name, and the NUL terminator the kernel counts.
    if (preferred.len + "/net-9999.sock".len < 108) {
        try std.Io.Dir.cwd().createDirPath(io, preferred);
        std.Io.Dir.cwd().setFilePermissions(io, preferred, .fromMode(0o700), .{}) catch {};
        return preferred;
    }
    var nonce_bytes: [8]u8 = undefined;
    std.Io.random(io, &nonce_bytes);
    const nonce = std.mem.readInt(u64, &nonce_bytes, .little);
    const dir = try std.fmt.allocPrint(alloc, "/tmp/want-vm-{x}", .{nonce});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    std.Io.Dir.cwd().setFilePermissions(io, dir, .fromMode(0o700), .{}) catch {};
    return dir;
}

/// stageFile streams the flat single-file Segment `seg` into `dir` as `name`.
/// The segment must hold exactly one regular file at its root (the shape
/// importPath produces for a file); a tree segment is rejected. Extents are
/// copied one blob at a time, so an image larger than the job's memory still
/// stages. A partial file is removed on failure, so cleanup never sees one.
fn stageFile(jc: *sys.Ctx, alloc: std.mem.Allocator, ro: stores.RO, seg: wantfs.Segment, dir: std.Io.Dir, name: []const u8) !void {
    const io = jc.io;
    var it = try wantfs.Iter.init(io, alloc, ro, seg, .{});
    defer it.deinit();

    const first = (try it.next(io)) orelse return error.MissingInfoEntry;
    // A file's single entry sits at the empty path. A tree Segment's entries
    // are the files inside it (the root directory is implicit), so a non-empty
    // first path means a tree was handed in place of a file.
    if (first.key.path.len != 0) return error.NotAFile;
    const info = switch (first.value) {
        .info => |info| info,
        else => return error.MissingInfoEntry,
    };
    // An explicit directory entry means a tree too. Permission-only modes (no
    // type bits) count as regular files.
    if (info.mode & 0o170000 == 0o040000) return error.NotAFile;

    var file = try dir.createFile(io, name, .{});
    var complete = false;
    defer {
        file.close(io);
        if (!complete) dir.deleteFile(io, name) catch {};
    }

    const buf = try alloc.alloc(u8, stores.MAX_BLOB_SIZE);
    while (try it.next(io)) |entry| {
        const ext = switch (entry.value) {
            .extent => |ext| ext,
            .info => return error.UnexpectedInfoEntry,
        };
        const n = try ro.get(io, ext.ref, buf[0..ext.len]);
        if (n != ext.len) return error.InvalidLoadSize;
        try file.writeStreamingAll(io, buf[0..n]);
    }
    complete = true;
}

/// Staged is one executor-created entry in the job's scratch dir: an input it
/// wrote (a file) or a share it created (a directory).
const Staged = struct {
    name: []const u8,
    is_dir: bool = false,
};

/// OutputSel says which device the run's output comes from, if any: an index
/// into the task's `block` or `fs` list.
const OutputSel = union(enum) {
    none,
    block: usize,
    fs: usize,
};

/// selectOutput reports the task's output device, enforcing the task's
/// contract: at most one output, counting block devices and shares together;
/// an output device is writable and nonzero-sized. A violation is an
/// application error (never cached): it is a property of the task, not of
/// the host.
fn selectOutput(task: MachineTask) !OutputSel {
    var out: OutputSel = .none;
    for (task.block, 0..) |dev, i| {
        const size = switch (dev.source) {
            .output => |size| size,
            else => continue,
        };
        if (size == 0) return error.InvalidOutputSize;
        if (dev.read_only) return error.OutputNotWritable;
        switch (out) {
            .none => out = .{ .block = i },
            else => return error.TooManyOutputs,
        }
    }
    for (task.fs, 0..) |dev, i| {
        const size = switch (dev) {
            .output => |o| o.size,
            else => continue,
        };
        if (size == 0) return error.InvalidOutputSize;
        switch (out) {
            .none => out = .{ .fs = i },
            else => return error.TooManyOutputs,
        }
    }
    return out;
}

/// importStaged captures the staged file or directory `name` under `job_abs`
/// into the store, as a flat Segment for a file and a tree Segment for a
/// directory.
fn importStaged(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, job_abs: []const u8, name: []const u8) !wantfs.Segment {
    const full = try std.fs.path.join(alloc, &.{ job_abs, name });
    defer alloc.free(full);
    return wantfs.importPath(io, alloc, wo, full);
}

/// createSparse creates an empty file of `size` bytes in `dir`: the output
/// disk's holes are free until the guest writes them.
fn createSparse(io: std.Io, dir: std.Io.Dir, name: []const u8, size: u64) !void {
    var file = try dir.createFile(io, name, .{});
    var complete = false;
    defer {
        file.close(io);
        if (!complete) dir.deleteFile(io, name) catch {};
    }
    try file.setLength(io, size);
    complete = true;
}

/// setTreeReadOnly clears the write bits across the staged tree `dir`, so the
/// guest cannot change a snapshot it was given. It is best-effort: the copy
/// is discarded when the task ends, so a failure only means the guest could
/// write into a directory that is about to be thrown away.
fn setTreeReadOnly(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) void {
    var walker = dir.walk(alloc) catch return;
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        switch (entry.kind) {
            .file, .directory => {},
            else => continue,
        }
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        const mode = stat.permissions.toMode() & 0o7777 & ~@as(std.posix.mode_t, 0o222);
        entry.dir.setFilePermissions(io, entry.basename, .fromMode(mode), .{}) catch {};
    }
    dir.setPermissions(io, .fromMode(0o555)) catch {};
}

/// makeTreeWritable gives the directories of the staged tree `name` their
/// write bit back, so cleanup can remove them: the children of a read-only
/// directory cannot be unlinked otherwise. Best-effort, like cleanupStaged.
fn makeTreeWritable(io: std.Io, alloc: std.mem.Allocator, parent: std.Io.Dir, name: []const u8) void {
    var dir = parent.openDir(io, name, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = dir.walk(alloc) catch return;
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        const mode = stat.permissions.toMode() & 0o7777 | 0o200;
        entry.dir.setFilePermissions(io, entry.basename, .fromMode(mode), .{}) catch {};
    }
    dir.setPermissions(io, .fromMode(0o755)) catch {};
}

/// cleanupStaged removes the staged inputs and share dirs when the task ends.
/// It is best-effort: the result is already computed, so a failure leaves the
/// entry (and the job dir cleanup can have it) rather than failing the task.
/// The shield defers a cancellation delivered mid-cleanup so the entries
/// still go.
fn cleanupStaged(io: std.Io, alloc: std.mem.Allocator, job_dir: std.Io.Dir, staged: []const Staged) void {
    sys.beginShield();
    defer sys.endShield();
    for (staged) |s| {
        if (s.is_dir) {
            makeTreeWritable(io, alloc, job_dir, s.name);
            job_dir.deleteTree(io, s.name) catch {};
        } else {
            job_dir.deleteFile(io, s.name) catch {};
        }
    }
}

/// Proc is a child process started by spawnChild: its pid is also its process
/// group id, because the child leads its own group (so Ctx.kill_pgid can kill
/// the child and everything it spawned).
const Proc = struct {
    pid: linux.pid_t,

    /// wait waits for the child to exit and returns its Term. It goes through
    /// the Io runtime's async child wait (zio's io_uring waitid), so it does
    /// not block the runtime thread and a cancelled job interrupts it; the
    /// child is killed by the job's cancellation path (kill_pgid) or dies with
    /// this process through the child's PR_SET_PDEATHSIG.
    fn wait(self: Proc, io: std.Io) !std.process.Child.Term {
        var child: std.process.Child = .{
            .id = self.pid,
            .thread_handle = {},
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        };
        return child.wait(io);
    }
};

/// spawnChild starts `argv` as a child process whose stdin is /dev/null, whose
/// stdout and stderr are the given files, and which leads its own process
/// group. On any failure up to and including the exec, the child is reaped
/// before the error is returned, so no zombie is left behind.
///
/// WORKAROUND(std-spawn-reap): this exists only because std.process.spawn
/// (std.Io.Threaded.processSpawnPosix) forks the child and reports its
/// pre-exec error without a waitpid, so a spawn that fails before exec — a
/// missing QEMU, or an exec that fails under memory pressure — leaves a
/// zombie until want exits. Delete this helper and go back to
/// std.process.spawn once the runtime we spawn through reaps the child on a
/// failed spawn: zio carries the fix (processSpawnImpl in
/// zig-pkg/zio-*/src/io.zig has a TODO to implement its own fork+exec
/// wrapper), and the std error path is the underlying bug.
fn spawnChild(
    io: std.Io,
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    stdout: std.Io.File,
    stderr: std.Io.File,
) !Proc {
    // Marshal everything the child needs before the fork: between fork and
    // exec the child may only run async-signal-safe code, and it must not
    // allocate (the allocator may be a libc allocator).
    const argv_z = try alloc.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |arg, i| {
        argv_z[i] = (try alloc.dupeSentinel(u8, arg, 0)).ptr;
    }

    const devnull = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .read_write });
    defer devnull.close(io);

    // The child writes its errno here when it fails before (or at) the exec.
    // CLOEXEC makes a successful exec close the write end, which the parent
    // reads as EOF.
    var err_pipe: [2]linux.fd_t = undefined;
    switch (linux.errno(linux.pipe2(&err_pipe, .{ .CLOEXEC = true }))) {
        .SUCCESS => {},
        else => |e| return errnoError(e),
    }

    const rc = linux.fork();
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| {
            _ = linux.close(err_pipe[0]);
            _ = linux.close(err_pipe[1]);
            return errnoError(e);
        },
    }
    if (rc == 0) {
        // Child: no allocation, no std.Io, and no cleanup that could run on
        // the way out — just the stdio/exec sequence and an exit.
        _ = linux.close(err_pipe[0]);
        var err = dupStdio(devnull.handle, 0);
        if (err == .SUCCESS) err = dupStdio(stdout.handle, 1);
        if (err == .SUCCESS) err = dupStdio(stderr.handle, 2);
        if (err == .SUCCESS) err = linux.errno(linux.setpgid(0, 0));
        // Die if the parent (want) dies, on every exit path, not only the
        // job's cancellation path: ctrl-c, a crash, or any early exit must
        // never leave QEMU running.
        if (err == .SUCCESS) err = linux.errno(linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0));
        if (err == .SUCCESS) err = linux.errno(linux.execve(argv_z[0].?, @ptrCast(argv_z.ptr), @ptrCast(std.c.environ)));
        const code: [2]u8 = @bitCast(@backingInt(err));
        _ = linux.write(err_pipe[1], &code, code.len);
        linux.exit(127);
    }

    _ = linux.close(err_pipe[1]);
    const child_pid: linux.pid_t = @intCast(rc);
    var err_buf: [2]u8 = undefined;
    var got: usize = 0;
    while (got < err_buf.len) {
        const n = linux.read(err_pipe[0], err_buf[got..].ptr, err_buf.len - got);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) break; // Exec succeeded: the CLOEXEC write end closed.
                got += n;
            },
            .INTR => continue,
            // An unreadable pipe leaves the child's fate unknown; treat it as
            // a successful exec (Proc.wait then reaps it) rather than guess.
            else => break,
        }
    }
    _ = linux.close(err_pipe[0]);
    if (got == err_buf.len) {
        // The child failed before exec: reap it, then report the errno it
        // sent, under the name std.process.spawn would have used.
        var status: i32 = 0;
        _ = linux.waitpid(child_pid, &status, 0);
        const err: u16 = @bitCast(err_buf);
        return errnoError(@fromBackingInt(@intCast(err)));
    }
    return .{ .pid = child_pid };
}

/// dupStdio makes `new` a copy of `old`, clearing CLOEXEC on the copy so it
/// survives the exec. dup2 is a no-op when the numbers already match (and
/// would leave CLOEXEC set), so that case clears the flag directly.
fn dupStdio(old: linux.fd_t, new: linux.fd_t) std.posix.E {
    if (old == new) {
        const rc = linux.fcntl(old, linux.F.GETFD, 0);
        const err = linux.errno(rc);
        if (err != .SUCCESS) return err;
        return linux.errno(linux.fcntl(old, linux.F.SETFD, rc & ~@as(usize, linux.FD_CLOEXEC)));
    }
    return linux.errno(linux.dup2(old, new));
}

/// errnoError maps a raw syscall errno to the error it stands for, using the
/// name std.process.SpawnError would have produced where one exists.
fn errnoError(e: std.posix.E) anyerror {
    return switch (e) {
        .NOENT => error.FileNotFound,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .NOMEM, .AGAIN => error.SystemResources,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        else => error.Unexpected,
    };
}

// realDirPath resolves `dir` to an absolute host filesystem path.
fn realDirPath(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.realPath(dir, io, &buf);
    return alloc.dupe(u8, buf[0..n]);
}

/// taskUsesCache reports whether a vm.<arch> task is non-hermetic: it declares
/// a `cache` share (state that persists across runs) or any network interface
/// (traffic that is not a function of the task). Such a result must not be
/// served from (or stored in) the executor's result cache. The input is
/// decoded into a scratch arena; an input that cannot be decoded is reported
/// as using a cache so a malformed task is never cached. A `drive` is
/// different: it is fresh per run, so it does not make the task non-hermetic.
pub fn taskUsesCache(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, task: sys.Task) bool {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const t = sys.unmarshalTask(
        .{
            .{ "amd64", OP_AMD64, MachineTask },
            .{ "arm64", OP_ARM64, MachineTask },
            .{ "riscv64", OP_RISCV64, MachineTask },
        },
        exec_root.task_marshaller,
        arena.allocator(),
        io,
        ro,
        task,
    ) catch return true;
    switch (t) {
        .amd64, .arm64, .riscv64 => |vm_task| {
            for (vm_task.fs) |dev| {
                switch (dev) {
                    .cache => return true,
                    else => {},
                }
            }
            if (vm_task.network.len > 0) return true;
        },
    }
    return false;
}

test {
    _ = @import("root_test.zig");
    _ = @import("vhost_net.zig");
}
