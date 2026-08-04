const std = @import("std");
const builtin = @import("builtin");
const os_linux = std.os.linux;

const linux_cfg = @import("config.zig");
const shim = @import("shim.zig");

test "mount host dirs into shim tmpfs root" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try runScenarioInChild();
}

fn runScenarioInChild() !void {
    const pid_raw = os_linux.fork();
    switch (std.posix.errno(pid_raw)) {
        .SUCCESS => {
            const pid: os_linux.pid_t = @intCast(pid_raw);
            if (pid == 0) {
                runScenario() catch os_linux.exit_group(1);
                os_linux.exit_group(0);
            }

            var status: u32 = 0;
            const wait_rc = os_linux.waitpid(pid, &status, 0);
            try checkSyscall(wait_rc);
            try std.testing.expect(std.posix.W.IFEXITED(status));
            try std.testing.expectEqual(@as(u8, 0), std.posix.W.EXITSTATUS(status));
        },
        else => |err| return errnoToError(err),
    }
}

fn runScenario() !void {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src-rw");
    try tmp.dir.createDirPath(io, "src-ro");
    try tmp.dir.writeFile(io, .{ .sub_path = "src-rw/rw.txt", .data = "rw" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src-ro/ro.txt", .data = "ro" });

    const tmp_abs = try tmpDirAbsolute(alloc, &tmp);
    defer alloc.free(tmp_abs);

    const rw_src = try std.mem.concat(alloc, u8, &.{ tmp_abs, "/src-rw" });
    defer alloc.free(rw_src);
    const ro_src = try std.mem.concat(alloc, u8, &.{ tmp_abs, "/src-ro" });
    defer alloc.free(ro_src);
    const rootfs = try std.mem.concat(alloc, u8, &.{ tmp_abs, "/rootfs" });
    defer alloc.free(rootfs);

    shim.setupNamespaces(io) catch |err| switch (err) {
        error.PermissionDenied, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    const mounts = [_]linux_cfg.MountConfig{
        .{ .dst = "/rw", .src = .{ .host_rw = rw_src } },
        .{ .dst = "/ro", .src = .{ .host_ro = ro_src } },
    };
    const networks = [_]linux_cfg.NetworkConfig{};
    const cfg = linux_cfg.ContainerConfig{
        .args = &.{},
        .env = &.{},
        .mounts = mounts[0..],
        .network = networks[0..],
    };

    try shim.mountRootfsForConfig(io, alloc, rootfs, cfg);
    defer umountDetached(rootfs);

    const rw_file = try std.mem.concat(alloc, u8, &.{ rootfs, "/rw/rw.txt" });
    defer alloc.free(rw_file);
    const ro_file = try std.mem.concat(alloc, u8, &.{ rootfs, "/ro/ro.txt" });
    defer alloc.free(ro_file);

    var rw_data: [2]u8 = undefined;
    try readExactFile(rw_file, &rw_data);
    try std.testing.expectEqualStrings("rw", rw_data[0..]);

    var ro_data: [2]u8 = undefined;
    try readExactFile(ro_file, &ro_data);
    try std.testing.expectEqualStrings("ro", ro_data[0..]);

    const ro_new = try std.mem.concat(alloc, u8, &.{ rootfs, "/ro/new.txt" });
    defer alloc.free(ro_new);
    try expectCreateFileDenied(io, ro_new);

    const rw_new = try std.mem.concat(alloc, u8, &.{ rootfs, "/rw/new.txt" });
    defer alloc.free(rw_new);
    try createFileAt(io, rw_new);
}

fn tmpDirAbsolute(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.parent_dir.realPathFile(std.testing.io, tmp.sub_path[0..], &path_buf);
    return try alloc.dupe(u8, path_buf[0..n]);
}

fn readExactFile(path: []const u8, out: []u8) !void {
    const file_data = try std.Io.Dir.cwd().readFile(std.testing.io, path, out);
    if (file_data.len != out.len) return error.Unexpected;
}

fn createFileAt(io: std.Io, path: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io, path, .{ .read = true });
    file.close(io);
}

fn umountDetached(path: []const u8) void {
    const path_z = std.heap.page_allocator.dupeZ(u8, path) catch return;
    defer std.heap.page_allocator.free(path_z);
    _ = os_linux.umount2(path_z.ptr, os_linux.MNT.DETACH);
}

fn expectCreateFileDenied(io: std.Io, path: []const u8) !void {
    createFileAt(io, path) catch |err| switch (err) {
        error.ReadOnlyFileSystem, error.AccessDenied, error.PermissionDenied => return,
        else => return err,
    };
    return error.TestUnexpectedResult;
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
        else => error.Unexpected,
    };
}
