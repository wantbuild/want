const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs.zig");

const Entry = wantfs.Entry;
const Root = wantfs.Root;

/// Writer accumulates a filesystem tree as a sequence of entries and produces
/// a Root on flush. Files are added one at a time via `startFile` (which posts
/// the file's info entry) followed by zero or more `appendData` calls (which
/// post extents referencing the file's content). File content is posted to the
/// store as it is appended, so only entry metadata is buffered in memory.
allocator: std.mem.Allocator,
io: std.Io,
dst: stores.WO,
entries: std.ArrayList(Entry) = .empty,
paths: std.ArrayList([]const u8) = .empty,
prev_path: ?[]const u8 = null,
byte_count: u64 = 0,

pub fn init(allocator: std.mem.Allocator, io: std.Io, dst: stores.WO) @This() {
    return .{ .allocator = allocator, .io = io, .dst = dst };
}

pub fn deinit(self: *@This()) void {
    for (self.paths.items) |p| self.allocator.free(p);
    self.paths.deinit(self.allocator);
    self.entries.deinit(self.allocator);
    self.* = undefined;
}

/// putFile appends a regular file at `path`, posting `data` as extents.
pub fn putFile(self: *@This(), path: []const u8, mode: u32, data: []const u8) !void {
    try self.startFile(path, mode);
    try self.appendData(data);
}

/// startFile begins a new file at `path`, posting its info entry. The path
/// is duplicated and owned by the Writer until deinit or flush.
///
/// Paths must be added in strictly increasing byte order: the wire format
/// delta-encodes each path against the previous one, so an out-of-order
/// path would corrupt the resulting Root.
pub fn startFile(self: *@This(), path: []const u8, mode: u32) !void {
    if (self.prev_path) |prev| {
        if (std.mem.order(u8, prev, path) != .lt) return error.OutOfOrderPath;
    }
    const owned = try self.allocator.dupe(u8, path);
    errdefer self.allocator.free(owned);
    self.prev_path = owned;
    try self.paths.append(self.allocator, owned);
    try self.entries.append(self.allocator, .{
        .key = .{ .path = owned, .end_at = 0 },
        .value = .{ .info = .{ .mode = mode } },
    });
}

/// appendData posts `data` as one or more extents of the most recent file.
pub fn appendData(self: *@This(), data: []const u8) !void {
    if (data.len == 0) return;
    if (self.entries.items.len == 0) return error.AppendWithoutFile;
    const idx = self.entries.items.len - 1;
    const path = self.entries.items[idx].key.path;
    var end_at = self.entries.items[idx].key.end_at;
    var offset: usize = 0;
    while (offset < data.len) {
        const n = @min(data.len - offset, stores.MAX_BLOB_SIZE);
        const cid = try self.dst.post(self.io, data[offset .. offset + n]);
        end_at += n;
        self.byte_count += n;
        try self.entries.append(self.allocator, .{
            .key = .{ .path = path, .end_at = end_at },
            .value = .{ .extent = .{ .ref = .{ .cid = cid }, .len = @intCast(n) } },
        });
        offset += n;
    }
}

/// flush produces a Root referencing the buffered entries.
pub fn flush(self: *@This()) !Root {
    return try wantfs.rootFromEntries(self.io, self.dst, &self.entries, self.byte_count);
}