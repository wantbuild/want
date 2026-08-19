const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const zmyc = @import("zigcelium");

// MAX_PATH_LEN
pub const MAX_PATH_LEN = 4096;

// PathSize is used to store the number of bytes in a path.
pub const PathSize = u16;

pub const Path = []const u8;

// PathBuf is a constant sized buffer capable of holding
// the longest possible Path.
pub const PathBuf = [MAX_PATH_LEN]u8;

// END_AT_RESET is the sentinel end_at_delta value. A real end_at delta can
// never exceed an extent's max size, so this value marks "end_at resets to
// zero" (a new path begins).
pub const END_AT_RESET: u32 = std.math.maxInt(u32);

pub const Key = struct {
    path: []const u8,
    end_at: u64, // zero for infos, > 0 for extents
};

pub const Value = union(enum(u16)) {
    info: Info,
    extent: Extent,
};

pub const Info = struct {
    mode: u32,
};

pub const Extent = struct {
    ref: myc.Ref(anyopaque),
    len: u32,
};

// Entry is an entry in the filesystem.
pub const Entry = struct {
    key: Key,
    value: Value,

    pub fn is_valid(self: *Entry) bool {
        switch (self.value) {
            .info => return self.key.end_at == 0,
            .extent => return self.key.end_at > 0,
        }
    }

    pub fn to_wire(self: Entry, prev: Key) WireEntry {
        std.debug.assert(self.key.path.len <= MAX_PATH_LEN);
        std.debug.assert(prev.path.len <= MAX_PATH_LEN);

        const common_len = commonPrefixLen(prev.path, self.key.path);

        // end_at is cumulative within a single path. When a new path begins,
        // end_at drops back to zero; encode that as a sentinel delta which
        // from_wire decodes as a reset to zero.
        const end_at_delta: u32 = if (self.key.end_at < prev.end_at)
            END_AT_RESET
        else
            @intCast(self.key.end_at - prev.end_at);

        return .{
            .key = .{
                .backup = @intCast(prev.path.len - common_len),
                .append = self.key.path[common_len..],
                .end_at_delta = end_at_delta,
            },
            .value = self.value,
        };
    }

    pub fn from_wire(alloc: std.mem.Allocator, prev: ?Key, went: WireEntry) !Entry {
        const prev_path = if (prev) |p| p.path else "";
        const prev_end_at = if (prev) |p| p.end_at else 0;

        if (went.key.backup > prev_path.len) return error.InvalidWireBackup;

        const keep_len = prev_path.len - went.key.backup;
        const path_len = keep_len + went.key.append.len;
        if (path_len > MAX_PATH_LEN) return error.PathTooLong;

        const path = try alloc.alloc(u8, path_len);
        if (keep_len > 0) @memcpy(path[0..keep_len], prev_path[0..keep_len]);
        if (went.key.append.len > 0) @memcpy(path[keep_len..], went.key.append);

        const end_at: u64 = if (went.key.end_at_delta == END_AT_RESET)
            0
        else
            std.math.add(u64, prev_end_at, went.key.end_at_delta) catch return error.InvalidWireEndAtDelta;

        var out = Entry{
            .key = .{
                .path = path,
                .end_at = end_at,
            },
            .value = went.value,
        };
        if (!out.is_valid()) {
            alloc.free(path);
            return error.InvalidWireEntry;
        }
        return out;
    }
};

fn commonPrefixLen(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[i] == b[i]) : (i += 1) {}
    return i;
}

// WireKey is the delta-encoded representation used on the wire.
pub const WireKey = struct {
    // append is the new bytes to append to the path.
    append: []const u8,
    // backup is the number of bytes to remove.
    backup: u16,
    _: u16 = 0,
    // end_at_delta is added to the previous end_at.
    end_at_delta: u32,
};

/// MKey is the mycelium type for a key.
pub const MKey = packed struct {
    /// append points to a string in the store.
    append: myc.String,
    backup: u16,
    _: u16,
    end_at_delta: u32,
};

