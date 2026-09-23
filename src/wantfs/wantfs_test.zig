const std = @import("std");
const wantfs = @import("wantfs.zig");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const stores = @import("stores");

test "fs entries roundtrip through wire format" {
    const allocator = std.testing.allocator;

    const entries = [_]wantfs.Entry{
        .{
            .key = .{ .path = "alpha", .end_at = 0 },
            .value = .{ .info = .{ .mode = 0o100644 } },
        },
        .{
            .key = .{ .path = "alpha/child", .end_at = 0 },
            .value = .{ .info = .{ .mode = 0o040755 } },
        },
        .{
            .key = .{ .path = "beta", .end_at = 0 },
            .value = .{ .info = .{ .mode = 0o100755 } },
        },
        .{
            .key = .{ .path = "beta", .end_at = 3 },
            .value = .{ .extent = .{ .ref = .{ .cid = 0x1111 }, .len = 3 } },
        },
        .{
            .key = .{ .path = "beta", .end_at = 8 },
            .value = .{ .extent = .{ .ref = .{ .cid = 0x2222 }, .len = 5 } },
        },
    };

    const fs = wantfs.MemFS{ .entries = entries[0..] };

    const wire_entries = try allocator.alloc(wantfs.WireEntry, fs.entries.len);
    defer allocator.free(wire_entries);

    var prev = wantfs.Key{ .path = "", .end_at = 0 };
    for (fs.entries, 0..) |entry, i| {
        wire_entries[i] = entry.to_wire(prev);
        prev = entry.key;
    }

    const decoded_entries = try allocator.alloc(wantfs.Entry, wire_entries.len);
    defer allocator.free(decoded_entries);
    defer for (decoded_entries) |entry| allocator.free(entry.key.path);

    var decode_prev: ?wantfs.Key = null;
    for (wire_entries, 0..) |went, i| {
        decoded_entries[i] = try wantfs.Entry.from_wire(allocator, decode_prev, went);
        decode_prev = decoded_entries[i].key;
    }

    for (entries, 0..) |entry, i| {
        try std.testing.expectEqualStrings(entry.key.path, decoded_entries[i].key.path);
        try std.testing.expectEqual(entry.key.end_at, decoded_entries[i].key.end_at);
        try std.testing.expectEqualDeep(entry.value, decoded_entries[i].value);

        var decoded_copy = decoded_entries[i];
        try std.testing.expect(decoded_copy.is_valid());
    }
}

fn marshalUnmarshal(comptime T: type, alloc: std.mem.Allocator, value: T) !T {
    var s = stores.Mem.init(alloc);
    defer s.deinit();

    const m = try zigcelium.marshal(T, std.testing.io, s.wo(), value);
    return zigcelium.unmarshal(T, alloc, std.testing.io, s.ro(), m);
}

test "wire types marshal and unmarshal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const key_in = wantfs.WireKey{
        .backup = 4,
        .append = "alpha/beta",
        .end_at_delta = 12,
    };
    const key_out = try marshalUnmarshal(wantfs.WireKey, alloc, key_in);
    try std.testing.expectEqual(key_in.backup, key_out.backup);
    try std.testing.expectEqualStrings(key_in.append, key_out.append);
    try std.testing.expectEqual(key_in.end_at_delta, key_out.end_at_delta);

    const entry_in = wantfs.WireEntry{
        .key = .{
            .backup = 1,
            .append = "gamma",
            .end_at_delta = 7,
        },
        .value = .{ .extent = .{ .ref = .{ .cid = 0x1234 }, .len = 7 } },
    };
    const entry_out = try marshalUnmarshal(wantfs.WireEntry, alloc, entry_in);
    try std.testing.expectEqual(entry_in.key.backup, entry_out.key.backup);
    try std.testing.expectEqualStrings(entry_in.key.append, entry_out.key.append);
    try std.testing.expectEqual(entry_in.key.end_at_delta, entry_out.key.end_at_delta);
    try std.testing.expectEqualDeep(entry_in.value, entry_out.value);

    const index_in = wantfs.WireIndex{
        .entries = &.{
            .{
                .key = .{ .backup = 0, .append = "root/path", .end_at_delta = 99 },
                .value = .{ .info = .{ .mode = 0o100644 } },
            },
            .{
                .key = .{ .backup = 4, .append = "child", .end_at_delta = 0 },
                .value = .{ .info = .{ .mode = 0o040755 } },
            },
        },
        .first = .{
            .backup = 0,
            .append = "root/path",
            .end_at_delta = 99,
        },
        .last = .{
            .backup = 4,
            .append = "child",
            .end_at_delta = 0,
        },
        .item_count = 16,
        .byte_count = 512,
    };
    const index_out = try marshalUnmarshal(wantfs.WireIndex, alloc, index_in);
    try std.testing.expectEqualDeep(index_in.entries, index_out.entries);
    try std.testing.expectEqual(index_in.first.backup, index_out.first.backup);
    try std.testing.expectEqualStrings(index_in.first.append, index_out.first.append);
    try std.testing.expectEqual(index_in.first.end_at_delta, index_out.first.end_at_delta);
    try std.testing.expectEqual(index_in.last.backup, index_out.last.backup);
    try std.testing.expectEqualStrings(index_in.last.append, index_out.last.append);
    try std.testing.expectEqual(index_in.last.end_at_delta, index_out.last.end_at_delta);
    try std.testing.expectEqual(index_in.item_count, index_out.item_count);
    try std.testing.expectEqual(index_in.byte_count, index_out.byte_count);
}

