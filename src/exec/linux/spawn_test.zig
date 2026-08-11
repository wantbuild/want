const std = @import("std");
const builtin = @import("builtin");

const linux_cfg = @import("config.zig");
const spawn_mod = @import("spawn.zig");

const payload_binary = @embedFile("../../embedded/want-payload-test");

test "spawn runs payload in shim container" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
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
    var tmpRoot = std.testing.tmpDir(.{ .iterate = true });
    defer tmpRoot.cleanup();

    const cfg = spawn_mod.SpawnConfig{
        .binary = payload_binary,
        .args = argv[0..],
        .env = &.{},
        .root = tmpRoot.dir,
        .mounts = mounts[0..],
        .network = networks[0..],
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    };

    var child = try spawn_mod.spawn(io, alloc, cfg);

    const term = try child.wait(io);
    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.Unexpected,
    }

    var out_buf: [64]u8 = undefined;
    const written = try std.Io.Dir.cwd().readFile(io, out_file, &out_buf);
    try std.testing.expectEqualStrings("spawn-ok\n", written);
}

test "spawn combinations" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const tmp_abs = try tmpDirAbsolute(alloc, &tmp);
    defer alloc.free(tmp_abs);

    const Scenario = struct {
        name: []const u8,
        mounts: []const linux_cfg.MountConfig,
        arg: []const u8,
    };

    const scenarios = [_]Scenario{
        .{
            .name = "tmpfs",
            .mounts = &.{
                .{ .dst = "/my-tmp", .src = .{ .tmpfs = .{ .max_size = 1024 * 1024 } } },
                .{ .dst = "/rw", .src = .{ .host_rw = tmp_abs } },
            },
            .arg = "/my-tmp/spawn.txt",
        },
        .{
            .name = "procfs",
            .mounts = &.{
                .{ .dst = "/proc", .src = .procfs },
                .{ .dst = "/my-tmp", .src = .{ .tmpfs = .{ .max_size = 1024 * 1024 } } },
                .{ .dst = "/rw", .src = .{ .host_rw = tmp_abs } },
            },
            .arg = "/my-tmp/spawn.txt",
        },
        .{
            .name = "dev tmpfs with ro null and zero",
            .mounts = &.{
                .{ .dst = "/dev", .src = .{ .tmpfs = .{ .max_size = 1024 * 1024 } } },
                .{ .dst = "/dev/null", .src = .{ .host_rw = "/dev/null" } },
                .{ .dst = "/dev/zero", .src = .{ .host_rw = "/dev/zero" } },
                .{ .dst = "/my-tmp", .src = .{ .tmpfs = .{ .max_size = 1024 * 1024 } } },
                .{ .dst = "/rw", .src = .{ .host_rw = tmp_abs } },
            },
            .arg = "/my-tmp/spawn.txt",
        },
    };

    for (scenarios) |scenario| {
        var rootfs = std.testing.tmpDir(.{ .iterate = true });
        defer rootfs.cleanup();

        var argv = [_][]const u8{ "payload", scenario.arg };
        const cfg = spawn_mod.SpawnConfig{
            .binary = payload_binary,
            .args = argv[0..],
            .env = &.{},
            .root = rootfs.dir,
            .mounts = scenario.mounts,
            .network = &.{},
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        };

        var child = try spawn_mod.spawn(io, alloc, cfg);

        const term = try child.wait(io);
        switch (term) {
            .exited => |code| {
                try std.testing.expectEqual(@as(u8, 0), code);
            },
            else => return error.Unexpected,
        }
    }
}

test "spawn rejects non-empty working directory" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "nonempty.txt", .data = "nope" });

    const tmp_abs = try tmpDirAbsolute(alloc, &tmp);
    defer alloc.free(tmp_abs);

    var argv = [_][]const u8{ "payload", "/dev/null" };
    const cfg = spawn_mod.SpawnConfig{
        .binary = payload_binary,
        .args = argv[0..],
        .env = &.{},
        .root = tmp.dir,
        .mounts = &.{},
        .network = &.{},
        .stdin = .closed,
        .stdout = .closed,
        .stderr = .closed,
    };

    var child = try spawn_mod.spawn(io, alloc, cfg);
    const term = child.wait(io) catch |err| {
        switch (err) {
            error.Unexpected => return,
            else => return err,
        }
    };
    switch (term) {
        .exited => |code| try std.testing.expect(code != 0),
        .signal => {},
        else => return error.Unexpected,
    }
}

fn createFileAt(io: std.Io, path: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io, path, .{ .read = true });
    file.close(io);
}

fn tmpDirAbsolute(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.parent_dir.realPathFile(std.testing.io, tmp.sub_path[0..], &path_buf);
    return try alloc.dupe(u8, path_buf[0..n]);
}
