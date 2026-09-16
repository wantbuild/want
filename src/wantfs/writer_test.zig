const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs.zig");

// tar archives (e.g. the zig nightly distribution) list entries in walk order
// rather than byte order and carry permission-only modes without file-type
// bits, with directories named with a trailing slash. Trees built by the
// download executor's tar extraction arrive in exactly that order, so they go
// through the UnorderedWriter, which buffers entries and flushes them in
// sorted key order; materialize must handle tar-style modes.
test "unordered writer sorts out-of-order paths and materializes tar-style trees" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.UnorderedWriter.init(alloc, store.wo());
    defer w.deinit();

    // Emulate a tar: a directory listed before its children, and entries in
    // walk (non-lexical) order.
    try w.startFile(io, "dist/", 0o040755);
    try w.putFile(io, "dist/lib/c.zig", 0o100644, "const c = 1;\n");
    try w.putFile(io, "dist/zig", 0o100755, "fake-zig-binary");
    try w.putFile(io, "dist/LICENSE", 0o100644, "MIT\n");
    const dist = try w.flush(io);

    // The stored tree iterates in sorted path order regardless of the order
    // paths were added.
    var it = try wantfs.Iter.init(io, alloc, store.ro(), dist, .{});
    defer it.deinit();
    const expect = [_][]const u8{ "dist/", "dist/LICENSE", "dist/lib/c.zig", "dist/zig" };
    var saw: usize = 0;
    while (try it.next(io)) |entry| {
        if (entry.value == .info) {
            try std.testing.expect(saw < expect.len);
            try std.testing.expectEqualStrings(expect[saw], entry.key.path);
            saw += 1;
        }
    }
    try std.testing.expectEqual(expect.len, saw);

    // materialize handles tar-style trees: permission-only modes are regular
    // files, dirs are created on demand, and the flat root file materializes.
    var dst = std.testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    try wantfs.materialize(io, alloc, store.ro(), dist, dst.dir);

    const got = try dst.dir.readFileAlloc(io, "dist/zig", alloc, .unlimited);
    defer alloc.free(got);
    try std.testing.expectEqualStrings("fake-zig-binary", got);

    const lic = try dst.dir.readFileAlloc(io, "dist/LICENSE", alloc, .unlimited);
    defer alloc.free(lic);
    try std.testing.expectEqualStrings("MIT\n", lic);

    // The extents buffered under the nested file carry a correct end_at
    // chain, so readFileAlloc reassembles its content.
    const c = try wantfs.readFileAlloc(io, alloc, store.ro(), dist, "dist/lib/c.zig");
    defer alloc.free(c);
    try std.testing.expectEqualStrings("const c = 1;\n", c);
}

test "unordered writer rejects duplicate keys" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.UnorderedWriter.init(alloc, store.wo());
    defer w.deinit();

    try w.startFile(io, "a", 0o100644);
    try std.testing.expectError(error.DuplicateKey, w.startFile(io, "a", 0o100644));
}

test "writer rejects out-of-order paths" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();

    try w.putFile(io, "b", 0o100644, "bbb");
    try std.testing.expectError(error.OutOfOrderPath, w.startFile(io, "a", 0o100644));
    try std.testing.expectError(error.OutOfOrderPath, w.startFile(io, "b", 0o100644));
}

test "pickRoot shifts a file and a subtree (direct)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "etc/passwd", 0o100644, "root:x:0:0:\n");
    try w.putFile(io, "usr/bin/bash", 0o100755, "bash-content");
    try w.putFile(io, "usr/bin/foo", 0o100644, "foo-content");
    const root = try w.flush(io);

    // File pick.
    const file_root = try root.pick(io, alloc, store.ro(), store.wo(), "usr/bin/bash");
    var it1 = try wantfs.Iter.init(io, alloc, store.ro(), file_root, .{});
    defer it1.deinit();
    var saw_file = false;
    while (try it1.next(io)) |entry| {
        if (entry.value == .info) saw_file = true;
    }
    try std.testing.expect(saw_file);

    // Dir pick.
    const dir_root = try root.pick(io, alloc, store.ro(), store.wo(), "usr/bin");
    var it2 = try wantfs.Iter.init(io, alloc, store.ro(), dir_root, .{});
    defer it2.deinit();
    var names: [4][]const u8 = undefined;
    var names_n: usize = 0;
    defer for (names[0..names_n]) |nm| alloc.free(nm);
    while (try it2.next(io)) |entry| {
        if (entry.value != .info) continue;
        try std.testing.expect(names_n < names.len);
        names[names_n] = try alloc.dupe(u8, entry.key.path);
        names_n += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), names_n);
    try std.testing.expectEqualStrings("bash", names[0]);
    try std.testing.expectEqualStrings("foo", names[1]);
}
