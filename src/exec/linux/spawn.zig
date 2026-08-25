const std = @import("std");
const linux = std.os.linux;
const config = @import("config.zig");

const ContainerConfig = config.ContainerConfig;

const shim_binary = @embedFile("../../embedded/want-shim");

pub const FDConfig = union(enum) {
    /// inherit the corresponding file descriptor from this process.
    inherit,
    closed,
    file: std.Io.File,
};

pub const SpawnConfig = struct {
    binary: []const u8,
    args: []const []const u8,
    env: []const []const u8,
    /// root is where the containers rootfs will go.
    /// it must be empty, when the shim reads it.
    root: std.Io.Dir,
    mounts: []const config.MountConfig,
    network: []const config.NetworkConfig,
    /// fds are the file descriptors that are passed to the container.
    fds: []const config.FdConfig,
    stdin: FDConfig,
    stdout: FDConfig,
    stderr: FDConfig,
};

fn fdConfigNumber(fd_cfg: config.FdConfig) i32 {
    return switch (fd_cfg) {
        .inherit => |fd| @intCast(fd),
    };
}

pub fn spawn(io: std.Io, alloc: std.mem.Allocator, cfg: SpawnConfig) !std.process.Child {
    // The payload is moved onto fd 4 (the reserved main fd). Relocate any
    // inherited fds (from stdin/seed mounts/fds) that already occupy fd 4 so
    // the move does not clobber them; the shim memfd is created after these
    // fds are open, so it can never collide with them.
    //
    // We collect every fd the shim must keep open: the explicit inherit fds,
    // plus the donor directory fd of each seeded mount.
    var relocated = std.AutoHashMap(i32, i32).init(alloc);
    defer relocated.deinit();

    const shimFdFor = struct {
        fn get(rc: *std.AutoHashMap(i32, i32), fd: i32) !i32 {
            if (fd == 4) {
                if (rc.get(fd)) |existing| return existing;
                const new_fd = try dupFd(fd);
                closeFd(fd);
                try rc.put(fd, new_fd);
                return new_fd;
            }
            return fd;
        }
    }.get;

    var shim_fds = std.ArrayList(config.FdConfig).empty;
    defer shim_fds.deinit(alloc);

    for (cfg.fds) |fd_cfg| {
        const fd_num = fdConfigNumber(fd_cfg);
        const shim_fd = try shimFdFor(&relocated, fd_num);
        try shim_fds.append(alloc, .{ .inherit = @intCast(shim_fd) });
    }

    var mounts = std.ArrayList(config.MountConfig).empty;
    defer mounts.deinit(alloc);
    for (cfg.mounts) |mc| {
        switch (mc.src) {
            .seeded => |spfd| {
                const shim_fd = try shimFdFor(&relocated, @intCast(spfd));
                try mounts.append(alloc, .{ .dst = mc.dst, .src = .{ .seeded = @intCast(shim_fd) } });
                // Keep the donor directory open in the shim until it is copied
                // and closed, so closeExtraFds does not reap it.
                try shim_fds.append(alloc, .{ .inherit = @intCast(shim_fd) });
            },
            else => try mounts.append(alloc, mc),
        }
    }

    const payload_fd = try createExecutableMemfd("want-payload", cfg.binary);
    errdefer closeFd(payload_fd);

    const target_fd: i32 = 4;
    const restore_fd = try replaceFd(payload_fd, target_fd);
    defer restore_fd.restore();

    const container_cfg = ContainerConfig{
        .main = @intCast(target_fd),
        .args = cfg.args,
        .env = cfg.env,
        .mounts = mounts.items,
        .network = cfg.network,
        .fds = shim_fds.items,
    };

    for (container_cfg.fds) |fd_cfg| {
        const fd_num = fdConfigNumber(fd_cfg);
        const flags = linux.fcntl(fd_num, linux.F.GETFD, 0);
        if (std.posix.errno(flags) == .SUCCESS) {
            _ = linux.fcntl(fd_num, linux.F.SETFD, flags & ~@as(usize, linux.FD_CLOEXEC));
        }
    }

    const shim_fd = try createExecutableMemfd("want-shim", shim_binary);
    defer closeFd(shim_fd);

    var shim_path_buf: [64]u8 = undefined;
    const shim_path = try std.fmt.bufPrint(&shim_path_buf, "/proc/self/fd/{d}", .{shim_fd});

    var json_buf: std.Io.Writer.Allocating = .init(alloc);
    defer json_buf.deinit();
    try std.json.Stringify.value(container_cfg, .{}, &json_buf.writer);

    const argv = [_][]const u8{ shim_path, json_buf.written() };
    return std.process.spawn(io, .{
        .argv = argv[0..],
        .cwd = .{ .dir = cfg.root },
        .stdin = switch (cfg.stdin) {
            .inherit => .inherit,
            .closed => .close,
            .file => |f| .{ .file = f },
        },
        .stdout = switch (cfg.stdout) {
            .inherit => .inherit,
            .closed => .close,
            .file => |f| .{ .file = f },
        },
        .stderr = switch (cfg.stderr) {
            .inherit => .inherit,
            .closed => .close,
            .file => |f| .{ .file = f },
        },
    });
}

