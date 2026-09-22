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

test "pickSegment shifts a file and a subtree (direct)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "etc/passwd", 0o100644, "root:x:0:0:\n");
    try w.putFile(io, "usr/bin/bash", 0o100755, "bash-content");
    try w.putFile(io, "usr/bin/foo", 0o100644, "foo-content");
    const seg = try w.flush(io);

    // File pick.
    const file_seg = try seg.pick(io, alloc, store.ro(), store.wo(), "usr/bin/bash");
    var it1 = try wantfs.Iter.init(io, alloc, store.ro(), file_seg, .{});
    defer it1.deinit();
    var saw_file = false;
    while (try it1.next(io)) |entry| {
        if (entry.value == .info) saw_file = true;
    }
    try std.testing.expect(saw_file);

    // Dir pick.
    const dir_seg = try seg.pick(io, alloc, store.ro(), store.wo(), "usr/bin");
    var it2 = try wantfs.Iter.init(io, alloc, store.ro(), dir_seg, .{});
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

    // The picked segment's index covers the re-rooted run: from "bash" to the
    // last entry "foo" (an extent of the 11-byte file).
    var fbuf: wantfs.PathBuf = undefined;
    var lbuf: wantfs.PathBuf = undefined;
    const pick_span = try dir_seg.span(io, store.ro(), &fbuf, &lbuf);
    try std.testing.expectEqualStrings("bash", pick_span.beg.include.path);
    try std.testing.expectEqualStrings("foo", pick_span.end.include.path);
    try std.testing.expectEqual(@as(u64, 11), pick_span.end.include.end_at);
}

test "pick strips a covering prefix in O(1), sharing the entries" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    // The whole tree lives under "top/", the re-root-a-distribution shape.
    try w.putFile(io, "top/a.txt", 0o100644, "aa");
    try w.putFile(io, "top/sub/b.txt", 0o100644, "bbb");
    const seg = try w.flush(io);

    const picked = try seg.pick(io, alloc, store.ro(), store.wo(), "top");

    // A pure prefix removal: the entries and last blobs are shared by
    // reference, not re-encoded.
    try std.testing.expectEqual(seg.idx.entries.ref.cid, picked.idx.entries.ref.cid);
    try std.testing.expectEqual(seg.idx.last.append.ref.cid, picked.idx.last.append.ref.cid);
    try std.testing.expectEqual(seg.idx.item_count, picked.idx.item_count);

    // Paths are the originals with "top/" stripped.
    var it = try wantfs.Iter.init(io, alloc, store.ro(), picked, .{});
    defer it.deinit();
    const want_paths = [_][]const u8{ "a.txt", "a.txt", "sub/b.txt", "sub/b.txt" };
    var seen: usize = 0;
    while (try it.next(io)) |entry| {
        try std.testing.expectEqualStrings(want_paths[seen], entry.key.path);
        seen += 1;
    }
    try std.testing.expectEqual(want_paths.len, seen);
}

test "segment span covers the first through last key" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "a/b.txt", 0o100644, "hello");
    try w.putFile(io, "c", 0o100644, "x");
    const seg = try w.flush(io);

    var first_buf: wantfs.PathBuf = undefined;
    var last_buf: wantfs.PathBuf = undefined;
    const span = try seg.span(io, store.ro(), &first_buf, &last_buf);

    // The first key is the first entry ("a/b.txt" info, end_at 0); the last
    // key is the last entry ("c" extent, end_at 1).
    try std.testing.expectEqualStrings("a/b.txt", span.beg.include.path);
    try std.testing.expectEqual(@as(u64, 0), span.beg.include.end_at);
    try std.testing.expectEqualStrings("c", span.end.include.path);
    try std.testing.expectEqual(@as(u64, 1), span.end.include.end_at);
    try std.testing.expect(span.contains(.{ .path = "a/b.txt", .end_at = 0 }));
    try std.testing.expect(span.contains(.{ .path = "c", .end_at = 1 }));
    try std.testing.expect(!span.contains(.{ .path = "d", .end_at = 0 }));
}

test "segment addPrefix and removePrefix only touch the first key" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "a/b.txt", 0o100644, "hello");
    try w.putFile(io, "a/c", 0o100644, "x");
    const seg = try w.flush(io);

    const added = try seg.addPrefix(io, store.ro(), store.wo(), "pre/");

    // Only first changed; last and the counts are carried over.
    try std.testing.expectEqual(seg.idx.last.append.ref.cid, added.idx.last.append.ref.cid);
    try std.testing.expectEqual(seg.idx.item_count, added.idx.item_count);
    try std.testing.expectEqual(seg.idx.byte_count, added.idx.byte_count);

    var it = try wantfs.Iter.init(io, alloc, store.ro(), added, .{});
    defer it.deinit();
    const expect_paths = [_][]const u8{ "pre/a/b.txt", "pre/a/c" };
    var seen: usize = 0;
    while (try it.next(io)) |entry| {
        if (entry.value != .info) continue;
        try std.testing.expectEqualStrings(expect_paths[seen], entry.key.path);
        seen += 1;
    }
    try std.testing.expectEqual(expect_paths.len, seen);

    const removed = try added.removePrefix(io, store.ro(), store.wo(), "pre/");
    try std.testing.expectEqual(seg.idx.first.append.ref.cid, removed.idx.first.append.ref.cid);
    try std.testing.expectEqual(seg.idx.last.append.ref.cid, removed.idx.last.append.ref.cid);

    try std.testing.expectError(error.PrefixNotFound, added.removePrefix(io, store.ro(), store.wo(), "nope/"));
}
