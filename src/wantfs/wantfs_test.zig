const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs.zig");
const node = @import("node.zig");

fn run(a: std.mem.Allocator, mem: *stores.Mem, seg: wantfs.Segment, out: *std.ArrayList(wantfs.Entry)) !void {
    var it = try wantfs.Iter.init(std.testing.io, a, mem.ro(), seg, .{});
    defer it.deinit();
    while (try it.next(std.testing.io)) |ent| {
        try out.append(a, .{
            .key = .{ .path = try a.dupe(u8, ent.key.path), .end_at = ent.key.end_at },
            .value = ent.value,
        });
    }
}

test "KeyBuf.applyOne reports end_at overflow instead of panicking" {
    var buf: wantfs.KeyBuf = .{};
    buf.end_at = std.math.maxInt(u64);
    // A non-reset delta adds to end_at; wrapping u64 must be an error.
    try std.testing.expectError(error.EndAtOverflow, buf.applyOne(.{
        .backup = 0,
        .append = "",
        .end_at_delta = 1,
    }));
    // END_AT_RESET clears end_at rather than adding to it.
    try buf.applyOne(.{ .backup = 0, .append = "", .end_at_delta = wantfs.END_AT_RESET });
    try std.testing.expectEqual(@as(u64, 0), buf.end_at);
}

test "Key.delta encodes end_at deltas wider than u32" {
    const gib = 1024 * 1024 * 1024;
    const first = wantfs.Key{ .path = "f", .end_at = 0 };
    const last = wantfs.Key{ .path = "f", .end_at = 6 * gib };
    const d = last.delta(first);
    try std.testing.expectEqual(@as(u64, 6 * gib), d.end_at_delta);
    // Applying the delta reproduces the original key.
    var buf: wantfs.KeyBuf = .{};
    buf.set(first);
    try buf.applyOne(d);
    try std.testing.expectEqual(last.end_at, buf.end_at);
}

test "writer -> iterator round-trip" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();

    var w = try wantfs.Writer.init(a, mem.wo());
    defer w.deinit();
    try w.putFile(std.testing.io, "a", 0o644, "hello");
    try w.putFile(std.testing.io, "b", 0o755, "world!!");
    const seg = try (try w.flush(std.testing.io)).clone(std.testing.allocator);
    defer seg.deinit(std.testing.allocator);

    var out: std.ArrayList(wantfs.Entry) = .empty;
    try run(a, &mem, seg, &out);

    // Each file is an info entry plus one extent.
    try std.testing.expectEqual(@as(usize, 4), out.items.len);
    try std.testing.expectEqualStrings("a", out.items[0].key.path);
    try std.testing.expectEqual(@as(u64, 0), out.items[0].key.end_at);
    try std.testing.expect(out.items[0].value == .info);
    try std.testing.expectEqualStrings("a", out.items[1].key.path);
    try std.testing.expectEqual(@as(u64, 5), out.items[1].key.end_at);
    try std.testing.expectEqual(@as(u32, 5), out.items[1].value.extent.len);
    try std.testing.expectEqualStrings("b", out.items[2].key.path);
    try std.testing.expectEqual(@as(u64, 7), out.items[3].key.end_at);
}

test "writer round-trips an end_at span wider than u32" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();

    // One blob, referenced by every extent. The file's end_at advances by
    // MAX_BLOB_SIZE per entry, so enough entries push a single node's span
    // past u32 (and force a second leaf, exercising the IndexNode spans).
    const blob = try a.alloc(u8, stores.MAX_BLOB_SIZE);
    @memset(blob, 0x5a);
    const cid = try mem.wo().post(std.testing.io, 0, blob);

    var w = try wantfs.Writer.init(a, mem.wo());
    defer w.deinit();
    try w.startFile(std.testing.io, "f", 0o644);
    const n: u64 = 6000;
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        try w.push(std.testing.io, .{
            .key = .{ .path = "f", .end_at = (i + 1) * stores.MAX_BLOB_SIZE },
            .value = .{ .extent = .{ .ref = cid, .len = stores.MAX_BLOB_SIZE } },
        });
    }
    const seg = try (try w.flush(std.testing.io)).clone(std.testing.allocator);
    defer seg.deinit(std.testing.allocator);

    // The whole-span delta exceeds u32 and must survive the Segment wire.
    try std.testing.expect(seg.index.last.end_at_delta > std.math.maxInt(u32));

    var it = try wantfs.Iter.init(std.testing.io, std.testing.allocator, mem.ro(), seg, .{});
    defer it.deinit();
    var count: u64 = 0;
    var last_end: u64 = 0;
    while (try it.next(std.testing.io)) |ent| {
        count += 1;
        switch (ent.value) {
            .extent => last_end = ent.key.end_at,
            .info => {},
        }
    }
    try std.testing.expectEqual(n + 1, count); // n extents + the info entry
    try std.testing.expectEqual(n * stores.MAX_BLOB_SIZE, last_end);
}

