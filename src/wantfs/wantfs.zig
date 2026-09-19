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

    pub fn compare(a: Key, b: Key) std.math.Order {
        const c1 = std.mem.order(u8, a.path, b.path);
        if (c1 != .eq) return c1;
        const c2 = std.math.order(a.end_at, b.end_at);
        if (c2 != .eq) return c2;
        return .eq;
    }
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

    pub fn compare(a: Entry, b: Entry) std.math.Order {
        return Key.compare(a.key, b.key);
    }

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
    padding: u16 = 0,
    // end_at_delta is added to the previous end_at.
    end_at_delta: u32,
};

/// MKey is the mycelium type for a key.
pub const MKey = packed struct {
    /// append points to a string in the store.
    append: myc.String,
    backup: u16,
    padding: u16,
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

/// MRoot is the mycelium type for a Root: Root's marshaled form, used as the
/// fs Proc's out type on the wire.
pub const MRoot = zmyc.typeOfMarshal(Root);

pub const FilterFn = fn (ent: Entry) bool;

// Root is the root of the filesystem.
pub const Root = packed struct {
    idx: MIndex,

    /// filter applies a predicate over all the entries in the filesystem, producing a new Root in dst.
    pub fn filter(root: Root, io: std.Io, alloc: std.mem.Allocator, s: stores.RW, pred: *const FilterFn) !Root {
        var it = try Iter.init(io, alloc, s.ro(), root, .{});
        defer it.deinit();
        var w = Writer.init(alloc, s.wo());
        defer w.deinit();
        while (try it.next(io)) |entry| {
            if (!pred(entry)) continue;
            try w.push(io, entry);
        }
        return w.flush(io);
    }

    /// pick re-roots the subtree at `path` within `root`, producing a new
    /// Root that manipulates only the root metadata of the source tree.
    ///
    /// The delta encoding makes this cheap: the subtree occupies a contiguous
    /// run [k, m) of the source's entries, and within a run every entry's delta
    /// survives the prefix strip unchanged — stripping a common prefix from
    /// consecutive paths alters neither the append suffix nor the backup count
    /// (both are relative to the previous path, which shrinks by the same
    /// prefix). Only two entries are re-encoded:
    ///
    ///   - the run's first entry (the subtree root), which becomes the empty
    ///     path with a reset end_at, and
    ///   - the entry right after it, whose append would otherwise keep the
    ///     stripped separator ("/child" -> "child").
    ///
    /// Every other entry is copied verbatim, sharing its append blob by
    /// reference — content-addressed, already in the store, nothing re-read or
    /// re-posted. The scan to locate the run walks the delta chain (one small
    /// blob read per entry into reused buffers, no allocations).
    pub fn pick(root: Root, io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, path: []const u8) !Root {
        const target = std.mem.trimStart(u8, path, "/");
        if (target.len == 0) {
            // Picking the root: the tree already is the result.
            return root;
        }

        // Decode the wire entries once. The append deltas stay as store refs —
        // no blob reads happen here.
        const mentries = try zmyc.unmarshal([]MEntry, alloc, io, ro, root.idx.entries);
        defer alloc.free(mentries);

        // Scan for the subtree run [k, m). Paths are decoded with reused
        // buffers; the only per-entry cost is fetching the append blob.
        var bufs: [2][MAX_PATH_LEN]u8 = undefined;
        var append_buf: [MAX_PATH_LEN]u8 = undefined;
        var cur: usize = 0;
        var prev_len: usize = 0;

        var k: ?usize = null;
        var m: usize = mentries.len;
        var byte_count: u64 = 0;
        // The second run entry needs re-encoding only when the run's first entry
        // is the target's own entry (the entry after it is delta-encoded against
        // the target's full path, which the strip changes). When the tree has no
        // entry for the target itself, the run starts at a child and every delta
        // after the first is relative to a stripped path already.
        var first_is_target = false;
        var second_stripped: []const u8 = "";
        var first_stripped: []const u8 = "";

        defer {
            if (second_stripped.len > 0) alloc.free(second_stripped);
            if (first_stripped.len > 0) alloc.free(first_stripped);
        }

        for (mentries, 0..) |me, i| {
            // Zero-length appends (e.g. extents sharing their file's path) have
            // no blob to fetch.
            var n: usize = 0;
            if (me.key.append.len > 0) {
                n = try ro.get(io, me.key.append.ref.cid, &append_buf);
                if (n != me.key.append.len) return error.InvalidLoadSize;
            }

            const keep = prev_len - me.key.backup;
            const path_len = keep + n;
            if (path_len > MAX_PATH_LEN) return error.PathTooLong;

            const src = bufs[cur][0..prev_len];
            const dst = bufs[1 - cur][0..path_len];
            @memcpy(dst[0..keep], src[0..keep]);
            @memcpy(dst[keep..path_len], append_buf[0..n]);
            cur = 1 - cur;
            prev_len = path_len;

            const p = dst;
            const in_subtree = std.mem.eql(u8, p, target) or
                (p.len > target.len and std.mem.startsWith(u8, p, target) and p[target.len] == '/');

            if (k == null) {
                if (in_subtree) {
                    k = i;
                    first_is_target = std.mem.eql(u8, p, target);
                    // The run's first entry is re-encoded to its stripped path:
                    // "" for the target's own entry, the child's relative path
                    // otherwise.
                    const stripped = if (first_is_target) "" else p[target.len + 1 ..];
                    first_stripped = try alloc.dupe(u8, stripped);
                } else if (std.mem.order(u8, p, target) == .gt) {
                    // Sorted entries: past the target and not inside it — the
                    // subtree does not exist in this tree.
                    return error.FileNotFound;
                }
                continue;
            }

            switch (me.value) {
                .extent => |ext| byte_count += ext.len,
                .info => {},
            }

            if (!in_subtree) {
                m = i;
                break;
            }

            // Save the entry after the subtree root: its delta must be
            // re-encoded against the new base when the root entry is the
            // target's own entry.
            if (i == k.? + 1) {
                const stripped = if (p.len > target.len) p[target.len + 1 ..] else "";
                second_stripped = try alloc.dupe(u8, stripped);
            }
        }

        const start = k orelse return error.FileNotFound;
        const count = m - start;
        if (count == 0) return error.FileNotFound;

        // Build the new entries: the run with its first two entries re-encoded
        // and the rest copied verbatim (sharing the append blob refs).
        const new_entries = try alloc.alloc(MEntry, count);
        defer alloc.free(new_entries);

        const first_str = try zmyc.marshal([]const u8, io, wo, first_stripped);
        new_entries[0] = .{
            .key = .{ .append = first_str, .backup = 0, .padding = 0, .end_at_delta = END_AT_RESET },
            .value = mentries[start].value,
        };
        if (count > 1 and first_is_target) {
            const second_str = try zmyc.marshal([]const u8, io, wo, second_stripped);
            new_entries[1] = .{
                .key = .{ .append = second_str, .backup = 0, .padding = 0, .end_at_delta = mentries[start + 1].key.end_at_delta },
                .value = mentries[start + 1].value,
            };
            @memcpy(new_entries[2..], mentries[start + 2 .. m]);
        } else if (count > 1) {
            @memcpy(new_entries[1..], mentries[start + 1 .. m]);
        }

        const entries_list = try zmyc.marshal([]MEntry, io, wo, new_entries);
        const first_mkey = MKey{
            .append = try zmyc.marshal([]const u8, io, wo, ""),
            .backup = 0,
            .padding = 0,
            .end_at_delta = 0,
        };

        return Root{
            .idx = .{
                .entries = entries_list,
                .first = first_mkey,
                .item_count = @intCast(count),
                .byte_count = @intCast(byte_count),
            },
        };
    }
};

// rootFromEntries encodes `entries` into wire format and returns a Root which
// references them in the store.
pub fn rootFromEntries(io: std.Io, dst: stores.WO, entries: *const std.ArrayList(Entry), byte_count: u64) !Root {
    // Convert entries to wire format, posting each key's append bytes to the
    // store so the MEntry keys reference them (the same shape Writer.push
    // produces).
    var mentries = std.ArrayList(MEntry).empty;
    defer mentries.deinit(std.heap.page_allocator);

    var prev = Key{ .path = "", .end_at = 0 };
    for (entries.items) |entry| {
        const went = entry.to_wire(prev);
        const append = try zmyc.marshal([]const u8, io, dst, went.key.append);
        try mentries.append(std.heap.page_allocator, .{
            .key = .{
                .append = append,
                .backup = went.key.backup,
                .padding = went.key.padding,
                .end_at_delta = went.key.end_at_delta,
            },
            .value = entry.value,
        });
        prev = entry.key;
    }

    const entries_list = try zmyc.marshal([]MEntry, io, dst, mentries.items);

    const first_mkey = MKey{
        .append = try zmyc.marshal([]const u8, io, dst, ""),
        .backup = 0,
        .padding = 0,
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
    extents: std.ArrayList(Extent) = .empty,
    size: usize = 0,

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
        // list is owned by the returned FileAgg and freed by deinit.
        var agg = FileAgg{ .info = info };
        errdefer agg.extents.deinit(alloc);
        while (try it.next(io)) |entry| {
            switch (entry.value) {
                .extent => |ext| {
                    try agg.extents.append(alloc, ext);
                    agg.size += ext.len;
                },
                .info => return error.UnexpectedInfoEntry,
            }
        }
        return agg;
    }

    pub fn deinit(self: *FileAgg, alloc: std.mem.Allocator) void {
        self.extents.deinit(alloc);
    }
};

/// readFileAlloc reads all file data from a path (which can be "" for the root) and returns it as an owned
/// slice.
/// In general, the keyspace under path must contain 1 Info entry for a file, and
/// some number of extents, which make up the file.
/// For a file at the root: the Root must have been created by importPath (flat, depth 0).
/// TODO: move this to a method on Root.
pub fn readFileAlloc(io: std.Io, a: std.mem.Allocator, ro: stores.RO, root: Root, path: []const u8) ![]u8 {
    var fileAgg = try FileAgg.init(io, a, ro, root, path);
    defer fileAgg.deinit(a);

    // Read extent data.
    const out = try a.alloc(u8, fileAgg.size);
    errdefer a.free(out);
    var off: usize = 0;
    for (fileAgg.extents.items) |ext| {
        const got = try ro.get(io, ext.ref.cid, out[off .. off + ext.len]);
        if (got != ext.len) return error.InvalidLoadSize;
        off += ext.len;
    }
    return out;
}

pub fn postBytes(io: std.Io, w: stores.WO, data: []const u8) !stores.CID {
    const list = try myc.String.init(io, w, data);
    return list.ref.cid;
}

/// Writer accumulates a filesystem tree as a sequence of entries and produces
/// a Root on flush. Files are added one at a time via `startFile` (which posts
/// the file's info entry) followed by zero or more `appendData` calls (which
/// post extents referencing the file's content). File content is posted to the
/// store as it is appended, so only entry metadata is buffered in memory.
pub const Writer = @import("./writer.zig");
pub const Iter = @import("./iterator.zig");
pub const PathSpan = Iter.PathSpan;

/// UnorderedWriter accumulates a filesystem tree like Writer, but accepts
/// entries in any order: entries are buffered in memory (a btree) and
/// encoded in strictly increasing key order on flush.
pub const UnorderedWriter = @import("./unord_writer.zig");

// Port consolidates all operations that read from or write to the real POSIX
// filesystem (importPath, importStream, materialize). The individual symbols
// are re-exported below.
const porting = @import("./porting.zig");
pub const importStream = porting.importStream;
pub const importPath = porting.importPath;
pub const materialize = porting.materialize;

/// Importer imports host files/directories into the store with a reusable
/// per-path extent cache. importPath above is its one-shot form; importPath
/// is also the method to use on an Importer for importing one file or
/// directory tree.
pub const Importer = porting.Importer;

/// filter applies a predicate over all the entries in the filesystem, producing a new Root in dst.
pub fn filter(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, root: Root, pred: *const FilterFn) !Root {
    var it = try Iter.init(io, alloc, s.ro(), root, .{});
    defer it.deinit();
    var w = Writer.init(alloc, s.wo());
    defer w.deinit();
    while (try it.next(io)) |entry| {
        if (!pred(entry)) continue;
        try w.push(io, entry);
    }
    return w.flush(io);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("wantfs_test.zig");
    _ = @import("writer_test.zig");
}
