const std = @import("std");
const builtin = @import("builtin");

const linux_cfg = @import("config.zig");
const spawn_mod = @import("spawn.zig");

const payload_binary = @embedFile("../../embedded/want-payload-test");

test "spawn runs payload in shim container" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_abs = try tmpDirAbsolute(alloc, &tmp);
    defer alloc.free(tmp_abs);

    const host_out = try std.mem.concat(alloc, u8, &.{ tmp_abs, "/out" });
    defer alloc.free(host_out);
    try std.Io.Dir.cwd().createDirPath(io, host_out);

    const out_file = try std.mem.concat(alloc, u8, &.{ host_out, "/spawn.txt" });
    defer alloc.free(out_file);

    var argv = [_][]const u8{ "payload", "/rw/spawn.txt" };
    const mounts = [_]linux_cfg.MountConfig{
        .{ .dst = "/rw", .src = .{ .host_rw = host_out } },
    };
    const networks = [_]linux_cfg.NetworkConfig{};
    const cfg = linux_cfg.ContainerConfig{
        .args = argv[0..],
        .env = &.{},
        .mounts = mounts[0..],
        .network = networks[0..],
    };

    var child = spawn_mod.spawn(io, alloc, cfg, payload_binary) catch |err| switch (err) {
        error.PermissionDenied, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    const term = try child.wait(io);
    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.Unexpected,
    }

    var out_buf: [64]u8 = undefined;
    const written = try std.Io.Dir.cwd().readFile(io, out_file, &out_buf);
    try std.testing.expectEqualStrings("spawn-ok\n", written);
}

fn tmpDirAbsolute(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.parent_dir.realPathFile(std.testing.io, tmp.sub_path[0..], &path_buf);
    return try alloc.dupe(u8, path_buf[0..n]);
}