test "bounded iterators seek across index levels" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();
    const io = std.testing.io;

    var w = try wantfs.Writer.init(a, mem.wo());
    defer w.deinit();
    const count: usize = 20000;
    for (0..count) |i| {
        const path = try std.fmt.allocPrint(a, "dir/f{d:0>5}", .{i});
        try w.putFile(io, path, 0o100644, "x");
    }
    var seg = try (try w.flush(io)).clone(std.testing.allocator);
    defer seg.deinit(std.testing.allocator);
    try std.testing.expect(seg.depth > 0);

    const probes = [_]usize{ 19999, 19998, 15000, 10000, 5000, 1000, 1, 0, 19999, 0 };
    for (probes) |i| {
        const path = try std.fmt.allocPrint(a, "dir/f{d:0>5}", .{i});
        var file = try wantfs.File.open(io, a, mem.ro(), seg, path);
        defer file.close(a);
        try std.testing.expectEqual(@as(u64, 1), file.size());
        var buf: [1]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 1), try file.read(io, a, mem.ro(), 0, &buf));
        try std.testing.expectEqual(@as(u8, 'x'), buf[0]);
    }
}

test "merge keeps later segments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();

    var w1 = try wantfs.Writer.init(a, mem.wo());
    defer w1.deinit();
    try w1.putFile(std.testing.io, "a", 0o644, "one");
    try w1.putFile(std.testing.io, "b", 0o644, "two");
    const seg1 = try (try w1.flush(std.testing.io)).clone(std.testing.allocator);
    defer seg1.deinit(std.testing.allocator);

    var w2 = try wantfs.Writer.init(a, mem.wo());
    defer w2.deinit();
    try w2.putFile(std.testing.io, "b", 0o644, "TWO");
    try w2.putFile(std.testing.io, "c", 0o644, "three");
    const seg2 = try (try w2.flush(std.testing.io)).clone(std.testing.allocator);
    defer seg2.deinit(std.testing.allocator);

    const merged = try wantfs.merge(std.testing.io, a, mem.rw(), &.{ seg1, seg2 });

    var out: std.ArrayList(wantfs.Entry) = .empty;
    try run(a, &mem, merged, &out);

    // b is replaced by the later segment (info + extent), a and c remain.
    try std.testing.expectEqual(@as(usize, 6), out.items.len);
    try std.testing.expectEqualStrings("a", out.items[0].key.path);
    try std.testing.expectEqualStrings("b", out.items[2].key.path);
    try std.testing.expectEqual(@as(u64, 3), out.items[3].key.end_at);
    try std.testing.expectEqualStrings("c", out.items[4].key.path);
}

test "assemble mounts files at names and spanAlloc covers them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();
    const io = std.testing.io;

    var w1 = try wantfs.Writer.init(a, mem.wo());
    defer w1.deinit();
    try w1.putFile(io, "", 0o100644, "alpha");
    const f1 = try (try w1.flush(io)).clone(std.testing.allocator);
    defer f1.deinit(std.testing.allocator);

    var w2 = try wantfs.Writer.init(a, mem.wo());
    defer w2.deinit();
    try w2.putFile(io, "", 0o100755, "beta");
    const f2 = try (try w2.flush(io)).clone(std.testing.allocator);
    defer f2.deinit(std.testing.allocator);

    const ents = [_]wantfs.AssembleEnt{
        .{ .name = "bin/beta", .file = f2 },
        .{ .name = "alpha.txt", .file = f1 },
    };
    const placed = try wantfs.Segment.assemble(io, a, mem.ro(), mem.wo(), &ents);
    const span = try placed.spanAlloc(io, a, mem.ro());
    defer wantfs.freeSpan(a, span);
    try std.testing.expectEqualStrings("alpha.txt", span.beg.include.path);
    try std.testing.expectEqual(@as(u64, 0), span.beg.include.end_at);
    try std.testing.expectEqualStrings("bin/beta", span.end.include.path);
    try std.testing.expectEqual(@as(u64, 4), span.end.include.end_at);
}

test "addPrefix/removePrefix/clone are constant-time and reversible" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();
    const io = std.testing.io;

    var w = try wantfs.Writer.init(a, mem.wo());
    defer w.deinit();
    try w.putFile(io, "a", 0o644, "one");
    try w.putFile(io, "b", 0o644, "two");
    const seg = try (try w.flush(io)).clone(std.testing.allocator);
    defer seg.deinit(std.testing.allocator);

    // clone copies the paths to another allocator; the node ref is shared.
    var other = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer other.deinit();
    const c = try seg.clone(other.allocator());
    try std.testing.expectEqual(seg.index.ref, c.index.ref);
    try std.testing.expectEqualStrings("a", c.first.path);
    try std.testing.expectEqual(seg.index.last.backup, c.index.last.backup);
    try std.testing.expectEqualStrings(seg.index.last.append, c.index.last.append);

    // addPrefix only rewrites first; the index (and its node ref) is carried.
    const placed = try seg.addPrefix(a, "pre/");
    try std.testing.expectEqual(c.index.ref, placed.index.ref);
    try std.testing.expectEqualStrings("pre/a", placed.first.path);

    // removePrefix is its inverse.
    const back = try placed.removePrefix(a, "pre/");
    try std.testing.expectEqual(c.index.ref, back.index.ref);
    try std.testing.expectEqualStrings("a", back.first.path);
    try std.testing.expectError(error.PrefixNotFound, back.removePrefix(a, "nope/"));

    var out: std.ArrayList(wantfs.Entry) = .empty;
    try run(a, &mem, c, &out);
    try std.testing.expectEqual(@as(usize, 4), out.items.len);
    try std.testing.expectEqualStrings("a", out.items[0].key.path);
}

