//! virtiofsd.zig manages the external virtiofsd daemons QEMU uses to serve
//! virtio-fs shares. QEMU has no built-in virtio-fs device: each share is a
//! `vhost-user-fs-pci` device whose backend is one virtiofsd process listening
//! on a unix socket. The executor starts the daemon before QEMU (which
//! connects to it as a client), and the daemon exits on its own when QEMU
//! closes the connection, so no explicit stop is needed on a clean run.
const std = @import("std");

/// ENV_VIRTIOFSD names the virtiofsd binary the vm executor runs, overriding
/// the PATH lookup. `want config` reports the resolved value.
pub const ENV_VIRTIOFSD = "WANT_VIRTIOFSD";

/// DEFAULT_BINARY is the daemon's name on PATH.
pub const DEFAULT_BINARY = "virtiofsd";

/// FALLBACK_PATHS are tried after WANT_VIRTIOFSD and PATH. Distributions that
/// separate virtiofsd from QEMU install it under libexec/lib rather than bin
/// (Arch: /usr/lib/virtiofsd, Fedora: /usr/libexec/virtiofsd, older QEMU:
/// /usr/lib/qemu/virtiofsd), and those directories are not usually on PATH.
const FALLBACK_PATHS = [_][]const u8{
    "/usr/libexec/virtiofsd",
    "/usr/lib/virtiofsd",
    "/usr/lib/qemu/virtiofsd",
};

/// Daemon is one running virtiofsd serving one shared directory. The executor
/// keeps a list of them and releases each with deinit when the task ends.
pub const Daemon = struct {
    child: std.process.Child,

    /// deinit stops the daemon if it is still running and reaps it. On a clean
    /// run the daemon has already exited (QEMU closed the socket), so the kill
    /// waits for the exit and reaps the process. `kill` is idempotent and owns
    /// the reap, so `wait` is never called after it.
    pub fn deinit(self: *Daemon, io: std.Io) void {
        self.child.kill(io);
    }
};

/// resolve returns the virtiofsd binary to run: an explicit override, then
/// WANT_VIRTIOFSD, then the default on PATH, then the well-known libexec
/// locations. A path with a directory component is used as-is. A binary that
/// cannot be executed is VirtiofsdNotFound here, before anything is forked.
pub fn resolve(alloc: std.mem.Allocator, io: std.Io, explicit: ?[]const u8) ![]const u8 {
    const path = binaryPath(explicit);
    if (std.mem.indexOfScalar(u8, path, '/') != null) {
        std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch |err| switch (err) {
            error.FileNotFound => return error.VirtiofsdNotFound,
            else => return err,
        };
        return path;
    }

    var saw_denied = false;
    if (std.c.getenv("PATH")) |path_env| {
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
    }
    for (FALLBACK_PATHS) |candidate| {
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
    return error.VirtiofsdNotFound;
}

/// start launches `binary` serving `shared_dir` on `socket_path`, routing its
/// stdout and stderr to `log`, and waits until the socket is accepting
/// connections. The daemon runs with its default user-namespace sandbox and
/// the `auto` caching policy. `socket_path` must not already exist.
pub fn start(
    alloc: std.mem.Allocator,
    io: std.Io,
    binary: []const u8,
    socket_path: []const u8,
    shared_dir: []const u8,
    log: std.Io.File,
) !Daemon {
    std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, binary);
    try argv.append(alloc, try std.fmt.allocPrint(alloc, "--socket-path={s}", .{socket_path}));
    try argv.append(alloc, try std.fmt.allocPrint(alloc, "--shared-dir={s}", .{shared_dir}));
    try argv.append(alloc, "--sandbox=namespace");
    const uid = std.os.linux.getuid();
    const gid = std.os.linux.getgid();
    try argv.append(alloc, try std.fmt.allocPrint(alloc, "--uid-map=:0:{d}:1:", .{uid}));
    try argv.append(alloc, try std.fmt.allocPrint(alloc, "--gid-map=:0:{d}:1:", .{gid}));
    try argv.append(alloc, "--cache=auto");

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
    });
    errdefer {
        child.kill(io);
    }

    // The daemon creates the listening socket once it is ready; poll for it so
    // QEMU, which connects immediately, does not race startup.
    for (0..1000) |_| {
        if (std.Io.Dir.accessAbsolute(io, socket_path, .{})) |_| {
            return .{ .child = child };
        } else |_| {}
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    return error.VirtiofsdTimeout;
}

/// binaryPath names the daemon: the explicit override first, then
/// WANT_VIRTIOFSD, then the default.
fn binaryPath(explicit: ?[]const u8) []const u8 {
    if (explicit) |p| return p;
    if (std.c.getenv(ENV_VIRTIOFSD)) |p| return std.mem.span(p);
    return DEFAULT_BINARY;
}