// WireEntry is an entry in wire format.
pub const WireEntry = struct {
    key: WireKey,
    value: Value,
};

pub const MEntry = zmyc.assertType(struct {
    key: MKey,
    value: Value,
});

// A Segment is a contiguous region of the filesystem.
pub const Segment = struct {
    first: Key,
    entries: []const WireEntry,

    MEntry: MEntry,
};

// FS is like a Segment except the first Key is always the root.
pub const MemFS = struct {
    entries: []const Entry,

    pub fn print(self: MemFS, writer: *std.Io.Writer) !void {
        for (self.entries) |entry| {
            switch (entry.value) {
                .info => |info| {
                    try writer.print("{s} end_at={d} info mode={o}\n", .{ entry.key.path, entry.key.end_at, info.mode });
                },
                .extent => |extent| {
                    try writer.print("{s} end_at={d} extent ref=@{d} len={d}\n", .{ entry.key.path, entry.key.end_at, extent.ref.cid, extent.len });
                },
            }
        }
    }
};

// PathSet is an expression referring to a set of paths.
pub const PathSet = union(enum) {
    empty,
    unit: Path,
    prefix: Path,
    suffix: Path,
    NOT: *const PathSet,
    AND: []const PathSet,
    OR: []const PathSet,

    // contains returns true if the PathSet contains the Path
    pub fn contains(self: PathSet, x: Path) bool {
        switch (self) {
            .empty => false,
            .unit => |p| std.mem.eql(u8, p, x),
            .prefix => |p| x.len >= p.len and std.mem.startsWith(u8, x, p),
            .suffix => |p| x.len >= p.len and std.mem.endsWith(u8, x, p),
            .NOT => |child| !child.contains(x),
            .AND => |children| {
                for (children) |child| {
                    if (!child.contains(x)) return false;
                }
                return true;
            },
            .OR => |children| {
                for (children) |child| {
                    if (child.contains(x)) return true;
                }
                return false;
            },
        }
    }

    // destroy recursively frees the PathSet memory from allocator.
    // Depending on how the PathSet was allocated, you may never need to call this.
    pub fn destroy(self: *PathSet, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .empty => {},
            .unit => |p| alloc.free(p),
            .prefix => |p| alloc.free(p),
            .suffix => |p| alloc.free(p),
            .NOT => |child| {
                @constCast(child).deinit(alloc);
                alloc.destroy(child);
            },
            .AND => |children| {
                for (children) |*child| @constCast(child).deinit(alloc);
                alloc.free(children);
            },
            .OR => |children| {
                for (children) |*child| @constCast(child).deinit(alloc);
                alloc.free(children);
            },
        }
    }

    pub fn deinit(self: *PathSet, alloc: std.mem.Allocator) void {
        self.destroy(alloc);
    }

    pub fn destory(self: *PathSet, alloc: std.mem.Allocator) void {
        self.destroy(alloc);
    }

    pub fn clone(self: PathSet, alloc: std.mem.Allocator) !PathSet {
        return switch (self) {
            .empty => .empty,
            .unit => |p| .{ .unit = try alloc.dupe(u8, p) },
            .prefix => |p| .{ .prefix = try alloc.dupe(u8, p) },
            .suffix => |p| .{ .suffix = try alloc.dupe(u8, p) },
            .NOT => |child| blk: {
                const out = try alloc.create(PathSet);
                errdefer alloc.destroy(out);
                out.* = try child.clone(alloc);
                break :blk .{ .NOT = out };
            },
            .AND => |children| blk: {
                var out = try alloc.alloc(PathSet, children.len);
                errdefer alloc.free(out);

                var i: usize = 0;
                errdefer {
                    var j: usize = 0;
                    while (j < i) : (j += 1) out[j].destroy(alloc);
                    alloc.free(out);
                }
                for (children) |child| {
                    out[i] = try child.clone(alloc);
                    i += 1;
                }
                break :blk .{ .AND = out };
            },
            .OR => |children| blk: {
                var out = try alloc.alloc(PathSet, children.len);
                errdefer alloc.free(out);

                var i: usize = 0;
                errdefer {
                    var j: usize = 0;
                    while (j < i) : (j += 1) out[j].destroy(alloc);
                    alloc.free(out);
                }
                for (children) |child| {
                    out[i] = try child.clone(alloc);
                    i += 1;
                }
                break :blk .{ .OR = out };
            },
        };
    }
};

