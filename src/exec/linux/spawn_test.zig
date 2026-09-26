const std = @import("std");
const builtin = @import("builtin");

const linux_cfg = @import("config.zig");
const spawn_mod = @import("spawn.zig");
const stores = @import("stores");
const wantfs = @import("wantfs");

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
        .main = .{ .memfd = payload_binary },
        .args = argv[0..],
        .env = &.{},
        .root = tmpRoot.dir,
        .mounts = mounts[0..],
        .network = networks[0..],
        .wd = "/",
        .fds = &.{ .closed, .closed, .closed },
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
            .main = .{ .memfd = payload_binary },
            .args = argv[0..],
            .env = &.{},
            .root = rootfs.dir,
            .mounts = scenario.mounts,
            .network = &.{},
            .wd = "/",
            .fds = &.{ .closed, .closed, .closed },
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
        .main = .{ .memfd = payload_binary },
        .args = argv[0..],
        .env = &.{},
        .root = tmp.dir,
        .mounts = &.{},
        .network = &.{},
        .wd = "/",
        .fds = &.{ .closed, .closed, .closed },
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

test "spawn seeded mount copies staging dir into container" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Host staging dir containing a file to be seeded into the container.
    var staging = std.testing.tmpDir(.{ .iterate = true });
    defer staging.cleanup();
    try staging.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "copy-in-ok\n" });

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const tmp_abs = try tmpDirAbsolute(alloc, &tmp);
    defer alloc.free(tmp_abs);

    const host_out = try std.mem.concat(alloc, u8, &.{ tmp_abs, "/out" });
    defer alloc.free(host_out);
    try std.Io.Dir.cwd().createDirPath(io, host_out);

    const out_file = try std.mem.concat(alloc, u8, &.{ host_out, "/cat.txt" });
    defer alloc.free(out_file);

    var argv = [_][]const u8{ "payload", "cat", "/ci/file.txt", "/rw/cat.txt" };
    const mounts = [_]linux_cfg.MountConfig{
        .{ .dst = "/rw", .src = .{ .host_rw = host_out } },
        .{ .dst = "/ci", .src = .{ .seeded = @intCast(staging.dir.handle) } },
    };

    var rootfs = std.testing.tmpDir(.{ .iterate = true });
    defer rootfs.cleanup();

    const cfg = spawn_mod.SpawnConfig{
        .main = .{ .memfd = payload_binary },
        .args = argv[0..],
        .env = &.{},
        .root = rootfs.dir,
        .mounts = mounts[0..],
        .network = &.{},
        .wd = "/",
        .fds = &.{ .closed, .closed, .closed },
    };

    var child = try spawn_mod.spawn(io, alloc, cfg);
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.Unexpected,
    }

    var out_buf: [64]u8 = undefined;
    const written = try std.Io.Dir.cwd().readFile(io, out_file, &out_buf);
    try std.testing.expectEqualStrings("copy-in-ok\n", written);
}

