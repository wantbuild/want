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

/// Extent is a run of file bytes referenced by a content-addressed blob. It
/// is the same shape as myc.List(u8) (a blob ref plus a byte length), and is
/// deliberately defined as such so its marshalled type descriptor is a plain
/// List(Byte) — expressible from spore without exposing an opaque Ref.
pub const Extent = myc.List(u8);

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

pub const PathSet = @import("pathset.zig").PathSet;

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

// rootFromEntries encodes `entries` into wire format and returns a Root which
// references them in the store.
pub fn rootFromEntries(io: std.Io, dst: stores.WO, entries: *const std.ArrayList(Entry), byte_count: u64) !Root {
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

/// FileAgg is an in-memory aggregate of file information, which is spread
/// across multiple entries in the on-disk format.
/// FileAgg is private and should not be exported, it is an implementation detail.
const FileAgg = struct {
    info: Info,
    extents: []const Extent,
    size: usize,

    pub fn init(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, root: Root, path: []const u8) !FileAgg {
        var it = try Iter.init(io, alloc, ro, root, Iter.PathSpan.unit(path));
        defer it.deinit();

        const firstEntry = try it.next(io);
        if (firstEntry == null) return error.MissingInfoEntry;
        const info = switch (firstEntry.?.value) {
            .info => |info| info,
            else => return error.MissingInfoEntry,
        };

        // Collect extents and compute the total size in a single pass. The
        // extents slice is returned in `self` and freed by deinit, so the
        // list must not be deinit'd here.
        var extents: std.ArrayList(Extent) = .empty;
        var total: usize = 0;
        while (try it.next(io)) |entry| {
            switch (entry.value) {
                .extent => |ext| {
                    try extents.append(alloc, ext);
                    total += ext.len;
                },
                .info => return error.UnexpectedInfoEntry,
            }
        }
        return .{ .info = info, .extents = extents.items, .size = total };
    }

    pub fn deinit(self: FileAgg, alloc: std.mem.Allocator) void {
        alloc.free(self.extents);
    }
};

/// readFileAlloc reads all file data from a path (which can be "" for the root) and returns it as an owned
/// slice.
/// In general, the keyspace under path must contain 1 Info entry for a file, and
/// some number of extents, which make up the file.
/// For a file at the root: the Root must have been created by importFile (flat, depth 0).
pub fn readFileAlloc(io: std.Io, a: std.mem.Allocator, ro: stores.RO, root: Root, path: []const u8) ![]u8 {
    const fileAgg = try FileAgg.init(io, a, ro, root, path);
    defer fileAgg.deinit(a);

    // Read extent data.
    const out = try a.alloc(u8, fileAgg.size);
    errdefer a.free(out);
    var off: usize = 0;
    for (fileAgg.extents) |ext| {
        const got = try ro.get(io, ext.ref.cid, out[off .. off + ext.len]);
        if (got != ext.len) return error.InvalidLoadSize;
        off += ext.len;
    }
    return out;
}

/// Writer accumulates a filesystem tree as a sequence of entries and produces
/// a Root on flush. Files are added one at a time via `startFile` (which posts
/// the file's info entry) followed by zero or more `appendData` calls (which
/// post extents referencing the file's content). File content is posted to the
/// store as it is appended, so only entry metadata is buffered in memory.
pub const Writer = @import("./writer.zig");
pub const Iter = @import("./iterator.zig");
pub const PathSpan = Iter.PathSpan;

// Port consolidates all operations that read from or write to the real POSIX
// filesystem (importPath, importFile, importDir, materialize). The individual
// symbols are re-exported below for compatibility with existing call sites.
const porting = @import("./porting.zig");
pub const importStream = porting.importStream;
pub const importPath = porting.importPath;
pub const importFile = porting.importFile;
pub const materialize = porting.materialize;
pub const importDir = porting.importDir;

test {
    std.testing.refAllDecls(@This());
    _ = @import("wantfs_test.zig");
}