test "symlinks roundtrip through importPath and materialize" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var src = std.testing.tmpDir(.{ .iterate = true });
    defer src.cleanup();
    try src.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello\n" });
    try src.dir.symLink(io, "a.txt", "link-to-a", .{});
    try src.dir.symLink(io, "/etc/hostname", "abs-link", .{});
    try src.dir.createDirPath(io, "sub");
    try src.dir.symLink(io, "../a.txt", "sub/rel-link", .{});

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    // importPath needs an absolute host path.
    var src_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src_path_len = try src.dir.realPath(io, &src_path_buf);
    const seg = try wantfs.importPath(io, alloc, mem.wo(), src_path_buf[0..src_path_len]);

    var dst = std.testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    try wantfs.materialize(io, alloc, mem.ro(), seg, dst.dir);

    // materialize creates real symlinks on the host with the right targets.
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const t1 = try dst.dir.readLink(io, "link-to-a", &buf);
    try std.testing.expectEqualStrings("a.txt", buf[0..t1]);
    const t2 = try dst.dir.readLink(io, "abs-link", &buf);
    try std.testing.expectEqualStrings("/etc/hostname", buf[0..t2]);
    const t3 = try dst.dir.readLink(io, "sub/rel-link", &buf);
    try std.testing.expectEqualStrings("../a.txt", buf[0..t3]);

    // Re-import the materialized tree and confirm the symlink path, target,
    // and mode (0o120000) survive the round-trip.
    var dst_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dst_path_len = try dst.dir.realPath(io, &dst_path_buf);
    const seg2 = try wantfs.importPath(io, alloc, mem.wo(), dst_path_buf[0..dst_path_len]);

    var it = try wantfs.Iter.init(io, alloc, mem.ro(), seg2, .{});
    defer it.deinit();
    var info_seen = false;
    var extent_seen = false;
    while (try it.next(io)) |entry| {
        if (!std.mem.eql(u8, entry.key.path, "link-to-a")) continue;
        switch (entry.value) {
            .info => |info| {
                try std.testing.expectEqual(@as(u32, 0o120000), info.mode & 0o170000);
                info_seen = true;
            },
            .extent => |ext| {
                var ebuf: [64]u8 = undefined;
                const n = try mem.ro().get(io, ext.ref.cid, ebuf[0..ext.len]);
                try std.testing.expectEqualStrings("a.txt", ebuf[0..n]);
                extent_seen = true;
            },
        }
    }
    try std.testing.expect(info_seen);
    try std.testing.expect(extent_seen);
}

fn skipPrefixFilter(_: ?*anyopaque, path: []const u8, is_dir: bool) bool {
    _ = is_dir;
    return std.mem.startsWith(u8, path, "skip");
}

test "importer applies a filter during importEntries" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "keep" });
    try tmp.dir.writeFile(io, .{ .sub_path = "skip.tmp", .data = "skip" });
    try tmp.dir.createDirPath(io, "skip-dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "skip-dir/big.bin", .data = "big" });

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var cache = wantfs.Importer.Cache.init(alloc);
    defer wantfs.Importer.clearCache(&cache);
    var imp = wantfs.Importer.init(&cache, mem.wo(), tmp.dir, .{ .func = skipPrefixFilter });

    const entries = try imp.importEntries(io, alloc, "");
    defer wantfs.freeEntries(alloc, entries);

    var saw_keep = false;
    for (entries) |e| {
        try std.testing.expect(!std.mem.startsWith(u8, e.key.path, "skip"));
        if (std.mem.eql(u8, e.key.path, "keep.txt")) saw_keep = true;
    }
    try std.testing.expect(saw_keep);
}
