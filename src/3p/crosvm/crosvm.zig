//! crosvm.zig builds the command line for a `crosvm run` invocation. It owns
//! everything specific to crosvm's CLI: resolving the binary, checking KVM,
//! the device sandbox's pivot root, memory/vCPU flags, and the block and
//! virtio-fs argument shapes. The vm executor owns staging, the task/result
//! contract, and process management.
const std = @import("std");

/// ENV_CROSVM names the crosvm binary the vm executor runs, overriding the
/// PATH lookup. `want config` reports the resolved value.
pub const ENV_CROSVM = "WANT_CROSVM";

/// Block is one staged block device to attach.
pub const Block = struct {
    /// name is the staged file's name under the job directory.
    name: []const u8,
    read_only: bool,
};

/// Share is one virtio-fs share to expose. Unlike a block device, a share is
/// already an absolute host directory: the executor shares both job-scratch
/// directories and persistent cache volumes, which live outside the job dir,
/// so the path is built by the caller rather than assuming job_dir.
pub const Share = struct {
    /// path is the absolute host directory to share.
    path: []const u8,
    /// tag is the virtio-fs tag the guest mounts, by convention fs0, fs1, ...
    /// in task order.
    tag: []const u8,
};

/// RunSpec describes one `crosvm run` invocation. Paths are built from
/// `job_dir`, which must be absolute: the child inherits want's working
/// directory, not the job dir, so relative names would resolve elsewhere.
pub const RunSpec = struct {
    /// explicit_path overrides the binary; null resolves ENV_CROSVM, then
    /// "crosvm" on PATH. An explicit binary also skips the /dev/kvm pre-check:
    /// the caller chose it, so it owns the host's suitability.
    explicit_path: ?[]const u8 = null,
    job_dir: []const u8,
    /// kernel is the staged kernel file's name under job_dir.
    kernel: []const u8,
    /// initrd is the staged initrd file's name under job_dir, if any.
    initrd: ?[]const u8 = null,
    blocks: []const Block = &.{},
    /// shares are absolute host directories to expose as virtio-fs devices,
    /// each with the tag the guest mounts.
    shares: []const Share = &.{},
    /// nets are the absolute paths of vhost-user-net backend sockets: crosvm
    /// connects each as a virtio-net device frontend (`--vhost-user
    /// type=net,socket=PATH`). The backend, not crosvm, drives the queues.
    nets: []const []const u8 = &.{},
    /// console_socket is the absolute path of a vhost-user-console backend
    /// socket, if the executor runs one. crosvm connects it as a virtio-console
    /// device (`--vhost-user type=console,socket=PATH`); the backend drives the
    /// queues and names the ports. It also adds an explicit 8250 serial
    /// console, because attaching a vhost-user console otherwise suppresses
    /// crosvm's default serial console entirely.
    console_socket: ?[]const u8 = null,
    kargs: []const []const u8 = &.{},
    /// memory_bytes is the guest RAM ceiling; zero leaves crosvm's default.
    memory_bytes: u64 = 0,
    /// cpus is the vCPU count; zero leaves crosvm's default.
    cpus: u64 = 0,
};

/// Command is the resolved argv for a crosvm run. argv[0] is the binary.
pub const Command = struct {
    argv: []const []const u8,
};

