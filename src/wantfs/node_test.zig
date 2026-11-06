const std = @import("std");
const node = @import("node.zig");
const wantfs = @import("wantfs.zig");

const DeltaKey = wantfs.DeltaKey;
const Value = wantfs.Value;
const END_AT_RESET = wantfs.END_AT_RESET;

/// serialize flattens a builder's vec slices into the exact byte layout the
/// matching init expects (the slices concatenated in order).
fn serialize(a: std.mem.Allocator, parts: anytype) ![]u8 {
    var total: usize = 0;
    for (parts) |p| total += p.len;
    const out = try a.alloc(u8, total);
    errdefer a.free(out);
    var off: usize = 0;
    for (parts) |p| {
        @memcpy(out[off..][0..p.len], p);
        off += p.len;
    }
    return out;
}

// ---------------------------------------------------------------------------
// Node0
// ---------------------------------------------------------------------------

/// The entries every Node0 test builds. The appends are chosen to exercise a
/// multi-byte heap entry, a zero-length append (an extent repeating its file's
/// path), a backspace, and an END_AT_RESET. The value types alternate
/// info/extent/extent/info so the split sections and their accumulators are
/// both exercised.
const Ent = struct {
    key: DeltaKey,
    val: Value,
};

const ents = [_]Ent{
    .{ .key = .{ .append = "a/", .backup = 0, .end_at_delta = 0 }, .val = .{ .info = .{ .mode = 0o755 } } },
    .{ .key = .{ .append = "f", .backup = 0, .end_at_delta = 3 }, .val = .{ .extent = .{ .ref = @as(u256, 0x1234), .len = 3 } } },
    .{ .key = .{ .append = "", .backup = 0, .end_at_delta = 5 }, .val = .{ .extent = .{ .ref = @as(u256, 0x5678), .len = 5 } } },
    .{ .key = .{ .append = "b", .backup = 3, .end_at_delta = END_AT_RESET }, .val = .{ .info = .{ .mode = 0o644 } } },
};

fn build(a: std.mem.Allocator) !node.Node0Builder {
    var b = try node.Node0Builder.init(a, ents.len);
    errdefer b.deinit(a);
    for (ents) |e| try b.add(a, e.key, e.val);
    return b;
}

/// expectEntry checks node entry `i` against `ents[i]`; `acc` carries the
/// running heap offset and the info/extent slot counts between calls, exactly
/// as Node0.get requires.
fn expectEntry(n: node.Node0, i: u32, acc: *node.Node0.OffsetAcc) !void {
    // The accumulator before entry i must have counted exactly the value
    // types of the earlier entries.
    var want_infos: u32 = 0;
    var want_exts: u32 = 0;
    for (ents[0..@as(usize, i)]) |e| {
        switch (e.val) {
            .info => want_infos += 1,
            .extent => want_exts += 1,
        }
    }
    try std.testing.expectEqual(want_infos, acc.infos_seen);
    try std.testing.expectEqual(want_exts, acc.exts_seen);

    const got = try n.get(i, if (i == 0) null else acc.*);
    const dk = got[0];
    const e = ents[i];
    try std.testing.expectEqualStrings(e.key.append, dk.append);
    try std.testing.expectEqual(e.key.backup, dk.backup);
    try std.testing.expectEqual(e.key.end_at_delta, dk.end_at_delta);
    try std.testing.expect(std.meta.eql(e.val, got[1]));
    acc.* = got[2];
}

test "Node0Builder: vec/init round-trips every entry" {
    const a = std.testing.allocator;
    var b = try build(a);
    defer b.deinit(a);

    try std.testing.expectEqual(@as(u32, ents.len), b.len());

    const buf = try serialize(a, b.vec());
    defer a.free(buf);
    // size() is the total serialized size, including the 4-byte pointer and
    // the 8-byte root.
    try std.testing.expectEqual(b.size(), @as(u32, @intCast(buf.len)));

    const n = try node.Node0.init(buf);
    try std.testing.expectEqual(@as(u32, ents.len), n.len());
    // The two value types land in separate sections.
    try std.testing.expectEqual(@as(usize, 2), n.infos.len);
    try std.testing.expectEqual(@as(usize, 2), n.extents.len);

    var acc: node.Node0.OffsetAcc = .{ .infos_seen = 0, .exts_seen = 0 };
    var i: u32 = 0;
    while (i < n.len()) : (i += 1) {
        try expectEntry(n, i, &acc);
    }
}

