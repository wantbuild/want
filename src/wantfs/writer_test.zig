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

test "unordered writer put replaces duplicate keys" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.UnorderedWriter.init(alloc, store.wo());
    defer w.deinit();

    const first = try wantfs.postBytes(io, store.wo(), "first");
    const second = try wantfs.postBytes(io, store.wo(), "second");

    // The same keys are put twice: the later value replaces the earlier, for
    // both an info entry and an extent.
    try w.put(io, .{ .key = .{ .path = "file.txt", .end_at = 0 }, .value = .{ .info = .{ .mode = 0o100644 } } });
    try w.put(io, .{ .key = .{ .path = "file.txt", .end_at = 0 }, .value = .{ .info = .{ .mode = 0o100755 } } });
    try w.put(io, .{ .key = .{ .path = "file.txt", .end_at = 5 }, .value = .{ .extent = .{ .ref = .{ .cid = first }, .len = 5 } } });
    try w.put(io, .{ .key = .{ .path = "file.txt", .end_at = 5 }, .value = .{ .extent = .{ .ref = .{ .cid = second }, .len = 6 } } });
    const seg = try w.flush(io);

    var it = try wantfs.Iter.init(io, alloc, store.ro(), seg, .{});
    defer it.deinit();
    const info = (try it.next(io)).?;
    try std.testing.expectEqual(@as(u32, 0o100755), info.value.info.mode);
    const data = try wantfs.readFileAlloc(io, alloc, store.ro(), seg, "file.txt");
    defer alloc.free(data);
    try std.testing.expectEqualStrings("second", data);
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
    const pick_span = try dir_seg.spanAlloc(io, alloc, store.ro());
    defer wantfs.freeSpan(alloc, pick_span);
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

    const span = try seg.spanAlloc(io, alloc, store.ro());
    defer wantfs.freeSpan(alloc, span);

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

test "skipPrefix skips the entries under a prefix" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "a.txt", 0o100644, "a");
    try w.putFile(io, "sub/b.txt", 0o100644, "b");
    try w.putFile(io, "sub/deep/c.txt", 0o100644, "c");
    try w.putFile(io, "submarine.txt", 0o100755, "s");
    try w.putFile(io, "zz.txt", 0o100644, "z");
    const seg = try w.flush(io);

    // Skipping while the iterator is before the prefix consumes nothing: the
    // first entry comes back out of next untouched.
    var it = try wantfs.Iter.init(io, alloc, store.ro(), seg, .{});
    defer it.deinit();
    try it.skipPrefix(io, "sub/");
    const a = (try it.next(io)).?;
    try std.testing.expectEqualStrings("a.txt", a.key.path);
    try std.testing.expect(a.value == .info);
    try std.testing.expectEqual(@as(u32, 0o100644), a.value.info.mode);
    const a_ext = (try it.next(io)).?;
    try std.testing.expectEqualStrings("a.txt", a_ext.key.path);

    // At the start of the subtree, skipPrefix walks past every entry under
    // "sub/"; the first entry without the prefix is kept for next.
    try it.skipPrefix(io, "sub/");
    const sub = (try it.next(io)).?;
    try std.testing.expectEqualStrings("submarine.txt", sub.key.path);
    try std.testing.expect(sub.value == .info);
    try std.testing.expectEqual(@as(u32, 0o100755), sub.value.info.mode);
    // The end_at chain continues unbroken: submarine.txt's extent follows.
    const sub_ext = (try it.next(io)).?;
    try std.testing.expectEqualStrings("submarine.txt", sub_ext.key.path);
    try std.testing.expectEqual(@as(u64, 1), sub_ext.key.end_at);
    const z = (try it.next(io)).?;
    try std.testing.expectEqualStrings("zz.txt", z.key.path);
    _ = (try it.next(io)).?; // zz.txt extent
    try std.testing.expect((try it.next(io)) == null);

    // A byte prefix without a separator also covers "submarine.txt".
    var it2 = try wantfs.Iter.init(io, alloc, store.ro(), seg, .{});
    defer it2.deinit();
    _ = (try it2.next(io)).?; // a.txt info
    _ = (try it2.next(io)).?; // a.txt extent
    try it2.skipPrefix(io, "sub");
    try std.testing.expectEqualStrings("zz.txt", (try it2.next(io)).?.key.path);
    _ = (try it2.next(io)).?; // zz.txt extent
    try std.testing.expect((try it2.next(io)) == null);
}