test "spawn overlay mount serves a read-only lower and isolates writes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Read-only lower (base) directory: the container must see its contents and
    // must not be able to modify it.
    var lower = std.testing.tmpDir(.{ .iterate = true });
    defer lower.cleanup();
    try lower.dir.writeFile(io, .{ .sub_path = "src.txt", .data = "overlay-lower\n" });

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const tmp_abs = try tmpDirAbsolute(alloc, &tmp);
    defer alloc.free(tmp_abs);

    const host_out = try std.mem.concat(alloc, u8, &.{ tmp_abs, "/out" });
    defer alloc.free(host_out);
    try std.Io.Dir.cwd().createDirPath(io, host_out);

    var rootfs = std.testing.tmpDir(.{ .iterate = true });
    defer rootfs.cleanup();

    // Read a file through the overlay into a host_rw mount.
    {
        var argv = [_][]const u8{ "payload", "cat", "/ov/src.txt", "/rw/copied.txt" };
        const mounts = [_]linux_cfg.MountConfig{
            .{ .dst = "/rw", .src = .{ .host_rw = host_out } },
            .{ .dst = "/ov", .src = .{ .overlay = .{ .lower = @intCast(lower.dir.handle), .upper = .{ .tmpfs = 10 * 1024 * 1024 } } } },
        };
        const cfg = spawn_mod.SpawnConfig{
            .main = .{ .memfd = payload_binary },
            .args = argv[0..],
            .env = &.{},
            .root = rootfs.dir,
            .mounts = mounts[0..],
            .network = &.{},
            .wd = "/",
            .fds = &.{ .closed, .closed, .closed },
        };
        var child = try spawn_mod.spawn(io, alloc, cfg);
        const term = try child.wait(io);
        switch (term) {
            .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
            else => return error.Unexpected,
        }
        const copied = try std.mem.concat(alloc, u8, &.{ host_out, "/copied.txt" });
        defer alloc.free(copied);
        var out_buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings("overlay-lower\n", try std.Io.Dir.cwd().readFile(io, copied, &out_buf));
    }

    // Write a new file into the overlay: it must land in the ephemeral upper
    // layer (copy-up), not in the read-only lower.
    {
        var argv = [_][]const u8{ "payload", "/ov/new.txt" };
        const mounts = [_]linux_cfg.MountConfig{
            .{ .dst = "/ov", .src = .{ .overlay = .{ .lower = @intCast(lower.dir.handle), .upper = .{ .tmpfs = 10 * 1024 * 1024 } } } },
        };
        const cfg = spawn_mod.SpawnConfig{
            .main = .{ .memfd = payload_binary },
            .args = argv[0..],
            .env = &.{},
            .root = rootfs.dir,
            .mounts = mounts[0..],
            .network = &.{},
            .wd = "/",
            .fds = &.{ .closed, .closed, .closed },
        };
        var child = try spawn_mod.spawn(io, alloc, cfg);
        const term = try child.wait(io);
        switch (term) {
            .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
            else => return error.Unexpected,
        }
    }

    // The lower directory is unchanged: only the original file, same bytes.
    var names = std.ArrayList([]const u8).empty;
    defer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
    }
    var it = lower.dir.iterate();
    while (try it.next(io)) |ent| try names.append(alloc, try alloc.dupe(u8, ent.name));
    try std.testing.expectEqual(@as(usize, 1), names.items.len);
    try std.testing.expectEqualStrings("src.txt", names.items[0]);
    var lower_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("overlay-lower\n", try lower.dir.readFile(io, "src.txt", &lower_buf));
}

test "spawn outputs into host_rw mount" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const tmp_abs = try tmpDirAbsolute(alloc, &tmp);
    defer alloc.free(tmp_abs);

    // Host staging dir the container's writes to /out land in.
    const host_out = try std.mem.concat(alloc, u8, &.{ tmp_abs, "/out" });
    defer alloc.free(host_out);
    try std.Io.Dir.cwd().createDirPath(io, host_out);

    // The payload's default mode writes "spawn-ok\n" to args[1].
    var argv = [_][]const u8{ "payload", "/out/foo.txt" };
    const mounts = [_]linux_cfg.MountConfig{
        .{ .dst = "/out", .src = .{ .host_rw = host_out } },
    };

    var rootfs = std.testing.tmpDir(.{ .iterate = true });
    defer rootfs.cleanup();

    const cfg = spawn_mod.SpawnConfig{
        .main = .{ .memfd = payload_binary },
        .args = argv[0..],
        .env = &.{},
        .root = rootfs.dir,
        .mounts = mounts[0..],
        .network = &.{},
        .wd = "/",
        .fds = &.{ .closed, .closed, .closed },
    };

    var child = try spawn_mod.spawn(io, alloc, cfg);
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.Unexpected,
    }

    var out_buf: [64]u8 = undefined;
    const out_file = try std.mem.concat(alloc, u8, &.{ host_out, "/foo.txt" });
    defer alloc.free(out_file);
    const written = try std.Io.Dir.cwd().readFile(io, out_file, &out_buf);
    try std.testing.expectEqualStrings("spawn-ok\n", written);
}