pub const WireIndex = struct {
    entries: []const WireEntry,
    // first is the key of the first entry.
    first: WireKey,

    item_count: u32,
    byte_count: u32,
};

pub const MIndex = zmyc.assertType(packed struct {
    entries: myc.List(zmyc.typeOfMarshal(MEntry)),
    first: MKey,
    item_count: u32,
    byte_count: u32,
});

// Root is the root of the filesystem.
pub const Root = packed struct {
    idx: MIndex,
};

pub fn importPath(io: std.Io, dst: stores.WO, p: Path) !Root {
    var f = try std.Io.Dir.openFileAbsolute(io, p, .{});
    defer f.close(io);
    return try importFile(io, dst, f);
}

// importFile imports a single regular file into the store and returns
// a Root referencing it. The first entry is an Info entry with an empty
// path. The file contents are split into extents of at most
// MAX_BLOB_SIZE bytes each.
pub fn importFile(io: std.Io, dst: stores.WO, f: std.Io.File) !Root {
    const stat = try f.stat(io);
    const total_size = stat.size;

    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(std.heap.page_allocator);

    // Info entry for the file path.
    try entries.append(std.heap.page_allocator, .{
        .key = .{ .path = "", .end_at = 0 },
        .value = .{ .info = .{ .mode = stat.permissions.toMode() } },
    });

    // Read the file contents and post as one or more extents.
    var offset: u64 = 0;
    var end_at: u64 = 0;
    var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
    while (offset < total_size) {
        const chunk_size = @min(@as(usize, stores.MAX_BLOB_SIZE), @as(usize, @intCast(total_size - offset)));
        const n = try std.Io.File.readPositionalAll(f, io, buf[0..chunk_size], offset);
        if (n != chunk_size) return error.UnexpectedEof;
        const cid = try dst.post(io, buf[0..n]);
        end_at += n;
        try entries.append(std.heap.page_allocator, .{
            .key = .{ .path = "", .end_at = end_at },
            .value = .{ .extent = .{ .ref = .{ .cid = cid }, .len = @intCast(n) } },
        });
        offset += n;
    }

    return try rootFromEntries(io, dst, &entries, total_size);
}

// importStream imports a single regular file into the store and returns
// a Root referencing it, reading from `reader`. The first entry is an Info
// entry with an empty path. The stream is read in chunks of at most
// MAX_BLOB_SIZE bytes, each posted as an extent, until end of stream. This
// avoids materializing the whole file in memory or writing it out to disk
// before it is imported.
pub fn importStream(io: std.Io, dst: stores.WO, reader: *std.Io.Reader) !Root {
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(std.heap.page_allocator);

    // Info entry for the file path.
    try entries.append(std.heap.page_allocator, .{
        .key = .{ .path = "", .end_at = 0 },
        .value = .{ .info = .{ .mode = 0o100644 } },
    });

    // Read the stream and post as one or more extents.
    var byte_count: u64 = 0;
    var end_at: u64 = 0;
    var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
    while (true) {
        const n = try reader.readSliceShort(&buf);
        if (n == 0) break;
        const cid = try dst.post(io, buf[0..n]);
        end_at += n;
        byte_count += n;
        try entries.append(std.heap.page_allocator, .{
            .key = .{ .path = "", .end_at = end_at },
            .value = .{ .extent = .{ .ref = .{ .cid = cid }, .len = @intCast(n) } },
        });
    }

    return try rootFromEntries(io, dst, &entries, byte_count);
}

