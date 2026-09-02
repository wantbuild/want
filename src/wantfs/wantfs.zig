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

// readFile reads all file data from a Root and returns it as an owned
// slice. The Root must have been created by importFile (flat, depth 0).
pub fn readFile(allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, root: Root) ![]u8 {
    var it = try Iter.init(allocator, io, ro, root);
    defer it.deinit();

    // Collect extents and compute the total size in a single pass.
    var extents: std.ArrayList(Extent) = .empty;
    defer extents.deinit(allocator);
    var total: usize = 0;
    while (try it.next()) |entry| {
        switch (entry.value) {
            .extent => |ext| {
                try extents.append(allocator, ext);
                total += ext.len;
            },
            .info => {},
        }
    }

    // Read extent data.
    const out = try allocator.alloc(u8, total);
    errdefer allocator.free(out);
    var off: usize = 0;
    for (extents.items) |ext| {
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

// Port consolidates all operations that read from or write to the real POSIX
// filesystem (importPath, importFile, importDir, materialize). The individual
// symbols are re-exported below for compatibility with existing call sites.
pub const porting = @import("./porting.zig");
pub const importPath = porting.importPath;
pub const importFile = porting.importFile;
pub const materialize = porting.materialize;
pub const importDir = porting.importDir;