test "IndexReader chains each span's first off the previous span's last" {
    const a = std.testing.allocator;
    var mem = stores.Mem.init(a);
    defer mem.deinit();
    const io = std.testing.io;

    // Two children. The second child's first key has end_at 0 and a path that
    // shares no prefix with the first child's last, so its span is the only
    // way the reader can recover it: it must base the delta on the previous
    // span's last, not on the node's first.
    const c0_first = wantfs.Key{ .path = "a/", .end_at = 0 };
    const c0_last = wantfs.Key{ .path = "a/f", .end_at = 3 };
    const c1_first = wantfs.Key{ .path = "b/", .end_at = 0 };
    const c1_last = wantfs.Key{ .path = "b/g", .end_at = 7 };

    var b = node.IndexNodeBuilder.init(a, 2);
    defer b.deinit(a);
    try b.add(a, c0_first.delta(c0_first), c0_last.delta(c0_first), .{ .ref = @bitCast(@as(u256, 0x10)), .imm_count = 2, .cumm_count = 2 });
    try b.add(a, c1_first.delta(c0_last), c1_last.delta(c1_first), .{ .ref = @bitCast(@as(u256, 0x20)), .imm_count = 2, .cumm_count = 2 });
    const parts = b.vec();
    const cid = try mem.wo().postv(io, 0, &parts);

    var r = try wantfs.Iter.IndexReader.init(io, a, mem.ro(), cid, c0_first);
    defer r.deinit();
    const ch0 = (try r.next()).?;
    try std.testing.expectEqualStrings("a/", ch0.first.path);
    try std.testing.expectEqual(@as(u256, 0x10), ch0.ref);
    const ch1 = (try r.next()).?;
    try std.testing.expectEqualStrings("b/", ch1.first.path);
    try std.testing.expectEqual(@as(u256, 0x20), ch1.ref);
    try std.testing.expect((try r.next()) == null);
}

test "File.read spans extents" {
    const a = std.testing.allocator;
    var mem = stores.Mem.init(a);
    defer mem.deinit();

    var w = try wantfs.Writer.init(a, mem.wo());
    defer w.deinit();
    var data: [300000]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @intCast(i % 251);
    try w.putFile(std.testing.io, "big", 0o644, &data);
    var seg = try (try w.flush(std.testing.io)).clone(a);
    defer seg.deinit(a);

    var f = try wantfs.File.open(std.testing.io, a, mem.ro(), seg, "big");
    defer f.close(a);

    var buf: [300000]u8 = undefined;
    var off: u64 = 0;
    while (off < data.len) {
        const n = try f.read(std.testing.io, a, mem.ro(), off, buf[off..]);
        if (n == 0) break;
        off += n;
    }
    try std.testing.expectEqual(@as(u64, data.len), off);
    try std.testing.expectEqualSlices(u8, &data, buf[0..data.len]);
}

test "materialize rejects paths that escape the target directory" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "dest", .default_dir);
    var dest = try tmp.dir.openDir(io, "dest", .{ .iterate = true });
    defer dest.close(io);

    const Bad = struct { path: []const u8, mode: u32 };
    const cases = [_]Bad{
        .{ .path = "../escape", .mode = 0o100644 },
        .{ .path = "a/../../escape", .mode = 0o100644 },
        .{ .path = "/tmp/absolute-escape", .mode = 0o100644 },
    };
    for (cases) |case| {
        var mem = stores.Mem.init(alloc);
        defer mem.deinit();
        var w = try wantfs.Writer.init(alloc, mem.wo());
        defer w.deinit();
        try w.putFile(io, case.path, case.mode, "escaped");
        const seg = try (try w.flush(io)).clone(alloc);
        defer seg.deinit(alloc);
        try std.testing.expectError(error.InvalidPath, wantfs.materialize(io, alloc, mem.ro(), seg, dest));
    }

    // A symlink entry cannot be used as a parent directory for a later entry.
    {
        var mem = stores.Mem.init(alloc);
        defer mem.deinit();
        var w = try wantfs.Writer.init(alloc, mem.wo());
        defer w.deinit();
        try w.putFile(io, "link", 0o120777, "/tmp");
        try w.putFile(io, "link/escape", 0o100644, "escaped");
        const seg = try (try w.flush(io)).clone(alloc);
        defer seg.deinit(alloc);
        try std.testing.expectError(error.MaterializeThroughSymlink, wantfs.materialize(io, alloc, mem.ro(), seg, dest));
    }

    // Nothing was created in or beside the destination.
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "escape", .{}));
}
