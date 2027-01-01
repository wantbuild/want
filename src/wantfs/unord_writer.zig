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
/// lock guards `map`, which may be pushed to from several tasks (e.g. parallel
/// import futures) while a single flush reads it.
lock: std.Io.Mutex = .init,

pub fn init(allocator: std.mem.Allocator, dst: stores.WO) This {
    return .{ .allocator = allocator, .dst = dst, .map = Map.init(allocator) };
}

pub fn deinit(self: *This) void {
    self.map.deinit();
    self.* = undefined;
}

/// pathExists reports whether a file path is already buffered. Every file
/// starts with an info entry at end_at 0, so that key answers whether the path
/// has been started, without exposing the backing map.
pub fn pathExists(self: *This, io: std.Io, path: []const u8) bool {
    self.lock.lockUncancelable(io);
    defer self.lock.unlock(io);
    return self.map.contains(.{ .path = path, .end_at = 0 });
}

/// push buffers an entry. Extent data must already be posted to the store, and
/// keys must be unique (put replaces instead).
///
/// The entry's path is **borrowed**: unlike `wantfs.Writer`, which only needs a
/// path for the duration of the call, `UnorderedWriter` stores it in the btree
/// and reads it again in `flush`. The caller must keep every pushed path valid
/// until `flush` returns.
pub fn push(self: *This, io: std.Io, ent: Entry) !void {
    try self.checkExtent(io, ent.value);
    self.lock.lockUncancelable(io);
    defer self.lock.unlock(io);
    if (self.map.contains(ent.key)) return error.DuplicateKey;
    try self.map.put(ent.key, ent.value);
}

/// put buffers an entry like push, but replaces any entry already buffered
/// under the same key instead of failing: the last put wins. Extent data must
/// already be posted to the store.
///
/// The entry's path is **borrowed**; see `push`.
pub fn put(self: *This, io: std.Io, ent: Entry) !void {
    try self.checkExtent(io, ent.value);
    self.lock.lockUncancelable(io);
    defer self.lock.unlock(io);
    try self.map.put(ent.key, ent.value);
}

/// checkExtent verifies that an extent entry's blob is already posted to the
/// store, so flush can reference it.
fn checkExtent(self: *This, io: std.Io, value: wantfs.Value) !void {
    switch (value) {
        .extent => |ext| {
            const exists = try self.dst.existsUnit(io, ext.ref);
            if (!exists) return error.ExtentRefIntegrity;
        },
        else => {},
    }
}

/// putFile appends a regular file at `path`, posting `data` as extents. Posting
/// (the expensive part) happens outside the lock; only the map insertions are
/// serialized. The path is borrowed; see `push`.
pub fn putFile(self: *This, io: std.Io, path: []const u8, mode: u32, data: []const u8) !void {
    try self.startFile(io, path, mode);

    var end_at: u64 = 0;
    var offset: usize = 0;
    while (offset < data.len) {
        const n = @min(data.len - offset, stores.MAX_BLOB_SIZE);
        const cid = try wantfs.postBytes(io, self.dst, data[offset .. offset + n]);
        end_at += n;
        try self.push(io, .{
            .key = .{ .path = path, .end_at = end_at },
            .value = .{ .extent = .{ .ref = cid, .len = @intCast(n) } },
        });
        offset += n;
    }
}

/// startFile begins a new file at `path`, posting its info entry. The path is
/// borrowed; see `push`.
pub fn startFile(self: *This, io: std.Io, path: []const u8, mode: u32) !void {
    try self.push(io, .{
        .key = .{ .path = path, .end_at = 0 },
        .value = .{ .info = .{ .mode = mode } },
    });
}

/// flush encodes the buffered entries in strictly increasing key order and
/// produces a Segment referencing them. The writer deinits itself, so the
/// Segment's paths are cloned into the writer's allocator: the caller owns
/// the returned Segment and frees it with `Segment.deinit(alloc)`.
pub fn flush(self: *This, io: std.Io) !Segment {
    self.lock.lockUncancelable(io);
    defer self.lock.unlock(io);

    var w = try wantfs.Writer.init(self.allocator, self.dst);
    defer w.deinit();
    var it = try self.map.iterator();
    defer it.deinit();
    // Writer.push accumulates byte_count from every extent.
    while (try it.next()) |kv| {
        try w.push(io, .{ .key = kv.key, .value = kv.value });
    }
    const seg = try w.flush(io);
    return try seg.clone(self.allocator);
}
