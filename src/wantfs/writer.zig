const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs.zig");
const zmyc = @import("zigcelium");

const Entry = wantfs.Entry;
const Root = wantfs.Root;
const MEntry = wantfs.MEntry;
const MKey = wantfs.MKey;
const PathBuf = wantfs.PathBuf;
const MAX_PATH_LEN = wantfs.MAX_PATH_LEN;

const This = @This();

/// Writer accumulates a filesystem tree as a sequence of entries and produces
/// a Root on flush. Files are added one at a time via `startFile` (which posts
/// the file's info entry) followed by zero or more `appendData` calls (which
/// post extents referencing the file's content).
///
/// Entries are buffered in their wire form (MEntry): each path is
/// delta-encoded against the previous entry and its append suffix is posted
/// to the store as the entry is added. The Writer therefore holds no
/// per-entry memory — only the previous entry's path, in a fixed-size buffer
/// reused across entries, which is needed to compute the next delta.
/// DO NOT use allocator, we only retain it to free the entries during deinit.
allocator: std.mem.Allocator,
dst: stores.WO,
entries: std.ArrayList(MEntry) = .empty,
// The previous entry's key: its path in a reused fixed-size buffer (only
// prev_buf[0..prev_len] is the path) and its end_at.
prev_buf: PathBuf = undefined,
prev_len: usize = 0,
prev_end_at: u64 = 0,
byte_count: u64 = 0,

pub fn init(allocator: std.mem.Allocator, dst: stores.WO) This {
    return .{ .allocator = allocator, .dst = dst };
}

pub fn deinit(self: *This) void {
    self.entries.deinit(self.allocator);
    self.* = undefined;
}

/// push writes an entry directly to the writer. The entry's path suffix is
/// posted to the store; the caller's path bytes are not retained.
pub fn push(self: *This, io: std.Io, ent: Entry) !void {
    if (ent.key.path.len > MAX_PATH_LEN) return error.PathTooLong;
    // check ordering, self.prev < ent *must* be true
    const prev_path = self.prev_buf[0..self.prev_len];
    if (self.entries.items.len > 0) {
        const prev = wantfs.Key{ .path = prev_path, .end_at = self.prev_end_at };
        if (wantfs.Key.compare(prev, ent.key) != .lt) return error.OutOfOrderEntries;
    }
    // check that the Value exists in the store.
    switch (ent.value) {
        .extent => |ext| {
            const exists = try self.dst.existsUnit(io, ext.ref.cid);
            if (!exists) return error.ExtentRefIntegrity;
        },
        else => {},
    }

    // Delta-encode the path against the previous one and post the append
    // suffix to the store.
    const went = ent.to_wire(.{ .path = prev_path, .end_at = self.prev_end_at });
    const append = try zmyc.marshal([]const u8, io, self.dst, went.key.append);
    try self.entries.append(self.allocator, .{
        .key = .{
            .append = append,
            .backup = went.key.backup,
            .padding = 0,
            .end_at_delta = went.key.end_at_delta,
        },
        .value = ent.value,
    });

    // The previous key becomes this entry's key. When appendData pushes an
    // extent it passes prev_path back in; the equality check skips the
    // self-copy.
    if (!std.mem.eql(u8, prev_path, ent.key.path)) {
        @memcpy(self.prev_buf[0..ent.key.path.len], ent.key.path);
        self.prev_len = ent.key.path.len;
    }
    self.prev_end_at = ent.key.end_at;
}

/// putFile appends a regular file at `path`, posting `data` as extents.
pub fn putFile(self: *This, io: std.Io, path: []const u8, mode: u32, data: []const u8) !void {
    try self.startFile(io, path, mode);
    try self.appendData(io, data);
}

/// startFile begins a new file at `path`, posting its info entry.
///
/// Paths must be added in strictly increasing byte order: the wire format
/// delta-encodes each path against the previous one, so an out-of-order
/// path would corrupt the resulting Root.
pub fn startFile(self: *This, io: std.Io, path: []const u8, mode: u32) !void {
    if (self.entries.items.len > 0) {
        if (std.mem.order(u8, self.prev_buf[0..self.prev_len], path) != .lt) return error.OutOfOrderPath;
    }
    try self.push(io, .{
        .key = .{ .path = path, .end_at = 0 },
        .value = .{ .info = .{ .mode = mode } },
    });
}

/// appendData posts `data` as one or more extents of the most recent file.
pub fn appendData(self: *@This(), io: std.Io, data: []const u8) !void {
    if (data.len == 0) return;
    if (self.entries.items.len == 0) return error.AppendWithoutFile;
    var end_at = self.prev_end_at;
    var offset: usize = 0;
    while (offset < data.len) {
        const n = @min(data.len - offset, stores.MAX_BLOB_SIZE);
        const cid = try wantfs.postBytes(io, self.dst, data[offset .. offset + n]);
        end_at += n;
        self.byte_count += n;
        try self.push(io, .{
            .key = .{ .path = self.prev_buf[0..self.prev_len], .end_at = end_at },
            .value = .{ .extent = .{ .ref = .{ .cid = cid }, .len = @intCast(n) } },
        });
        offset += n;
    }
}

/// flush posts the buffered MEntry list and produces a Root referencing it.
pub fn flush(self: *This, io: std.Io) !Root {
    const entries_list = try zmyc.marshal([]const MEntry, io, self.dst, self.entries.items);

    const first_mkey = MKey{
        .append = try zmyc.marshal([]const u8, io, self.dst, ""),
        .backup = 0,
        .padding = 0,
        .end_at_delta = 0,
    };

    return Root{
        .idx = .{
            .entries = entries_list,
            .first = first_mkey,
            .item_count = @intCast(self.entries.items.len),
            .byte_count = @intCast(self.byte_count),
        },
    };
}