// rootFromEntries encodes `entries` into wire format and returns a Root which
// references them in the store.
fn rootFromEntries(io: std.Io, dst: stores.WO, entries: *const std.ArrayList(Entry), byte_count: u64) !Root {
    // Convert entries to wire format.
    var wire_entries = std.ArrayList(WireEntry).empty;
    defer wire_entries.deinit(std.heap.page_allocator);

    var prev = Key{ .path = "", .end_at = 0 };
    for (entries.items) |entry| {
        try wire_entries.append(std.heap.page_allocator, entry.to_wire(prev));
        prev = entry.key;
    }

    const entries_list = try zmyc.marshal([]const WireEntry, io, dst, wire_entries.items);

    const first_mkey = MKey{
        .append = try zmyc.marshal([]const u8, io, dst, ""),
        .backup = 0,
        ._ = 0,
        .end_at_delta = 0,
    };

    return Root{
        .idx = .{
            .entries = entries_list,
            .first = first_mkey,
            .item_count = @intCast(entries.items.len),
            .byte_count = @intCast(byte_count),
        },
    };
}

// readFile reads all file data from a Root and returns it as an owned
// slice. The Root must have been created by importFile (flat, depth 0).
pub fn readFile(allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, root: Root) ![]u8 {
    // Unmarshal the entries list from the store.
    const entries = try zmyc.unmarshal([]MEntry, allocator, io, ro, root.idx.entries);
    defer allocator.free(entries);

    // Calculate total extent data size.
    var total: usize = 0;
    for (entries) |mentr| {
        switch (mentr.value) {
            .extent => |ext| total += ext.len,
            .info => {},
        }
    }

    // Read extent data.
    const out = try allocator.alloc(u8, total);
    errdefer allocator.free(out);
    var off: usize = 0;
    for (entries) |mentr| {
        switch (mentr.value) {
            .extent => |ext| {
                const got = try ro.get(io, ext.ref.cid, out[off .. off + ext.len]);
                if (got != ext.len) return error.InvalidLoadSize;
                off += ext.len;
            },
            .info => {},
        }
    }
    return out;
}

/// Writer accumulates a filesystem tree as a sequence of entries and produces
/// a Root on flush. Files are added one at a time via `startFile` (which posts
/// the file's info entry) followed by zero or more `appendData` calls (which
/// post extents referencing the file's content). File content is posted to the
/// store as it is appended, so only entry metadata is buffered in memory.
pub const Writer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    dst: stores.WO,
    entries: std.ArrayList(Entry) = .empty,
    paths: std.ArrayList([]const u8) = .empty,
    prev_path: ?[]const u8 = null,
    byte_count: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, dst: stores.WO) Writer {
        return .{ .allocator = allocator, .io = io, .dst = dst };
    }

    pub fn deinit(self: *Writer) void {
        for (self.paths.items) |p| self.allocator.free(p);
        self.paths.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// putFile appends a regular file at `path`, posting `data` as extents.
    pub fn putFile(self: *Writer, path: []const u8, mode: u32, data: []const u8) !void {
        try self.startFile(path, mode);
        try self.appendData(data);
    }

    /// startFile begins a new file at `path`, posting its info entry. The path
    /// is duplicated and owned by the Writer until deinit or flush.
    ///
    /// Paths must be added in strictly increasing byte order: the wire format
    /// delta-encodes each path against the previous one, so an out-of-order
    /// path would corrupt the resulting Root.
    pub fn startFile(self: *Writer, path: []const u8, mode: u32) !void {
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
    pub fn appendData(self: *Writer, data: []const u8) !void {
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
    pub fn flush(self: *Writer) !Root {
        return try rootFromEntries(self.io, self.dst, &self.entries, self.byte_count);
    }
};
