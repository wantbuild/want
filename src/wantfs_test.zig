const std = @import("std");
const wantfs = @import("wantfs.zig");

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

    const fs = wantfs.FS{
        .first = .{ .path = "", .end_at = 0 },
        .entries = entries[0..],
    };

    const wire_entries = try allocator.alloc(wantfs.WireEntry, fs.entries.len);
    defer allocator.free(wire_entries);

    var prev = fs.first;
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
