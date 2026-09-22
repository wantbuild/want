//! UnorderedWriter buffers entries in a btree, so they may be added in any
//! order; flush encodes them in strictly increasing key order.

const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs.zig");
const ordered = @import("ordered");

const Entry = wantfs.Entry;
const Segment = wantfs.Segment;

const This = @This();

/// Map orders buffered entries by Key (path bytes, then end_at), which is
/// exactly the key order the wire format requires.
const Map = ordered.BTreeMap(wantfs.Key, wantfs.Value, wantfs.Key.compare, 8);

allocator: std.mem.Allocator,
dst: stores.WO,
map: Map,
// Every buffered key's path, duped into self.allocator. The btree's keys
// point into these allocations; the list is their single owner.
paths: std.ArrayList([]const u8) = .empty,
// The file receiving appendData: the most recently started file's owned path
// (aliases an entry in paths) and its cumulative end_at.
cur_path: ?[]const u8 = null,
cur_end_at: u64 = 0,
byte_count: u64 = 0,

pub fn init(allocator: std.mem.Allocator, dst: stores.WO) This {
    return .{ .allocator = allocator, .dst = dst, .map = Map.init(allocator) };
}

pub fn deinit(self: *This) void {
    self.map.deinit();
    for (self.paths.items) |p| self.allocator.free(p);
    self.paths.deinit(self.allocator);
    self.* = undefined;
}

/// push buffers an entry; the path is duped into self.allocator. Extent data
/// must already be posted to the store, and keys must be unique.
pub fn push(self: *This, io: std.Io, ent: Entry) !void {
    if (self.map.contains(ent.key)) return error.DuplicateKey;
    switch (ent.value) {
        .extent => |ext| {
            const exists = try self.dst.existsUnit(io, ext.ref.cid);
            if (!exists) return error.ExtentRefIntegrity;
        },
        else => {},
    }

    const owned_path = try self.allocator.dupe(u8, ent.key.path);
    errdefer self.allocator.free(owned_path);
    try self.paths.append(self.allocator, owned_path);
    var key = ent.key;
    key.path = owned_path;
    self.map.put(key, ent.value) catch |err| {
        _ = self.paths.pop();
        return err;
    };
}

/// putFile appends a regular file at `path`, posting `data` as extents.
pub fn putFile(self: *This, io: std.Io, path: []const u8, mode: u32, data: []const u8) !void {
    try self.startFile(io, path, mode);
    try self.appendData(io, data);
}

/// startFile begins a new file at `path`, posting its info entry. The path
/// is duplicated and owned by the writer until deinit or flush. Files may be
/// started in any order; ordering is restored at flush.
pub fn startFile(self: *This, io: std.Io, path: []const u8, mode: u32) !void {
    try self.push(io, .{
        .key = .{ .path = path, .end_at = 0 },
        .value = .{ .info = .{ .mode = mode } },
    });
    self.cur_path = self.paths.items[self.paths.items.len - 1];
    self.cur_end_at = 0;
}

/// appendData posts `data` as one or more extents of the most recently
/// started file.
pub fn appendData(self: *This, io: std.Io, data: []const u8) !void {
    if (data.len == 0) return;
    const path = self.cur_path orelse return error.AppendWithoutFile;
    var end_at = self.cur_end_at;
    var offset: usize = 0;
    while (offset < data.len) {
        const n = @min(data.len - offset, stores.MAX_BLOB_SIZE);
        const cid = try wantfs.postBytes(io, self.dst, data[offset .. offset + n]);
        end_at += n;
        self.byte_count += n;
        try self.push(io, .{
            .key = .{ .path = path, .end_at = end_at },
            .value = .{ .extent = .{ .ref = .{ .cid = cid }, .len = @intCast(n) } },
        });
        offset += n;
    }
    self.cur_end_at = end_at;
}

/// flush encodes the buffered entries in strictly increasing key order and
/// produces a Segment referencing them.
pub fn flush(self: *This, io: std.Io) !Segment {
    var w = wantfs.Writer.init(self.allocator, self.dst);
    defer w.deinit();
    var it = try self.map.iterator();
    defer it.deinit();
    while (try it.next()) |kv| {
        try w.push(io, .{ .key = kv.key, .value = kv.value });
    }
    // Writer only accumulates byte_count in appendData; extents pushed
    // directly bypass it, so carry our count over.
    w.byte_count = self.byte_count;
    return try w.flush(io);
}