test "Node0Builder stores extents without alignment padding" {
    const a = std.testing.allocator;
    var b = try build(a);
    defer b.deinit(a);
    try std.testing.expect(b.exts.items.len > 0);
    const T = @TypeOf(b.exts.items[0]);
    try std.testing.expectEqual(@sizeOf(u256) + @sizeOf(u32), @sizeOf(T));
}

test "Node0Builder.node() exposes the same entries without serializing" {
    const a = std.testing.allocator;
    var b = try build(a);
    defer b.deinit(a);

    const n = b.node();
    try std.testing.expectEqual(@as(u32, ents.len), n.len());

    var acc: node.Node0.OffsetAcc = .{ .infos_seen = 0, .exts_seen = 0 };
    var i: u32 = 0;
    while (i < n.len()) : (i += 1) {
        try expectEntry(n, i, &acc);
    }
}

test "Node0.acc_keybytes accumulates each entry's path_len" {
    const a = std.testing.allocator;
    var b = try build(a);
    defer b.deinit(a);
    const buf = try serialize(a, b.vec());
    defer a.free(buf);
    const n = try node.Node0.init(buf);

    // appends are "a/"(2), "f"(1), ""(0), "b"(1).
    try std.testing.expectEqual(@as(u32, 0), try n.acc_keybytes(0));
    try std.testing.expectEqual(@as(u32, 2), try n.acc_keybytes(1));
    try std.testing.expectEqual(@as(u32, 3), try n.acc_keybytes(2));
    try std.testing.expectEqual(@as(u32, 3), try n.acc_keybytes(3));
    try std.testing.expectEqual(@as(u32, 4), try n.acc_keybytes(4));
}

test "Node0: root pointer and root block line up with the layout" {
    const a = std.testing.allocator;
    var b = try build(a);
    defer b.deinit(a);
    const buf = try serialize(a, b.vec());
    defer a.free(buf);

    const root_ptr: usize = std.mem.readInt(u32, buf[0..4], .little);
    try std.testing.expectEqual(buf.len - @sizeOf(u64), root_ptr);

    // heap_end is absolute: 4 bytes of prefix + the 4 heap bytes ("a/" + "f"
    // + "" + "b").
    const heap_end = std.mem.readInt(u32, buf[root_ptr..][0..4], .little);
    try std.testing.expectEqual(@as(u32, @sizeOf(u32) + 4), heap_end);
    const l = std.mem.readInt(u32, buf[root_ptr + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, ents.len), l);
}

test "empty Node0" {
    const a = std.testing.allocator;
    var b = try node.Node0Builder.init(a, 0);
    defer b.deinit(a);

    try std.testing.expectEqual(@as(u32, 0), b.len());
    try std.testing.expectEqual(@as(u32, 4 + @sizeOf(u64)), b.size());

    const buf = try serialize(a, b.vec());
    defer a.free(buf);
    try std.testing.expectEqual(b.size(), @as(u32, @intCast(buf.len)));

    const n = try node.Node0.init(buf);
    try std.testing.expectEqual(@as(u32, 0), n.len());
    try std.testing.expectEqual(@as(usize, 0), n.infos.len);
    try std.testing.expectEqual(@as(usize, 0), n.extents.len);
    try std.testing.expectError(error.OutOfBounds, n.get(0, null));
}

test "Node0.get argument and bounds errors" {
    const a = std.testing.allocator;
    var b = try build(a);
    defer b.deinit(a);
    const buf = try serialize(a, b.vec());
    defer a.free(buf);
    const n = try node.Node0.init(buf);

    // The accumulator is required past the first entry.
    try std.testing.expectError(error.MustProvideAccKeyBytes, n.get(1, null));
    try std.testing.expectError(error.OutOfBounds, n.get(ents.len, null));
    try std.testing.expectError(error.OutOfBounds, n.get(99, null));
}

