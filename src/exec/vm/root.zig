const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");

/// AMD64Task is the input to the vm.amd64 operator: the kernel and optional
/// initrd to boot, extra kernel command line arguments, the block devices to
/// attach, and the virtio-fs shares to expose. Every input is a
/// wantfs.Segment, so a task is exactly the bytes the VM boots with, and the
/// result depends on nothing else. A read-write input is staged as a fresh
/// copy per run, so guest writes never persist.
pub const AMD64Task = struct {
    /// kernel is the kernel image to boot (a bzImage on x86_64), a flat
    /// single-file Segment.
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
};

/// OP_AMD64 is the vm.amd64 op name. The name carries the guest architecture:
/// crosvm virtualizes with KVM, so an amd64 guest requires an amd64 host.
pub const OP_AMD64 = "vm.amd64";

/// ENV_CROSVM names the crosvm binary the vm executor runs, overriding the
/// PATH lookup. `want config` reports the resolved value.
pub const ENV_CROSVM = "WANT_CROSVM";

/// Output is what a run produced: nothing, a disk image the guest wrote (a
/// flat single-file Segment), or a directory the guest wrote (a tree
/// Segment). The variant names the device the bytes came from, so a consumer
/// knows whether to treat the Segment as a file or a tree.
pub const Output = union(enum) {
    none,
    block: wantfs.Segment,
    virtiofs: wantfs.Segment,
};

/// VmResult is the result of a successful vm run: crosvm's exit status and
/// the task's output. The status is always 0 here: any other status is an
/// application failure whose value is the status itself (32 a reset request,
/// 33 a crash, 34 a guest kernel panic, 35 a crosvm argument error, 36 a
/// watchdog reset, 1 any crosvm error such as a jail that cannot start, 255
/// killed by a signal), and the build system never caches a failure. The
/// field is kept because the status is free and keeps the result
/// self-describing.
pub const VmResult = struct {
    exit_code: u8,
    output: Output,
};

