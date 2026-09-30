const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs.zig");
const zmyc = @import("zigcelium");
const myc = @import("mycelium");

const Entry = wantfs.Entry;
const Segment = wantfs.Segment;
const MEntry = wantfs.MEntry;
const MKey = wantfs.MKey;
const PathBuf = wantfs.PathBuf;
const MAX_PATH_LEN = wantfs.MAX_PATH_LEN;

const This = @This();

/// Writer accumulates a filesystem tree as a sequence of entries and produces
/// a Segment on flush. Files are added one at a time via `startFile` (which posts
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
// The first entry's key, in a fixed-size buffer, used to build the index's
// `last` delta key on flush (only first_buf[0..first_len] is the path).
first_buf: PathBuf = undefined,
first_len: usize = 0,
first_end_at: u64 = 0,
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
    const prev_path = self.prev_buf[0..self.prev_len];
    const is_first = self.entries.items.len == 0;
    // check ordering, self.prev < ent *must* be true
    if (!is_first) {
        const prev = wantfs.Key{ .path = prev_path, .end_at = self.prev_end_at };
        if (wantfs.Key.compare(prev, ent.key) != .lt) return error.OutOfOrderEntries;
    }
    // check that the Value exists in the store.
    switch (ent.value) {
        .extent => |ext| {
            const exists = try self.dst.existsUnit(io, ext.ref.cid);
            if (!exists) return error.ExtentRefIntegrity;
            // byte_count is the total number of file-content bytes in the
            // segment; every extent is added exactly once, whether it is
            // pushed directly or via appendData.
            self.byte_count += ext.len;
        },
        else => {},
    }

    // Delta-encode the path against the previous one and post the append
    // suffix to the store. The first entry is delta-encoded against itself, so
    // it is a zero delta rooted at the index's full `first` key; this lets a
    // prefix be added to or removed from the segment by changing `first`
    // alone.
    const prev_key = if (is_first) ent.key else wantfs.Key{ .path = prev_path, .end_at = self.prev_end_at };
    const went = ent.to_wire(prev_key);
    const append = try zmyc.marshal([]const u8, io, self.dst, went.key.append);
    if (is_first) {
        @memcpy(self.first_buf[0..ent.key.path.len], ent.key.path);
        self.first_len = ent.key.path.len;
        self.first_end_at = ent.key.end_at;
    }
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
/// path would corrupt the resulting Segment.
pub fn startFile(self: *This, io: std.Io, path: []const u8, mode: u32) !void {
    if (self.entries.items.len > 0) {
        if (wantfs.comparePaths(self.prev_buf[0..self.prev_len], path) != .lt) return error.OutOfOrderPath;
    }
    try self.push(io, .{
        .key = .{ .path = path, .end_at = 0 },
        .value = .{ .info = .{ .mode = mode } },
    });
}

/// PostRet is returned by postData
pub const PostRet = struct {
    ext_count: usize,
    byte_count: u64,
};

// postData is safe to call concurrently, but it has no effect on the writer state.
// It writes to the store and returns an extent.
// this can be used with push for concurrent uploads.
pub fn postData(self: *@This(), io: std.Io, data: []const u8, exts: []wantfs.Extent) !PostRet {
    var offset: usize = 0;
    var ext_count = 0;
    while (offset < data.len) {
        if (ext_count >= exts.len) return error.ShortExtentOutputBuffer;
        const n = @min(data.len - offset, stores.MAX_BLOB_SIZE);
        const ext = try myc.String.init(io, self.dst, data[offset .. offset + n]);
        exts[ext_count] = ext;
        ext_count += 1;
        offset += n;
    }
    return .{
        .byte_count = @intCast(offset),
        .ext_count = ext_count,
    };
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
        try self.push(io, .{
            .key = .{ .path = self.prev_buf[0..self.prev_len], .end_at = end_at },
            .value = .{ .extent = .{ .ref = .{ .cid = cid }, .len = @intCast(n) } },
        });
        offset += n;
    }
}

/// flush posts the buffered MEntry list and produces a Segment referencing it.
pub fn flush(self: *This, io: std.Io) !Segment {
    const entries_list = try zmyc.marshal([]const MEntry, io, self.dst, self.entries.items);

    // The index's first key is the writer's tracked first full key; the
    // entries are deltas rooted at it (see push), so entries[0] is a zero
    // delta and cannot supply the first key itself.
    const first_mkey = if (self.entries.items.len > 0) MKey{
        .append = try zmyc.marshal([]const u8, io, self.dst, self.first_buf[0..self.first_len]),
        .backup = 0,
        .padding = 0,
        .end_at_delta = @intCast(self.first_end_at),
    } else MKey{
        .append = try zmyc.marshal([]const u8, io, self.dst, ""),
        .backup = 0,
        .padding = 0,
        .end_at_delta = 0,
    };

    // The last key as a delta from the first (empty when there are no
    // entries, since both keys are then empty).
    const first_key = wantfs.Key{ .path = self.first_buf[0..self.first_len], .end_at = self.first_end_at };
    const last_key = wantfs.Key{ .path = self.prev_buf[0..self.prev_len], .end_at = self.prev_end_at };
    const last_wire = last_key.delta(first_key);
    const last_mkey = MKey{
        .append = try zmyc.marshal([]const u8, io, self.dst, last_wire.append),
        .backup = last_wire.backup,
        .padding = 0,
        .end_at_delta = last_wire.end_at_delta,
    };

    return Segment{
        .idx = .{
            .entries = entries_list,
            .first = first_mkey,
            .last = last_mkey,
            .item_count = self.entries.items.len,
            .byte_count = self.byte_count,
        },
    };
}

/// copyAll copies all entries from an iterator
pub fn copyAll(w: *@This(), io: std.Io, it: *wantfs.Iter) !void {
    while (try it.next(io)) |ent| {
        try w.push(io, ent);
    }
}