test "Node0.get rejects overflowing and out-of-range accumulators" {
    const a = std.testing.allocator;
    var b = try build(a);
    defer b.deinit(a);
    const buf = try serialize(a, b.vec());
    defer a.free(buf);
    const n = try node.Node0.init(buf);

    // key_bytes + path_len wrapping u32 must be an error, not an integer
    // overflow panic.
    try std.testing.expectError(error.OutOfBounds, n.get(1, .{
        .key_bytes = std.math.maxInt(u32),
        .infos_seen = 0,
        .exts_seen = 0,
    }));
    // Entry 0 is an info entry; a bogus infos_seen must not index past the
    // packed infos section.
    try std.testing.expectError(error.OutOfBounds, n.get(0, .{
        .key_bytes = 0,
        .infos_seen = std.math.maxInt(u32),
        .exts_seen = 0,
    }));

    try std.testing.expectError(error.OutOfBounds, n.acc_keybytes(n.len() + 1));
}

test "Node0.init rejects short and out-of-range buffers" {
    const short = std.mem.zeroes([8]u8);
    try std.testing.expectError(error.ShortBuffer, node.Node0.init(&short));

    var bad = std.mem.zeroes([@sizeOf(u32) + @sizeOf(u64)]u8);
    std.mem.writeInt(u32, bad[0..4], 0xFFFF, .little);
    try std.testing.expectError(error.OutOfBounds, node.Node0.init(&bad));

    // A huge entry count must fail the range check, not overflow the u32
    // offset arithmetic (`len * @sizeOf(WireKey)`).
    var huge = std.mem.zeroes([@sizeOf(u32) + @sizeOf(u64)]u8);
    std.mem.writeInt(u32, huge[0..4], @sizeOf(u32), .little);
    std.mem.writeInt(u32, huge[4..8], 0, .little);
    std.mem.writeInt(u32, huge[8..12], std.math.maxInt(u32), .little);
    try std.testing.expectError(error.OutOfBounds, node.Node0.init(&huge));
    try std.testing.expectError(error.InvalidRange, node.IndexNode.init(&huge));
}

// ---------------------------------------------------------------------------
// IndexNode
// ---------------------------------------------------------------------------

/// Each index entry has a span (first + last key) and an index value. The spans
/// exercise a zero-length first append and a backspace, and vary both counts.
const IndexEnt = struct {
    first: DeltaKey,
    last: DeltaKey,
    index: node.WireIndex,
};

const index_ents = [_]IndexEnt{
    .{
        .first = .{ .append = "a", .backup = 0, .end_at_delta = 0 },
        .last = .{ .append = "c", .backup = 0, .end_at_delta = 7 },
        .index = .{ .ref = @bitCast(@as(u256, 0xAA)), .imm_count = 2, .cumm_count = 2 },
    },
    .{
        .first = .{ .append = "d", .backup = 0, .end_at_delta = 0 },
        .last = .{ .append = "f", .backup = 0, .end_at_delta = 9 },
        .index = .{ .ref = @bitCast(@as(u256, 0xBB)), .imm_count = 3, .cumm_count = 5 },
    },
    .{
        .first = .{ .append = "", .backup = 0, .end_at_delta = END_AT_RESET },
        .last = .{ .append = "z", .backup = 1, .end_at_delta = 4 },
        .index = .{ .ref = @bitCast(@as(u256, 0xCC)), .imm_count = 1, .cumm_count = 6 },
    },
};

fn buildIndex(a: std.mem.Allocator) !node.IndexNodeBuilder {
    var b = node.IndexNodeBuilder.init(a, index_ents.len);
    errdefer b.deinit(a);
    for (index_ents) |e| try b.add(a, e.first, e.last, e.index);
    return b;
}

/// expectIndexEntry checks index entry `i` against `index_ents[i]`. `acc` is
/// the running heap offset, as IndexNode.get requires.
fn expectIndexEntry(n: node.IndexNode, i: u32, acc: *u32) !void {
    const got = try n.get(i, if (i == 0) null else acc.*);
    const first = got[0];
    const last = got[1];
    const e = index_ents[i];
    try std.testing.expectEqualStrings(e.first.append, first.append);
    try std.testing.expectEqual(e.first.backup, first.backup);
    try std.testing.expectEqual(e.first.end_at_delta, first.end_at_delta);
    try std.testing.expectEqualStrings(e.last.append, last.append);
    try std.testing.expectEqual(e.last.backup, last.backup);
    try std.testing.expectEqual(e.last.end_at_delta, last.end_at_delta);
    try std.testing.expect(std.meta.eql(e.index, got[2]));
    acc.* = got[3];
}