/// Executor runs amd64 VMs with crosvm (https://crosvm.dev). One VM per Task:
/// the executor stages the task's Segments into the job's scratch dir, starts
/// `crosvm run`, streams the serial console and crosvm's own logs to the job
/// logs, and captures the task's output device, if any, once the guest stops.
pub const Executor = struct {
    state_dir: std.Io.Dir,
    /// crosvm_path overrides the crosvm binary to run; null resolves the
    /// WANT_CROSVM environment variable, then "crosvm" on PATH. An explicit
    /// binary also skips the /dev/kvm pre-check: the caller chose it, so it
    /// owns the host's suitability (tests use this hook for the path that
    /// cannot be run at all).
    crosvm_path: ?[]const u8 = null,

    pub fn init(state_dir: std.Io.Dir) Executor {
        return .{ .state_dir = state_dir };
    }

    /// op_names is host-gated: crosvm runs VMs through KVM, so vm.amd64 is
    /// only offered where an amd64 host can run it. Other architectures get
    /// their own op (e.g. vm.arm64) and their own Task.
    pub const op_names: []const []const u8 = if (builtin.os.tag == .linux and builtin.cpu.arch == .x86_64)
        &.{OP_AMD64}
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
            .{.{ "amd64", OP_AMD64, AMD64Task }},
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .amd64 => |t| self.run(jc, alloc, t),
        };
    }

    fn run(self: *Executor, jc: *sys.Ctx, alloc: std.mem.Allocator, task: AMD64Task) !sys.Result {
        const io = jc.io;
        const ro = jc.store.ro();
        // The job's scratch dir is set up lazily; blocks until ready.
        const job_dir = try jc.dir();

        // Claim a slice of the job's budget for the guest; the rest stays
        // available for this executor's own Ctx.allocator scratch.
        const limits = sys.executorClaim(jc.limits);
        try jc.claim(limits);
        defer jc.release(limits);

        // Which device, if any, the run's output comes from. Validating here
        // keeps a task that declares two outputs from booting a VM at all.
        const out = try selectOutput(task);

        // Inputs are staged into the job dir as plain files and dirs: crosvm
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

        var fs_names: std.ArrayList([]const u8) = .empty;
        for (task.fs, 0..) |dev, i| {
            const name = try std.fmt.allocPrint(alloc, "fs-{d}", .{i});
            var share = try job_dir.createDirPathOpen(io, name, .{ .open_options = .{ .iterate = true } });
            switch (dev) {
                .snapshot => |seg| {
                    try wantfs.materialize(io, alloc, ro, seg, share);
                    setTreeReadOnly(io, alloc, share);
                },
                .output => {},
            }
            share.close(io);
            try staged.append(alloc, .{ .name = name, .is_dir = true });
            try fs_names.append(alloc, name);
        }

        // Resolve crosvm now that the task is known to be well-formed. A
        // malformed task (a tree handed in as a file, two outputs, ...) must
        // fail as such on every host, whether or not a crosvm exists: the
        // host's missing VMM cannot mask a task bug. The binary is resolved
        // before the fork so a missing one fails as CrosvmNotFound without
        // leaving a child unreaped.
        const crosvm = try resolveCrosvm(alloc, io, self.crosvmPath());

        // crosvm runs VMs through KVM. Without it crosvm fails on its own (an
        // application failure, never cached), but the check turns the most
        // common host problem into a clear error before forking. An explicit
        // binary skips it (see crosvm_path).
        if (self.crosvm_path == null) try checkKvm(io);

        // Absolute paths: the child inherits want's working directory, not
        // the job dir, so relative names would resolve somewhere else.
        const job_abs = try realDirPath(io, alloc, job_dir);

        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(alloc, crosvm);
        try argv.append(alloc, "run");
        // crosvm's device sandbox is on by default: device emulation runs in
        // jailed child processes (minijail), pivoted into an empty root
        // directory. crosvm refuses to start when that root is missing, and
        // the default (/var/empty) is absent on many hosts, so the job
        // carries its own under its scratch dir.
        try job_dir.createDirPath(io, "pivot");
        try argv.append(alloc, "--pivot-root");
        try argv.append(alloc, try std.fs.path.join(alloc, &.{ job_abs, "pivot" }));
        // The guest's ceilings come from the claimed slice: guest RAM maps to
        // the memory claim and the CPU bandwidth to the vCPU count. Zero means
        // no ceiling was set, so crosvm's defaults stand.
        if (limits.memory > 0) {
            const mib = std.math.divCeil(u64, limits.memory, 1 << 20) catch unreachable;
            try argv.append(alloc, "--mem");
            try argv.append(alloc, try std.fmt.allocPrint(alloc, "size={d}", .{mib}));
        }
        const cpus: u64 = if (limits.cpu == 0) 0 else @max(@as(u64, 1), limits.cpu / sys.cpu_per_core);
        if (cpus > 0) {
            try argv.append(alloc, "--cpus");
            try argv.append(alloc, try std.fmt.allocPrint(alloc, "num-cores={d}", .{cpus}));
        }
        for (task.kargs) |karg| {
            try argv.append(alloc, "-p");
            try argv.append(alloc, karg);
        }
        if (initrd) |name| {
            try argv.append(alloc, "--initrd");
            try argv.append(alloc, try std.fs.path.join(alloc, &.{ job_abs, name }));
        }
        for (block_names.items, task.block) |name, dev| {
            const path = try std.fs.path.join(alloc, &.{ job_abs, name });
            try argv.append(alloc, "--block");
            try argv.append(alloc, if (dev.read_only)
                try std.fmt.allocPrint(alloc, "{s},ro=true", .{path})
            else
                path);
        }
        // Shares are tagged by position (fs0, fs1, ...): the task author's
        // guest mounts the tag it means, and the names are stable because the
        // list order is the task. crosvm's --shared-dir defaults to a 9p
        // device, so the type is pinned: these shares are virtio-fs.
        for (fs_names.items, 0..) |name, i| {
            try argv.append(alloc, "--shared-dir");
            try argv.append(alloc, try std.fmt.allocPrint(alloc, "{s}/{s}:fs{d}:type=fs", .{ job_abs, name, i }));
        }
        try argv.append(alloc, try std.fs.path.join(alloc, &.{ job_abs, "kernel" }));

        // stdin is /dev/null: crosvm's default serial device also reads stdin
        // for console input, and there is no console to feed a build. The
        // child leads a fresh process group, so the job's cancellation path
        // (kill_pgid below) kills the VM and everything crosvm spawned.
        const child = spawnChild(io, alloc, argv.items, jc.openLog("stdout").file_writer.file, jc.openLog("stderr").file_writer.file) catch |err| switch (err) {
            // The binary resolved above, but it can disappear (or stop being
            // executable) before the fork.
            error.FileNotFound => return error.CrosvmNotFound,
            else => return err,
        };

        // Register the VM's process group so cancellation (a cancelled job,
        // or the CLI's signal handler) can kill it: the wait below is a
        // blocking waitpid that future cancellation cannot interrupt.
        jc.kill_pgid().store(child.pid, .seq_cst);
        const exit_code = child.wait() catch |err| {
            jc.kill_pgid().store(0, .seq_cst);
            return err;
        };
        jc.kill_pgid().store(0, .seq_cst);

        // Only a clean stop is a result. Any other status is an application
        // failure carrying crosvm's status: the VMM or the host failed, so
        // the failure is never cached. A failed run produces no output, the
        // staged devices go away with the job.
        if (exit_code != 0) {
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
        return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(VmResult, io, wo, result) } };
    }

    /// crosvmPath names the crosvm binary to run: the explicit override
    /// first, then WANT_CROSVM, then the bare name "crosvm", which
    /// resolveCrosvm looks up on PATH.
    fn crosvmPath(self: *Executor) []const u8 {
        if (self.crosvm_path) |p| return p;
        if (std.c.getenv(ENV_CROSVM)) |p| return std.mem.span(p);
        return "crosvm";
    }
};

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
        const n = try ro.get(io, ext.ref.cid, buf[0..ext.len]);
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
fn selectOutput(task: AMD64Task) !OutputSel {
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
    return wantfs.importPath(io, alloc, wo, try std.fs.path.join(alloc, &.{ job_abs, name }));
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

/// checkKvm reports an explicit error when /dev/kvm cannot be opened. crosvm
/// fails with a nonzero status either way (an application failure, never
/// cached), but the check turns the most common host problem into a clear
/// error before anything is staged. An explicit binary skips it (see
/// crosvm_path).
fn checkKvm(io: std.Io) !void {
    const f = std.Io.Dir.openFileAbsolute(io, "/dev/kvm", .{ .mode = .read_write }) catch {
        return error.KvmUnavailable;
    };
    f.close(io);
}

/// resolveCrosvm resolves the crosvm binary to run: a path with a directory
/// component (an explicit override, or a WANT_CROSVM value) is used as-is,
/// and a bare name (the default "crosvm") is searched on PATH. A binary that
/// cannot be executed is reported as CrosvmNotFound here, without forking a
/// child: the spawner forks first and reports the exec failure afterwards,
/// and a child that fails before exec is left unreaped (a zombie until want
/// exits). A file that exists but lacks execute permission is reported as
/// AccessDenied, matching what an exec of it would return.
fn resolveCrosvm(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, path, '/') != null) {
        std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch |err| switch (err) {
            error.FileNotFound => return error.CrosvmNotFound,
            else => return err,
        };
        return path;
    }

    // No PATH to search: leave the name to the spawner, which has its own
    // default. (The PATH environment is set on every host that runs want.)
    const path_env = std.c.getenv("PATH") orelse return path;

    var saw_denied = false;
    var it = std.mem.tokenizeScalar(u8, std.mem.span(path_env), ':');
    while (it.next()) |dir| {
        const candidate = try std.fs.path.join(alloc, &.{ dir, path });
        std.Io.Dir.cwd().access(io, candidate, .{ .execute = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.AccessDenied => {
                saw_denied = true;
                continue;
            },
            else => return err,
        };
        return candidate;
    }
    if (saw_denied) return error.AccessDenied;
    return error.CrosvmNotFound;
}

/// Proc is a child process started by spawnChild: its pid is also its process
/// group id, because the child leads its own group (so Ctx.kill_pgid can kill
/// the child and everything it spawned).
const Proc = struct {
    pid: linux.pid_t,

    /// wait blocks until the child exits and returns its status: the exit
    /// code, 255 when it was killed by a signal, or error.UnexpectedExit for
    /// anything else. The wait is a blocking waitpid, so cancellation cannot
    /// interrupt it; a cancelled job unblocks it by killing the process group
    /// (see Ctx.kill_pgid).
    fn wait(self: Proc) !u8 {
        var status: i32 = 0;
        while (true) {
            switch (linux.errno(linux.waitpid(self.pid, &status, 0))) {
                .SUCCESS => break,
                .INTR => continue,
                else => return error.WaitFailed,
            }
        }
        const word: u32 = @bitCast(status);
        if (std.posix.W.IFEXITED(word)) return std.posix.W.EXITSTATUS(word);
        if (std.posix.W.IFSIGNALED(word)) return 255;
        return error.UnexpectedExit;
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
/// missing crosvm, or an exec that fails under memory pressure — leaves a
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

test {
    _ = @import("root_test.zig");
}
