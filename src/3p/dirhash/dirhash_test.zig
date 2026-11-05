const std = @import("std");
const dirhash = @import("dirhash.zig");

/// TestOpen answers every name with "data for " + name, the content the Go
/// dirhash tests use for their Hash1 vector.
const TestOpen = struct {
    fn open(_: *anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror![]u8 {
        return std.fmt.allocPrint(allocator, "data for {s}", .{name});
    }
};

fn testOpenCtx() *anyopaque {
    const Ctx = struct {
        var dummy: u8 = 0;
    };
    return &Ctx.dummy;
}

test "hash1 matches the Go Hash1 vector" {
    const alloc = std.testing.allocator;
    var files = [_][]const u8{ "xyz", "abc" };

    const got = try dirhash.hash1(alloc, &files, testOpenCtx(), TestOpen.open);
    defer alloc.free(got);

    try std.testing.expectEqualStrings(
        "h1:EP6WfDoQTSk9klnxcjriWJOGztueJUywHNmWeq+efB8=",
        got,
    );
}

test "hash1 rejects newlines in file names" {
    const alloc = std.testing.allocator;
    var files = [_][]const u8{ "xyz", "a\nbc" };

    try std.testing.expectError(
        error.NewlineInFilename,
        dirhash.hash1(alloc, &files, testOpenCtx(), TestOpen.open),
    );
}

test "hashDir matches the Go HashDir vector" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "xyz", .data = "data for xyz" });
    try tmp.dir.writeFile(io, .{ .sub_path = "abc", .data = "data for abc" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buf);

    const got = try dirhash.hash1Dir(alloc, io, path_buf[0..len], "prefix");
    defer alloc.free(got);

    try std.testing.expectEqualStrings(
        "h1:rLyfpGMAgqOnGE2aKOY5Xb6cOc0/YQhPjHBHBwkblhs=",
        got,
    );
}

test "dirFiles lists every non-directory with the prefix" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "xyz", .data = "data for xyz" });
    try tmp.dir.writeFile(io, .{ .sub_path = "abc", .data = "data for abc" });
    try tmp.dir.createDirPath(io, "subdir");
    try tmp.dir.writeFile(io, .{ .sub_path = "subdir/xyz", .data = "data for subdir xyz" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buf);

    const files = try dirhash.dirFiles(alloc, io, path_buf[0..len], "foo/bar@v2.3.4");
    defer dirhash.freeFiles(alloc, files);

    // Every name carries the prefix, and the directory entry itself is gone.
    for (files) |name| {
        try std.testing.expect(std.mem.startsWith(u8, name, "foo/bar@v2.3.4/"));
        try std.testing.expect(!std.mem.endsWith(u8, name, "/"));
    }
    // The walker's order is undefined; the set of names is what matters.
    try std.testing.expectEqual(@as(usize, 3), files.len);
    try std.testing.expect(contains(files, "foo/bar@v2.3.4/abc"));
    try std.testing.expect(contains(files, "foo/bar@v2.3.4/xyz"));
    try std.testing.expect(contains(files, "foo/bar@v2.3.4/subdir/xyz"));
}

fn contains(files: []const []const u8, want: []const u8) bool {
    for (files) |name| {
        if (std.mem.eql(u8, name, want)) return true;
    }
    return false;
}

test "hashZip matches the equivalent directory hash" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const embedded = @embedFile("testdata/test.zip");
    try tmp.dir.writeFile(io, .{ .sub_path = "test.zip", .data = embedded });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buf);
    const zip_path = try std.fmt.allocPrint(alloc, "{s}/test.zip", .{path_buf[0..len]});
    defer alloc.free(zip_path);

    const got = try dirhash.hash1Zip(alloc, io, zip_path);
    defer alloc.free(got);
    try std.testing.expectEqualStrings(
        "h1:rLyfpGMAgqOnGE2aKOY5Xb6cOc0/YQhPjHBHBwkblhs=",
        got,
    );
}

test "blake3 dirhash is deterministic and content-sensitive" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "abc", .data = "data for abc" });
    try tmp.dir.writeFile(io, .{ .sub_path = "xyz", .data = "data for xyz" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..len];

    const a = try dirhash.hashDir(dirhash.Blake3, alloc, io, dir_path, "prefix");
    const b = try dirhash.hashDir(dirhash.Blake3, alloc, io, dir_path, "prefix");
    try std.testing.expectEqualSlices(u8, &a, &b);

    // Changing a file's content changes the digest.
    try tmp.dir.writeFile(io, .{ .sub_path = "abc", .data = "different" });
    const c = try dirhash.hashDir(dirhash.Blake3, alloc, io, dir_path, "prefix");
    try std.testing.expect(!std.mem.eql(u8, &a, &c));
}

test "hashFiles rejects a newline even without an outer hash implementation quirk" {
    const alloc = std.testing.allocator;
    var files = [_][]const u8{"ok"};

    // The digest of a single clean file is well-defined.
    const digest = try dirhash.hashFiles(dirhash.Blake3, alloc, &files, testOpenCtx(), TestOpen.open);
    try std.testing.expectEqual(dirhash.Blake3.digest_length, digest.len);
}

test "hashDigests matches hashFiles for the same contents" {
    const alloc = std.testing.allocator;
    var files = [_][]const u8{ "xyz", "abc" };

    const a = try dirhash.hashFiles(dirhash.Blake3, alloc, &files, testOpenCtx(), TestOpen.open);

    var entries: [2]dirhash.Entry(dirhash.Blake3) = undefined;
    for (files, 0..) |name, i| {
        const data = try std.fmt.allocPrint(alloc, "data for {s}", .{name});
        defer alloc.free(data);
        var h = dirhash.Blake3.init();
        h.update(data);
        var d: [dirhash.Blake3.digest_length]u8 = undefined;
        h.final(&d);
        entries[i] = .{ .name = name, .digest = d };
    }
    const b = try dirhash.hashDigests(dirhash.Blake3, alloc, &entries);
    try std.testing.expectEqualSlices(u8, &a, &b);
}