test "IndexNodeBuilder: vec/init round-trips every span" {
    const a = std.testing.allocator;
    var b = try buildIndex(a);
    defer b.deinit(a);

    try std.testing.expectEqual(@as(u32, index_ents.len), b.len());

    const buf = try serialize(a, b.vec());
    defer a.free(buf);
    try std.testing.expectEqual(b.size(), @as(u32, @intCast(buf.len)));

    const n = try node.IndexNode.init(buf);
    try std.testing.expectEqual(@as(u32, index_ents.len), n.len());

    var acc: u32 = 0;
    var i: u32 = 0;
    while (i < n.len()) : (i += 1) {
        try expectIndexEntry(n, i, &acc);
    }
}

test "IndexNodeBuilder stores indexes without alignment padding" {
    const a = std.testing.allocator;
    var b = try buildIndex(a);
    defer b.deinit(a);
    try std.testing.expect(b.indexes.items.len > 0);
    const T = @TypeOf(b.indexes.items[0]);
    try std.testing.expectEqual(@sizeOf(u256) + @sizeOf(u32) + @sizeOf(u64), @sizeOf(T));
}

test "IndexNodeBuilder.node() exposes the same spans without serializing" {
    const a = std.testing.allocator;
    var b = try buildIndex(a);
    defer b.deinit(a);

    const n = b.node();
    try std.testing.expectEqual(@as(u32, index_ents.len), n.len());

    var acc: u32 = 0;
    var i: u32 = 0;
    while (i < n.len()) : (i += 1) {
        try expectIndexEntry(n, i, &acc);
    }
}

test "IndexNode.acc_keybytes sums both strings of every span" {
    const a = std.testing.allocator;
    var b = try buildIndex(a);
    defer b.deinit(a);
    const buf = try serialize(a, b.vec());
    defer a.free(buf);
    const n = try node.IndexNode.init(buf);

    // spans: ("a","c")=2, ("d","f")=2, ("","z")=1.
    try std.testing.expectEqual(@as(u32, 0), try n.acc_keybytes(0));
    try std.testing.expectEqual(@as(u32, 2), try n.acc_keybytes(1));
    try std.testing.expectEqual(@as(u32, 4), try n.acc_keybytes(2));
    try std.testing.expectEqual(@as(u32, 5), try n.acc_keybytes(3));
}

test "IndexNode: root pointer and root block line up with the layout" {
    const a = std.testing.allocator;
    var b = try buildIndex(a);
    defer b.deinit(a);
    const buf = try serialize(a, b.vec());
    defer a.free(buf);

    const root_ptr: usize = std.mem.readInt(u32, buf[0..4], .little);
    try std.testing.expectEqual(buf.len - @sizeOf(u64), root_ptr);

    // heap_end is absolute: 4 bytes of prefix + the 5 heap bytes
    // ("a"+"c"+"d"+"f"+""+"z").
    const heap_end = std.mem.readInt(u32, buf[root_ptr..][0..4], .little);
    try std.testing.expectEqual(@as(u32, @sizeOf(u32) + 5), heap_end);
    const l = std.mem.readInt(u32, buf[root_ptr + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, index_ents.len), l);
}

test "empty IndexNode" {
    const a = std.testing.allocator;
    var b = node.IndexNodeBuilder.init(a, 0);
    defer b.deinit(a);

    try std.testing.expectEqual(@as(u32, 0), b.len());
    try std.testing.expectEqual(@as(u32, 4 + @sizeOf(u64)), b.size());

    const buf = try serialize(a, b.vec());
    defer a.free(buf);
    try std.testing.expectEqual(b.size(), @as(u32, @intCast(buf.len)));

    const n = try node.IndexNode.init(buf);
    try std.testing.expectEqual(@as(u32, 0), n.len());
    try std.testing.expectError(error.OutOfBounds, n.get(0, null));
}