test "merge interleaves segments and lets later keys replace earlier ones" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w1 = wantfs.Writer.init(alloc, store.wo());
    defer w1.deinit();
    try w1.putFile(io, "a.txt", 0o100644, "aa");
    try w1.putFile(io, "b.txt", 0o100644, "old");
    try w1.putFile(io, "c.txt", 0o100644, "ccc");
    const seg1 = try w1.flush(io);

    var w2 = wantfs.Writer.init(alloc, store.wo());
    defer w2.deinit();
    try w2.putFile(io, "b.txt", 0o100755, "new");
    const seg2 = try w2.flush(io);

    // The segments interleave by path; merge accepts any order, and the later
    // segment's entry replaces the earlier one under the same key.
    const merged = try wantfs.merge(io, alloc, store.rw(), &.{ seg1, seg2 });
    const a = try wantfs.readFileAlloc(io, alloc, store.ro(), merged, "a.txt");
    defer alloc.free(a);
    try std.testing.expectEqualStrings("aa", a);
    const b = try wantfs.readFileAlloc(io, alloc, store.ro(), merged, "b.txt");
    defer alloc.free(b);
    try std.testing.expectEqualStrings("new", b);
    const c = try wantfs.readFileAlloc(io, alloc, store.ro(), merged, "c.txt");
    defer alloc.free(c);
    try std.testing.expectEqualStrings("ccc", c);

    // The replaced entry's info is the later one's too.
    var it = try wantfs.Iter.init(io, alloc, store.ro(), merged, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        if (entry.value != .info) continue;
        if (!std.mem.eql(u8, entry.key.path, "b.txt")) continue;
        try std.testing.expectEqual(@as(u32, 0o100755), entry.value.info.mode);
        break;
    } else return error.TestExpectedEqual;
}

test "mergeOD merges ordered disjoint segments and rejects overlaps and disorder" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w1 = wantfs.Writer.init(alloc, store.wo());
    defer w1.deinit();
    try w1.putFile(io, "a.txt", 0o100644, "aa");
    const seg1 = try w1.flush(io);

    var w2 = wantfs.Writer.init(alloc, store.wo());
    defer w2.deinit();
    try w2.putFile(io, "b.txt", 0o100644, "bbb");
    const seg2 = try w2.flush(io);

    var w3 = wantfs.Writer.init(alloc, store.wo());
    defer w3.deinit();
    try w3.putFile(io, "c", 0o100644, "x");
    const seg3 = try w3.flush(io);

    const merged = try wantfs.mergeOD(io, alloc, store.rw(), &.{ seg1, seg2, seg3 });

    // Every file survives the merge, readable by path.
    const a = try wantfs.readFileAlloc(io, alloc, store.ro(), merged, "a.txt");
    defer alloc.free(a);
    try std.testing.expectEqualStrings("aa", a);
    const b = try wantfs.readFileAlloc(io, alloc, store.ro(), merged, "b.txt");
    defer alloc.free(b);
    try std.testing.expectEqualStrings("bbb", b);
    const c = try wantfs.readFileAlloc(io, alloc, store.ro(), merged, "c");
    defer alloc.free(c);
    try std.testing.expectEqualStrings("x", c);

    // Overlapping segments are not disjoint; reversed order is not ordered.
    try std.testing.expectError(error.NotDisjoint, wantfs.mergeOD(io, alloc, store.rw(), &.{ seg1, seg1 }));
    try std.testing.expectError(error.NotOrdered, wantfs.mergeOD(io, alloc, store.rw(), &.{ seg3, seg1 }));
}