const FdRestore = struct {
    had_old: bool,
    backup_fd: i32,
    target_fd: i32,

    fn restore(self: FdRestore) void {
        if (self.had_old) {
            _ = linux.dup3(self.backup_fd, self.target_fd, 0);
            closeFd(self.backup_fd);
            return;
        }
        closeFd(self.target_fd);
    }
};

fn replaceFd(payload_fd: i32, target_fd: i32) !FdRestore {
    if (payload_fd == target_fd) {
        return .{ .had_old = false, .backup_fd = -1, .target_fd = target_fd };
    }

    const backup_fd: i32 = backup: {
        const rc = linux.dup(target_fd);
        switch (std.posix.errno(rc)) {
            .SUCCESS => break :backup @intCast(rc),
            .BADF => break :backup -1,
            else => |err| return errnoToError(err),
        }
    };

    try checkSyscall(linux.dup3(payload_fd, target_fd, 0));
    closeFd(payload_fd);

    return .{
        .had_old = backup_fd != -1,
        .backup_fd = backup_fd,
        .target_fd = target_fd,
    };
}

fn createExecutableMemfd(name: []const u8, content: []const u8) !i32 {
    const name_z = try std.heap.page_allocator.dupeSentinel(u8, name, 0);
    defer std.heap.page_allocator.free(name_z);

    const fd: i32 = fd: {
        const rc = linux.memfd_create(name_z.ptr, 0);
        try checkSyscall(rc);
        break :fd @intCast(rc);
    };
    errdefer closeFd(fd);

    try checkSyscall(linux.fchmod(fd, 0o700));
    try writeAll(fd, content);
    return fd;
}

fn writeAll(fd: i32, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const rc = linux.write(fd, bytes[offset..].ptr, bytes.len - offset);
        const err = std.posix.errno(rc);
        switch (err) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) return error.WriteFailed;
                offset += n;
            },
            .INTR, .AGAIN => continue,
            else => return errnoToError(err),
        }
    }
}

fn closeFd(fd: i32) void {
    _ = linux.close(fd);
}

fn dupFd(fd: i32) !i32 {
    const rc = linux.dup(fd);
    try checkSyscall(rc);
    return @intCast(rc);
}

fn checkSyscall(rc: usize) !void {
    const err = std.posix.errno(rc);
    if (err == .SUCCESS) return;
    return errnoToError(err);
}

fn errnoToError(code: std.posix.E) anyerror {
    return switch (code) {
        .PERM => error.PermissionDenied,
        .ACCES => error.AccessDenied,
        .NOENT => error.FileNotFound,
        .INVAL => error.InvalidArgument,
        .EXIST => error.PathAlreadyExists,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .NOSPC => error.NoSpaceLeft,
        .BUSY => error.ResourceBusy,
        .ROFS => error.ReadOnlyFileSystem,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOMEM => error.OutOfMemory,
        .TXTBSY => error.FileBusy,
        .AGAIN => error.ResourceLimitReached,
        .BADF => error.BadFileDescriptor,
        .IO => error.InputOutput,
        else => error.Unexpected,
    };
}