test "IndexNode.get argument and bounds errors" {
    const a = std.testing.allocator;
    var b = try buildIndex(a);
    defer b.deinit(a);
    const buf = try serialize(a, b.vec());
    defer a.free(buf);
    const n = try node.IndexNode.init(buf);

    try std.testing.expectError(error.MustProvideAccKeyBytes, n.get(1, null));
    try std.testing.expectError(error.OutOfBounds, n.get(index_ents.len, null));
    try std.testing.expectError(error.OutOfBounds, n.get(99, 0));
}

test "IndexNode.get rejects overflowing accumulators" {
    const a = std.testing.allocator;
    var b = try buildIndex(a);
    defer b.deinit(a);
    const buf = try serialize(a, b.vec());
    defer a.free(buf);
    const n = try node.IndexNode.init(buf);

    // acc_key_bytes + first_len wrapping u32 must be an error, not a panic.
    try std.testing.expectError(error.OutOfBounds, n.get(1, std.math.maxInt(u32)));
    try std.testing.expectError(error.OutOfBounds, n.acc_keybytes(n.len() + 1));
}

test "IndexNode.init rejects short and out-of-range buffers" {
    const short = std.mem.zeroes([8]u8);
    try std.testing.expectError(error.ShortBuffer, node.IndexNode.init(&short));

    var bad = std.mem.zeroes([@sizeOf(u32) + @sizeOf(u64)]u8);
    std.mem.writeInt(u32, bad[0..4], 0xFFFF, .little);
    try std.testing.expectError(error.OutOfBounds, node.IndexNode.init(&bad));
}

test "IndexNode round-trips end_at deltas wider than u32" {
    const a = std.testing.allocator;
    var b = node.IndexNodeBuilder.init(a, 2);
    defer b.deinit(a);

    const gib = 1024 * 1024 * 1024;
    const first0 = DeltaKey{ .append = "f", .backup = 0, .end_at_delta = 0 };
    const last0 = DeltaKey{ .append = "", .backup = 0, .end_at_delta = 6 * gib };
    const first1 = DeltaKey{ .append = "g", .backup = 1, .end_at_delta = wantfs.END_AT_RESET };
    const last1 = DeltaKey{ .append = "", .backup = 0, .end_at_delta = 5 * gib };
    const idx = node.WireIndex{ .ref = @bitCast(@as(u256, 0x1234)), .imm_count = 1, .cumm_count = 1 };
    try b.add(a, first0, last0, idx);
    try b.add(a, first1, last1, idx);

    const buf = try serialize(a, b.vec());
    defer a.free(buf);
    const n = try node.IndexNode.init(buf);
    try std.testing.expectEqual(@as(u32, 2), n.len());

    const got0 = try n.get(0, null);
    try std.testing.expectEqual(first0.end_at_delta, got0[0].end_at_delta);
    try std.testing.expectEqual(last0.end_at_delta, got0[1].end_at_delta);

    const got1 = try n.get(1, got0[3]);
    try std.testing.expectEqual(wantfs.END_AT_RESET, got1[0].end_at_delta);
    try std.testing.expectEqual(last1.end_at_delta, got1[1].end_at_delta);
}

test "Node0Builder narrows entry deltas to u32 and rejects larger ones" {
    const a = std.testing.allocator;
    var b = try node.Node0Builder.init(a, 2);
    defer b.deinit(a);

    const gib = 1024 * 1024 * 1024;
    // A reset survives the u32 wire as its sentinel.
    try b.add(a, .{ .append = "f", .backup = 0, .end_at_delta = wantfs.END_AT_RESET }, .{ .info = .{ .mode = 0 } });
    const buf = try serialize(a, b.vec());
    defer a.free(buf);
    const n = try node.Node0.init(buf);
    const got = try n.get(0, null);
    try std.testing.expectEqual(wantfs.END_AT_RESET, got[0].end_at_delta);

    // Entry deltas are between adjacent entries, so anything that does not
    // fit u32 is a caller error, not a wrapped wire value.
    var c = try node.Node0Builder.init(a, 1);
    defer c.deinit(a);
    try std.testing.expectError(error.EndAtDeltaTooLarge, c.add(a, .{
        .append = "f",
        .backup = 0,
        .end_at_delta = 6 * gib,
    }, .{ .info = .{ .mode = 0 } }));
}