test "wantfs materialize/importPath roundtrip" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var src = std.testing.tmpDir(.{ .iterate = true });
    defer src.cleanup();
    try src.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello\n" });
    try src.dir.createDirPath(io, "sub");
    try src.dir.writeFile(io, .{ .sub_path = "sub/b.txt", .data = "world\n" });

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    // importPath needs an absolute host path.
    var src_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src_path_len = try src.dir.realPath(io, &src_path_buf);
    const root = try wantfs.importPath(io, alloc, mem.wo(), src_path_buf[0..src_path_len]);

    var dst = std.testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    try wantfs.materialize(io, alloc, mem.ro(), root, dst.dir);

    var buf: [64]u8 = undefined;
    const a = try dst.dir.readFile(io, "a.txt", &buf);
    try std.testing.expectEqualStrings("hello\n", a);
    const b = try dst.dir.readFile(io, "sub/b.txt", &buf);
    try std.testing.expectEqualStrings("world\n", b);
}

test "spawn execs a payload by path within the container root" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Host staging dir containing the payload binary, bound read-only into the
    // container at /bin so the init can be exec'd by path. A bind (not a seeded
    // tmpfs copy) is used because the payload is larger than the small default
    // tmpfs; the container needs no writable /bin.
    var staging = std.testing.tmpDir(.{ .iterate = true });
    defer staging.cleanup();
    try staging.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    try staging.dir.setFilePermissions(io, "payload", .fromMode(0o755), .{});

    const staging_abs = try tmpDirAbsolute(alloc, &staging);
    defer alloc.free(staging_abs);

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const tmp_abs = try tmpDirAbsolute(alloc, &tmp);
    defer alloc.free(tmp_abs);

    const host_out = try std.mem.concat(alloc, u8, &.{ tmp_abs, "/out" });
    defer alloc.free(host_out);
    try std.Io.Dir.cwd().createDirPath(io, host_out);

    const out_file = try std.mem.concat(alloc, u8, &.{ host_out, "/path.txt" });
    defer alloc.free(out_file);

    var argv = [_][]const u8{ "/bin/payload", "/rw/path.txt" };
    const mounts = [_]linux_cfg.MountConfig{
        .{ .dst = "/rw", .src = .{ .host_rw = host_out } },
        .{ .dst = "/bin", .src = .{ .host_ro = staging_abs } },
    };

    var rootfs = std.testing.tmpDir(.{ .iterate = true });
    defer rootfs.cleanup();

    const cfg = spawn_mod.SpawnConfig{
        .main = .{ .path = "/bin/payload" },
        .args = argv[0..],
        .env = &.{},
        .root = rootfs.dir,
        .mounts = mounts[0..],
        .network = &.{},
        .wd = "/",
        .fds = &.{ .closed, .closed, .closed },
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

test "spawn brings up the loopback interface" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rootfs = std.testing.tmpDir(.{ .iterate = true });
    defer rootfs.cleanup();

    var argv = [_][]const u8{ "payload", "iface", "lo" };
    const networks = [_]linux_cfg.NetworkConfig{.loopback};
    const cfg = spawn_mod.SpawnConfig{
        .main = .{ .memfd = payload_binary },
        .args = argv[0..],
        .env = &.{},
        .root = rootfs.dir,
        .mounts = &.{},
        .network = networks[0..],
        .wd = "/",
        .fds = &.{ .closed, .closed, .closed },
    };

    var child = try spawn_mod.spawn(io, alloc, cfg);
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.Unexpected,
    }
}

fn tmpDirAbsolute(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.parent_dir.realPathFile(std.testing.io, tmp.sub_path[0..], &path_buf);
    return try alloc.dupe(u8, path_buf[0..n]);
}
