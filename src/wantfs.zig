const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");

// MAX_PATH_LEN
pub const MAX_PATH_LEN = 4096;

// PathSize is used to store the number of bytes in a path.
pub const PathSize = u16;

pub const Path = []const u8;

// PathBuf is a constant sized buffer capable of holding
// the longest possible Path.
pub const PathBuf = [MAX_PATH_LEN]u8;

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
    ref: myc.Ref,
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
        std.debug.assert(self.key.end_at >= prev.end_at);

        const common_len = commonPrefixLen(prev.path, self.key.path);

        return .{
            .key = .{
                .backup = @intCast(prev.path.len - common_len),
                .append = self.key.path[common_len..],
                .end_at_delta = @intCast(self.key.end_at - prev.end_at),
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

        const end_at = std.math.add(u64, prev_end_at, went.key.end_at_delta) catch return error.InvalidWireEndAtDelta;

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
    append: myc.List,
    backup: u16,
    _: u16,
    end_at_delta: u32,
};

// WireEntry is an entry in wire format.
pub const WireEntry = struct {
    key: WireKey,
    value: Value,
};

pub const MEntry = struct {
    key: MKey,
    value: Value,
};

// A Segment is a contiguous region of the filesystem.
pub const Segment = struct {
    first: Key,
    entries: []const WireEntry,

    MEntry: MEntry,

    // read_file reads the contents of a file starting at offset.
    pub fn read_file(self: Segment, ro: stores.RO, p: Path, offset: u64, buf: []u8) !u32 {
        _ = self;
        _ = p;
        _ = offset;
        _ = buf;
        _ = ro;
        return error.NotImplemented;
    }
};

const myceliumIndex = !myc.marshalType([]WireIndex){};

// FS is like a Segment except the first Key is always the root.
pub const MemFS = struct {
    entries: []const Entry,

    pub fn marshal(self: MemFS, io: std.Io, s: stores.WO) !myc.marshalType(Root) {
        var root_idx: ?WireIndex = null;
        const buf: [stores.MAX_BLOB_SIZE / myc.size_of(Root)]u8 = .{};
        const alloc = std.heap.FixedBufferAllocator.init(buf);
        var list = std.ArrayList(myc.marshalType(WireEntry)).init(alloc);
        for (self.entries) |ent| {
            const went = ent.to_wire();
            try list.append(went.marshal());
        }
        if (root_idx == null) {
            root_idx = .{WireEntry};
        }
        return myc.marshal(myc.marshalType(WireIndex), io, s, root_idx);
    }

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
    ref: myc.Ref,
    // 0 means ref contains entries.
    depth: u8,
    // first is the key of the first entry.
    first: WireKey,

    item_count: u32,
    byte_count: u32,
};

pub const MIndex = myc.assertType(packed struct {
    ref: myc.Ref,
    depth: u8,
    _: u24 = 0,
    first: MKey,
    item_count: u32,
    byte_count: u32,
});

// Root is the root of the filesystem.
pub const Root = packed struct {
    idx: MIndex,
    first: myc.List,

    pub fn marshal(self: Root, io: std.Io, s: stores.WO) myc.marshalType(Root) {
        return myc.marshal(Root, io, s, self);
    }
};
