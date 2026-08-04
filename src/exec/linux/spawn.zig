const std = @import("std");
const linux = std.os.linux;

const ContainerConfig = @import("config.zig").ContainerConfig;

const shim_binary = @embedFile("../../embedded/want-shim");
const payload_exec_fd: i32 = 4;

pub fn spawn(io: std.Io, alloc: std.mem.Allocator, cfg: ContainerConfig, binary: []const u8) !std.process.Child {
    const payload_fd = try createExecutableMemfd("want-payload", binary);
    errdefer closeFd(payload_fd);

    const restore_fd4 = try replaceFd4(payload_fd);
    defer restore_fd4.restore();

    const shim_fd = try createExecutableMemfd("want-shim", shim_binary);
    defer closeFd(shim_fd);

    var shim_path_buf: [64]u8 = undefined;
    const shim_path = try std.fmt.bufPrint(&shim_path_buf, "/proc/self/fd/{d}", .{shim_fd});

    var json_buf: std.Io.Writer.Allocating = .init(alloc);
    defer json_buf.deinit();
    try std.json.Stringify.value(cfg, .{}, &json_buf.writer);

    const argv = [_][]const u8{ shim_path, json_buf.written() };
    return std.process.spawn(io, .{
        .argv = argv[0..],
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
}

const FdRestore = struct {
    had_old: bool,
    backup_fd: i32,

    fn restore(self: FdRestore) void {
        if (self.had_old) {
            _ = linux.dup3(self.backup_fd, payload_exec_fd, 0);
            closeFd(self.backup_fd);
            return;
        }
        closeFd(payload_exec_fd);
    }
};

fn replaceFd4(payload_fd: i32) !FdRestore {
    if (payload_fd == payload_exec_fd) {
        return .{ .had_old = false, .backup_fd = -1 };
    }

    const backup_fd: i32 = backup: {
        const rc = linux.dup(payload_exec_fd);
        switch (std.posix.errno(rc)) {
            .SUCCESS => break :backup @intCast(rc),
            .BADF => break :backup -1,
            else => |err| return errnoToError(err),
        }
    };

    try checkSyscall(linux.dup3(payload_fd, payload_exec_fd, 0));
    closeFd(payload_fd);

    return .{
        .had_old = backup_fd != -1,
        .backup_fd = backup_fd,
    };
}

fn createExecutableMemfd(name: []const u8, content: []const u8) !i32 {
    const name_z = try std.heap.page_allocator.dupeZ(u8, name);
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