/// command resolves crosvm, checks the host, creates the device sandbox's
/// pivot root, and builds the argv for `crosvm run`.
pub fn command(alloc: std.mem.Allocator, io: std.Io, spec: RunSpec) !Command {
    const binary = try resolveCrosvm(alloc, io, binaryPath(spec.explicit_path));
    // crosvm runs VMs through KVM. Without it crosvm fails on its own (an
    // application failure, never cached), but the check turns the most common
    // host problem into a clear error before forking. An explicit binary skips
    // it: the caller owns the host's suitability.
    if (spec.explicit_path == null) try checkKvm(io);

    // crosvm's device sandbox is on by default: device emulation runs in
    // jailed child processes (minijail), pivoted into an empty root directory.
    // crosvm refuses to start when that root is missing, and the default
    // (/var/empty) is absent on many hosts, so the job carries its own under
    // its scratch dir.
    const pivot = try jobPath(alloc, spec.job_dir, "pivot");
    try std.Io.Dir.cwd().createDirPath(io, pivot);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, binary);
    try argv.append(alloc, "run");
    try argv.append(alloc, "--pivot-root");
    try argv.append(alloc, pivot);

    if (spec.memory_bytes > 0) {
        const mib = std.math.divCeil(u64, spec.memory_bytes, 1 << 20) catch unreachable;
        try argv.append(alloc, "--mem");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "size={d}", .{mib}));
    }
    if (spec.cpus > 0) {
        try argv.append(alloc, "--cpus");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "num-cores={d}", .{spec.cpus}));
    }
    // Kernel logs are noise for a build, and they cost real time: every printk
    // is a synchronous write to the emulated serial console, and the boot
    // emits ~380 informational lines. quiet + loglevel=3 keeps errors and
    // warnings. A task's own kargs come after, so it can raise the level.
    try argv.append(alloc, "-p");
    try argv.append(alloc, "quiet");
    try argv.append(alloc, "-p");
    try argv.append(alloc, "loglevel=3");
    for (spec.kargs) |karg| {
        try argv.append(alloc, "-p");
        try argv.append(alloc, karg);
    }
    if (spec.initrd) |name| {
        try argv.append(alloc, "--initrd");
        try argv.append(alloc, try jobPath(alloc, spec.job_dir, name));
    }
    for (spec.blocks) |dev| {
        const path = try jobPath(alloc, spec.job_dir, dev.name);
        try argv.append(alloc, "--block");
        try argv.append(alloc, if (dev.read_only)
            try std.fmt.allocPrint(alloc, "{s},ro=true", .{path})
        else
            path);
    }
    // Shares are tagged by the caller (fs0, fs1, ...): the task author's
    // guest mounts the tag it means, and the names are stable because the
    // list order is the task. crosvm's --shared-dir defaults to a 9p device,
    // so the type is pinned: these shares are virtio-fs. Read-only snapshots
    // are enforced by the executor clearing the staged tree's write bits; a
    // drive or cache share is left writable.
    for (spec.shares) |share| {
        try argv.append(alloc, "--shared-dir");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "{s}:{s}:type=fs", .{ share.path, share.tag }));
    }
    // Each network interface is a virtio-net device whose queues crosvm
    // exports to a vhost-user backend over the given socket. No TAP and no
    // host network privileges are involved: the backend moves the frames.
    for (spec.nets) |sock| {
        try argv.append(alloc, "--vhost-user");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "type=net,socket={s}", .{sock}));
    }
    if (spec.console_socket) |sock| {
        // A serial console for kernel and panic output: attaching a
        // vhost-user console makes crosvm skip its default serial console, so
        // keep an explicit 8250 on stdout. It writes to crosvm's stdout, which
        // the executor routes to log/console.
        try argv.append(alloc, "--serial");
        try argv.append(alloc, "type=stdout,hardware=serial,num=1,console=true");
        try argv.append(alloc, "--vhost-user");
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "type=console,socket={s},max-queue-size=256", .{sock}));
    }
    try argv.append(alloc, try jobPath(alloc, spec.job_dir, spec.kernel));

    return .{ .argv = argv.items };
}

/// binaryPath names the crosvm binary to run: the explicit override first,
/// then WANT_CROSVM, then the bare name "crosvm", which resolveCrosvm looks up
/// on PATH.
fn binaryPath(explicit: ?[]const u8) []const u8 {
    if (explicit) |p| return p;
    if (std.c.getenv(ENV_CROSVM)) |p| return std.mem.span(p);
    return "crosvm";
}

/// checkKvm reports an explicit error when /dev/kvm cannot be opened. crosvm
/// fails with a nonzero status either way (an application failure, never
/// cached), but the check turns the most common host problem into a clear
/// error before anything is staged.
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

/// jobPath joins an absolute job directory with a staged entry name.
fn jobPath(alloc: std.mem.Allocator, job_dir: []const u8, name: []const u8) ![]const u8 {
    return std.fs.path.join(alloc, &.{ job_dir, name });
}
