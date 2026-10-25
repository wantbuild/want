const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const zmyc = @import("zigcelium");
const Span = @import("span.zig").Span;

const gitport = @import("gitport.zig");
pub const GitImporter = gitport.Importer;

// MAX_PATH_LEN
pub const MAX_PATH_LEN = 4096;

// PathSize is used to store the number of bytes in a path.
pub const PathSize = u16;

pub const Path = []const u8;

/// comparePaths orders stored entry paths by ascending byte order. This is
/// the wire format's entry order — each entry's delta is encoded against the
/// previous entry's path — so every writer, sorter, and scan must use it
/// rather than ad-hoc comparisons.
///
/// It also gives a tree its useful shape. A directory is stored with a
/// trailing slash ("dir/"), which sorts immediately before its children
/// ("dir/x") because '/' orders after the characters a sibling extension can
/// use before it (e.g. "dir.want"). A sibling that only extends a directory's
/// name therefore sorts *before* the directory entry, and the directory's
/// own entry and all of its descendants form a contiguous run.
pub fn comparePaths(a: Path, b: Path) std.math.Order {
    return std.mem.order(u8, a, b);
}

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
        const c1 = comparePaths(a.path, b.path);
        if (c1 != .eq) return c1;
        const c2 = std.math.order(a.end_at, b.end_at);
        if (c2 != .eq) return c2;
        return .eq;
    }

    /// delta encodes this key relative to `prev`, so applying the result to
    /// `prev` reconstructs this key. A path whose end_at drops below `prev`'s
    /// begins a new end_at chain, encoded as END_AT_RESET.
    pub fn delta(self: Key, prev: Key) WireKey {
        std.debug.assert(self.path.len <= MAX_PATH_LEN);
        std.debug.assert(prev.path.len <= MAX_PATH_LEN);
        const common_len = commonPrefixLen(prev.path, self.path);
        const end_at_delta: u32 = if (self.end_at < prev.end_at)
            END_AT_RESET
        else
            @intCast(self.end_at - prev.end_at);
        return .{
            .append = self.path[common_len..],
            .backup = @intCast(prev.path.len - common_len),
            .padding = 0,
            .end_at_delta = end_at_delta,
        };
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
        return .{ .key = self.key.delta(prev), .value = self.value };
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
    // first is the full key of the first entry (backup 0, absolute end_at).
    // The entries' deltas are rooted at it: entries[0] is a zero delta and
    // each later entry is a delta from the previous one.
    first: WireKey,
    // last is the delta key from first to the last entry's key.
    last: WireKey,

    item_count: u64,
    byte_count: u64,
};

pub const MIndex = zmyc.assertType(packed struct {
    entries: myc.List(zmyc.typeOfMarshal(MEntry)),
    // first is the full key of the first entry (backup 0, absolute end_at).
    // The entries' deltas are rooted at it: entries[0] is a zero delta and
    // each later entry is a delta from the previous one.
    first: MKey,
    // last is the delta key from first to the last entry's key.
    last: MKey,
    item_count: u64,
    byte_count: u64,
});

/// marshalIndex encodes an index into the store and returns it as an opaque
/// ref. The annotated MIndex is the host-private form behind the ref; spore
/// only ever sees `Ref(Opaque)`.
fn marshalIndex(io: std.Io, wo: stores.WO, idx: MIndex) !myc.Ref(myc.Opaque) {
    const MT = zmyc.typeOfMarshal(MIndex);
    const inner = try zmyc.marshal(MIndex, io, wo, idx);
    return (try myc.post(MT, io, wo, inner)).castOpaque();
}

/// syncIndex copies an index and every blob it references from `src` into
/// `dst`, posting the annotated MIndex (the blob an opaque ref points at)
/// along the way. `myceliumMarshal` only has a write store, so this is the
/// explicit copy path behind a type's `myceliumSync`.
fn syncIndex(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, idx: MIndex) !void {
    var tmp = stores.Mem.init(alloc);
    defer tmp.deinit();
    const MT = zmyc.typeOfMarshal(MIndex);
    const inner = try zmyc.marshal(MIndex, io, tmp.wo(), idx);
    const chain = [_]stores.RO{ src, tmp.ro() };
    try myc.sync(MT, io, alloc, stores.unionRO(&chain[0..]), dst, inner);
    // Distinct.sync only copies the base value and the mark, not the Distinct
    // blob itself; post the MIndex so the opaque ref cid exists in dst.
    _ = try myc.post(MT, io, dst, inner);
}

/// ref_opaque is the set of wantfs types whose wire form is an opaque ref:
/// the host keeps the structural encoding private behind the ref, and spore
/// only passes the 256-bit content address around.
pub const ref_opaque: []const type = &.{ Segment, Root };

/// MSegment is the mycelium type for a Segment: an opaque content-addressed
/// ref. It is the fs Proc's out type on the wire and, through models.MyFS,
/// the spore build.FS.
pub const MSegment = (zmyc.Marshaller{ .marshalRefOpaque = ref_opaque }).typeOfMarshal(Segment);

pub const FilterFn = fn (ent: Entry) bool;

/// KeySpan is the key range that an index covers, ordered by Key.compare.
pub const KeySpan = Span(Key, Key.compare);

/// freeSpan releases the path buffers that `Segment.spanAlloc` allocated for
/// `span`'s `.include` bounds. Passing any other span is a no-op.
pub fn freeSpan(a: std.mem.Allocator, span: KeySpan) void {
    switch (span.beg) {
        .include => |key| a.free(key.path),
        .exclude, .none => {},
    }
    switch (span.end) {
        .include => |key| a.free(key.path),
        .exclude, .none => {},
    }
}

/// AssembleEnt is one entry for `Segment.assemble`: a name and the
/// single-file Segment placed at it.
pub const AssembleEnt = struct {
    name: Path,
    file: Segment,
};

// Root is the root of the filesystem: a Segment whose first key is always the
// empty path.
pub const Root = struct {
    entries: myc.List(zmyc.typeOfMarshal(MEntry)),
    item_count: u64,
    byte_count: u64,

    pub const marshaller: zmyc.Marshaller = .{ .marshalRefOpaque = ref_opaque };

    /// rootIndex builds the encoded index for this root. A Root is a Segment
    /// whose first and last keys are the empty key.
    fn rootIndex(r: Root, io: std.Io, wo: stores.WO) !MIndex {
        const empty = try zmyc.marshal([]const u8, io, wo, "");
        const empty_key = MKey{ .append = empty, .backup = 0, .padding = 0, .end_at_delta = 0 };
        return .{
            .entries = r.entries,
            .first = empty_key,
            .last = empty_key,
            .item_count = r.item_count,
            .byte_count = r.byte_count,
        };
    }

    /// segment converts this root into a Segment for manipulation. A Root's
    /// first key is empty by definition; its last key is not recorded here
    /// yet, so it is left empty.
    pub fn segment(r: Root, io: std.Io, wo: stores.WO) !Segment {
        return .{ .idx = try r.rootIndex(io, wo) };
    }

    /// myceliumMarshal encodes this root and returns it as an opaque ref.
    pub fn myceliumMarshal(r: Root, io: std.Io, wo: stores.WO) !myc.Ref(myc.Opaque) {
        return marshalIndex(io, wo, try r.rootIndex(io, wo));
    }

    /// myceliumUnmarshal reverses myceliumMarshal.
    pub fn myceliumUnmarshal(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, ref: myc.Ref(myc.Opaque)) !Root {
        const seg = try Segment.myceliumUnmarshal(io, alloc, ro, ref);
        return .{
            .entries = seg.idx.entries,
            .item_count = seg.idx.item_count,
            .byte_count = seg.idx.byte_count,
        };
    }

    /// myceliumSync copies this root's encoded index and every blob it
    /// references from `src` into `dst`.
    pub fn myceliumSync(r: Root, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) !void {
        var tmp = stores.Mem.init(alloc);
        defer tmp.deinit();
        const idx = try r.rootIndex(io, tmp.wo());
        const MT = zmyc.typeOfMarshal(MIndex);
        const inner = try zmyc.marshal(MIndex, io, tmp.wo(), idx);
        const chain = [_]stores.RO{ src, tmp.ro() };
        try myc.sync(MT, io, alloc, stores.unionRO(&chain[0..]), dst, inner);
        // Distinct.sync does not post the Distinct blob itself; do it so the
        // opaque ref cid exists in dst.
        _ = try myc.post(MT, io, dst, inner);
    }
};

// A Segment is a contiguous region of the filesystem. Unlike a Root, its
// first key is not constrained to the empty path: it may begin at any key.
pub const Segment = packed struct {
    idx: MIndex,

    pub const marshaller: zmyc.Marshaller = .{ .marshalRefOpaque = ref_opaque };

    /// myceliumMarshal encodes this segment's index and returns it as an
    /// opaque ref. The annotated MIndex stays host-private behind the ref.
    pub fn myceliumMarshal(seg: Segment, io: std.Io, wo: stores.WO) !myc.Ref(myc.Opaque) {
        return marshalIndex(io, wo, seg.idx);
    }

    /// myceliumUnmarshal reverses myceliumMarshal.
    pub fn myceliumUnmarshal(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, ref: myc.Ref(myc.Opaque)) !Segment {
        const MT = zmyc.typeOfMarshal(MIndex);
        const inner = try myc.load(MT, io, ro, ref.cast(MT));
        return .{ .idx = try zmyc.unmarshal(MIndex, alloc, io, ro, inner) };
    }

    /// myceliumSync copies this segment's encoded index and every blob it
    /// references from `src` into `dst`.
    pub fn myceliumSync(seg: Segment, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) !void {
        return syncIndex(io, alloc, src, dst, seg.idx);
    }

    // asRoot attempts to convert this segment into a root. Not every segment
    // can be converted: the segment must start at the empty path.
    pub fn asRoot(seg: Segment) !Root {
        const f = seg.idx.first;
        if (f.append.len != 0 or f.backup != 0 or f.end_at_delta != 0) return error.SegmentNotRoot;
        return .{
            .entries = seg.idx.entries,
            .item_count = seg.idx.item_count,
            .byte_count = seg.idx.byte_count,
        };
    }

    pub fn first(seg: Segment) MKey {
        return seg.idx.first;
    }

    /// spanAlloc returns the key range this segment covers, from its first key
    /// (`idx.first`, a full key) through the last key (`idx.first` with
    /// `idx.last` applied as a delta). The two decoded paths are allocated
    /// with `a` and borrowed by the returned span; the caller owns them and
    /// must release them with `freeSpan`.
    pub fn spanAlloc(seg: Segment, io: std.Io, a: std.mem.Allocator, ro: stores.RO) !KeySpan {
        const first_mkey = seg.idx.first;
        const last_mkey = seg.idx.last;

        // first is a full key: its append is the entire path and its
        // end_at_delta is the absolute end_at.
        if (first_mkey.backup != 0) return error.InvalidWireBackup;
        const first_len: usize = first_mkey.append.len;
        if (first_len > MAX_PATH_LEN) return error.PathTooLong;
        const first_path = try a.alloc(u8, first_len);
        errdefer a.free(first_path);
        if (first_len > 0) {
            const n: usize = try ro.get(io, first_mkey.append.ref.cid, first_path);
            if (n != first_len) return error.InvalidLoadSize;
        }
        const first_end: u64 = if (first_mkey.end_at_delta == END_AT_RESET) 0 else first_mkey.end_at_delta;
        const first_key = Key{ .path = first_path, .end_at = first_end };

        // last is a delta from first.
        const backup: usize = last_mkey.backup;
        if (backup > first_len) return error.InvalidWireBackup;
        const keep = first_len - backup;
        const append_len: usize = last_mkey.append.len;
        const last_len = keep + append_len;
        if (last_len > MAX_PATH_LEN) return error.PathTooLong;
        const last_path = try a.alloc(u8, last_len);
        errdefer a.free(last_path);
        @memcpy(last_path[0..keep], first_path[0..keep]);
        if (append_len > 0) {
            const n: usize = try ro.get(io, last_mkey.append.ref.cid, last_path[keep..last_len]);
            if (n != append_len) return error.InvalidLoadSize;
        }
        const last_end: u64 = if (last_mkey.end_at_delta == END_AT_RESET)
            0
        else
            first_end + @as(u64, last_mkey.end_at_delta);
        const last_key = Key{ .path = last_path, .end_at = last_end };

        return .{
            .beg = .{ .include = first_key },
            .end = .{ .include = last_key },
        };
    }

    /// addPrefix prepends `prefix` to every path in the segment, in O(1) time
    /// in the number of entries: only `first` changes. The deltas between
    /// consecutive entries are unchanged because every path grows by the same
    /// prefix, so the common prefixes, backups, and append suffixes all stay
    /// the same; `last`, the counts, and `entries` are carried over verbatim.
    pub fn addPrefix(seg: Segment, io: std.Io, ro: stores.RO, wo: stores.WO, prefix: Path) !Segment {
        const first_mkey = seg.idx.first;
        if (first_mkey.backup != 0) return error.InvalidWireBackup;
        const first_len: usize = first_mkey.append.len;
        if (first_len > MAX_PATH_LEN) return error.PathTooLong;

        var first_buf: [MAX_PATH_LEN]u8 = undefined;
        if (first_len > 0) {
            const n: usize = try ro.get(io, first_mkey.append.ref.cid, first_buf[0..first_len]);
            if (n != first_len) return error.InvalidLoadSize;
        }

        const new_len = prefix.len + first_len;
        if (new_len > MAX_PATH_LEN) return error.PathTooLong;
        var new_buf: [MAX_PATH_LEN]u8 = undefined;
        @memcpy(new_buf[0..prefix.len], prefix);
        @memcpy(new_buf[prefix.len..new_len], first_buf[0..first_len]);

        const append = try zmyc.marshal([]const u8, io, wo, new_buf[0..new_len]);
        return .{
            .idx = .{
                .entries = seg.idx.entries,
                .first = .{ .append = append, .backup = 0, .padding = 0, .end_at_delta = first_mkey.end_at_delta },
                .last = seg.idx.last,
                .item_count = seg.idx.item_count,
                .byte_count = seg.idx.byte_count,
            },
        };
    }

    /// removePrefix strips `prefix` from every path in the segment, in O(1)
    /// time in the number of entries: only `first` changes. The prefix must be
    /// present on every path. Entries are sorted, so their paths form a
    /// contiguous byte range; it therefore suffices to check that both the
    /// first key and the last key begin with `prefix`. `last`, the counts, and
    /// `entries` are carried over verbatim.
    pub fn removePrefix(seg: Segment, io: std.Io, ro: stores.RO, wo: stores.WO, prefix: Path) !Segment {
        const first_mkey = seg.idx.first;
        if (first_mkey.backup != 0) return error.InvalidWireBackup;
        const first_len: usize = first_mkey.append.len;
        if (first_len > MAX_PATH_LEN) return error.PathTooLong;

        var first_buf: [MAX_PATH_LEN]u8 = undefined;
        if (first_len > 0) {
            const n: usize = try ro.get(io, first_mkey.append.ref.cid, first_buf[0..first_len]);
            if (n != first_len) return error.InvalidLoadSize;
        }
        if (!std.mem.startsWith(u8, first_buf[0..first_len], prefix)) return error.PrefixNotFound;

        // Decode the last key and confirm it also carries the prefix. With
        // first and last both prefixed, every entry between them is too.
        const last_mkey = seg.idx.last;
        const backup: usize = last_mkey.backup;
        if (backup > first_len) return error.InvalidWireBackup;
        const keep = first_len - backup;
        const append_len: usize = last_mkey.append.len;
        const last_len = keep + append_len;
        if (last_len > MAX_PATH_LEN) return error.PathTooLong;
        var last_buf: [MAX_PATH_LEN]u8 = undefined;
        @memcpy(last_buf[0..keep], first_buf[0..keep]);
        if (append_len > 0) {
            const n: usize = try ro.get(io, last_mkey.append.ref.cid, last_buf[keep..last_len]);
            if (n != append_len) return error.InvalidLoadSize;
        }
        if (!std.mem.startsWith(u8, last_buf[0..last_len], prefix)) return error.PrefixNotFound;

        const append = try zmyc.marshal([]const u8, io, wo, first_buf[prefix.len..first_len]);
        return .{
            .idx = .{
                .entries = seg.idx.entries,
                .first = .{ .append = append, .backup = 0, .padding = 0, .end_at_delta = first_mkey.end_at_delta },
                .last = seg.idx.last,
                .item_count = seg.idx.item_count,
                .byte_count = seg.idx.byte_count,
            },
        };
    }

    /// filter applies a predicate over all the entries in the segment, producing a new Segment in dst.
    pub fn filter(seg: Segment, io: std.Io, alloc: std.mem.Allocator, s: stores.RW, pred: *const FilterFn) !Segment {
        var it = try Iter.init(io, alloc, s.ro(), seg, .{});
        defer it.deinit();
        var w = Writer.init(alloc, s.wo());
        defer w.deinit();
        while (try it.next(io)) |entry| {
            if (!pred(entry)) continue;
            try w.push(io, entry);
        }
        return w.flush(io);
    }

    /// pick re-roots the subtree at `path` within `seg`, producing a new
    /// Segment that manipulates only the root metadata of the source tree.
    ///
    /// When the whole segment lies under `path/` — the re-root-a-distribution
    /// case — this is a pure prefix removal, done in O(1): only `first`
    /// changes. Otherwise the kept run is extracted and re-encoded: the
    /// target's own entry (a file's info entry and its extents, or a
    /// directory's own entry) followed by its children (paths under `path/`).
    /// Directories are stored with a trailing slash, so the kept entries form
    /// a contiguous run: a sibling that merely extends the target's name
    /// ("usr.txt" beside target "usr") sorts before the directory entry
    /// because '/' orders after '.', and the scan skips such entries while
    /// searching (see comparePaths).
    ///
    /// The delta encoding makes this cheap: within the run every entry's delta
    /// survives the prefix strip unchanged — stripping a common prefix from
    /// consecutive paths alters neither the append suffix nor the backup count
    /// (both are relative to the previous path, which shrinks by the same
    /// prefix). Only the run's first entry is re-encoded; every other entry is
    /// copied verbatim, sharing its append blob by reference —
    /// content-addressed, already in the store, nothing re-read or re-posted.
    /// The scan to locate the run walks the delta chain (one small blob read
    /// per entry into reused buffers, no allocations).
    pub fn pick(seg: Segment, io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, path: []const u8) !Segment {
        const target = std.mem.trim(u8, path, "/");
        if (target.len == 0) {
            // Picking the root: the tree already is the result.
            return seg;
        }

        // O(1) fast path: when every entry lies under `target/`, the whole
        // segment is the subtree, so re-rooting is a pure prefix removal.
        // removePrefix already verifies coverage against the index's first and
        // last keys (two small blob reads) and strips only `first`, so a
        // covering pick touches no entries.
        if (target.len + 1 <= MAX_PATH_LEN) {
            var prefix_buf: [MAX_PATH_LEN]u8 = undefined;
            const subtree_prefix = prefix_buf[0 .. target.len + 1];
            @memcpy(subtree_prefix[0..target.len], target);
            subtree_prefix[target.len] = '/';
            const stripped = seg.removePrefix(io, ro, wo, subtree_prefix) catch |err| switch (err) {
                // Not a whole-segment prefix (the subtree is partial): fall
                // through to the range scan.
                error.PrefixNotFound => null,
                else => return err,
            };
            if (stripped) |s| return s;
        }

        // Decode the wire entries once. The append deltas stay as store refs —
        // no blob reads happen here.
        const mentries = try zmyc.unmarshal([]MEntry, alloc, io, ro, seg.idx.entries);
        defer alloc.free(mentries);

        // Locate the kept run [k, m): the file's own entry (`target`) or the
        // directory's own entry (`target/`) and its children (`target/...`).
        // Paths are decoded with reused buffers; the only per-entry cost is
        // fetching the append blob. The running key is seeded from the index's
        // full first key, since the entries' deltas are rooted at it.
        const first_key = seg.idx.first;
        if (first_key.backup != 0) return error.InvalidWireBackup;
        var bufs: [2][MAX_PATH_LEN]u8 = undefined;
        var append_buf: [MAX_PATH_LEN]u8 = undefined;
        var cur: usize = 0;
        var prev_len: usize = first_key.append.len;
        if (prev_len > MAX_PATH_LEN) return error.PathTooLong;
        if (prev_len > 0) {
            const n: usize = try ro.get(io, first_key.append.ref.cid, bufs[0][0..prev_len]);
            if (n != prev_len) return error.InvalidLoadSize;
        }

        var k: ?usize = null;
        var m: usize = mentries.len;
        var byte_count: u64 = 0;
        // first_stripped is the run's first stripped path ("" for the target's
        // own entry) and last_stripped the last kept entry's; both feed the new
        // index's delta keys.
        var first_stripped: []const u8 = "";
        var last_stripped: []const u8 = "";

        defer {
            if (first_stripped.len > 0) alloc.free(first_stripped);
            if (last_stripped.len > 0) alloc.free(last_stripped);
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
            const is_target = std.mem.eql(u8, p, target);
            const in_run = is_target or
                (p.len > target.len and std.mem.startsWith(u8, p, target) and p[target.len] == '/');

            if (k == null) {
                if (in_run) {
                    k = i;
                    const stripped = if (is_target) "" else p[target.len + 1 ..];
                    first_stripped = try alloc.dupe(u8, stripped);
                    last_stripped = try alloc.dupe(u8, stripped);
                } else if (comparePaths(p, target) == .gt and !std.mem.startsWith(u8, p, target)) {
                    // Sorted entries (see comparePaths): past the target and
                    // not an extension of its name — the subtree does not exist
                    // in this tree. A sibling that extends the name ("usr.txt"
                    // beside "usr/") sorts before the directory entry, so it is
                    // skipped rather than read as past the subtree.
                    return error.FileNotFound;
                }
                continue;
            }

            switch (me.value) {
                .extent => |ext| byte_count += ext.len,
                .info => {},
            }

            if (!in_run) {
                m = i;
                break;
            }

            // This entry is inside the run and past its first entry: record
            // its stripped path as the run's last key so far.
            {
                const stripped = if (is_target) "" else p[target.len + 1 ..];
                if (last_stripped.len > 0) alloc.free(last_stripped);
                last_stripped = try alloc.dupe(u8, stripped);
            }
        }

        const start = k orelse return error.FileNotFound;
        const count = m - start;
        if (count == 0) return error.FileNotFound;

        // Build the new entries: the run's first entry is re-based on the new
        // index's first key; the rest are copied verbatim, sharing the append
        // blob refs. Their deltas survive the strip because every kept path
        // shares the stripped prefix.
        const new_entries = try alloc.alloc(MEntry, count);
        defer alloc.free(new_entries);
        const empty_str = try zmyc.marshal([]const u8, io, wo, "");
        new_entries[0] = .{
            .key = .{ .append = empty_str, .backup = 0, .padding = 0, .end_at_delta = 0 },
            .value = mentries[start].value,
        };
        if (count > 1) @memcpy(new_entries[1..], mentries[start + 1 .. m]);

        const entries_list = try zmyc.marshal([]MEntry, io, wo, new_entries);
        // The index's first key is the stripped first path with end_at 0.
        const first_mkey = MKey{
            .append = try zmyc.marshal([]const u8, io, wo, first_stripped),
            .backup = 0,
            .padding = 0,
            .end_at_delta = 0,
        };

        // Replay the new entries' end_at chain (rooted at the first key's
        // end_at 0) to get the last key's end_at, then encode the last key as
        // a delta from the first.
        var last_end_at: u64 = 0;
        for (new_entries) |ne| {
            last_end_at = if (ne.key.end_at_delta == END_AT_RESET)
                0
            else
                last_end_at + @as(u64, ne.key.end_at_delta);
        }
        const last_wire = (Key{ .path = last_stripped, .end_at = last_end_at }).delta(.{ .path = first_stripped, .end_at = 0 });
        const last_mkey = MKey{
            .append = try zmyc.marshal([]const u8, io, wo, last_wire.append),
            .backup = last_wire.backup,
            .padding = 0,
            .end_at_delta = last_wire.end_at_delta,
        };

        return Segment{
            .idx = .{
                .entries = entries_list,
                .first = first_mkey,
                .last = last_mkey,
                .item_count = @intCast(count),
                .byte_count = byte_count,
            },
        };
    }

    /// assemble mounts each entry's single-file `file` at its `name` and
    /// merges them into one Segment, in name order. Placing one file is just a
    /// prefix addition on that file (O(1), sharing its entries and extent
    /// references); placing several re-bases only each file's first key on the
    /// previous file's last key and copies the rest of the entries verbatim, so
    /// no file data and no per-entry append blobs are read or re-posted. The
    /// fast-path/merge decision lives here rather than in each caller.
    pub fn assemble(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, ents: []const AssembleEnt) !Segment {
        const sorted = try alloc.dupe(AssembleEnt, ents);
        defer alloc.free(sorted);
        std.mem.sort(AssembleEnt, sorted, {}, lessAssembleEnt);

        // The common case: one file is just its own prefix addition.
        if (sorted.len == 1) {
            const p = sorted[0];
            return p.file.addPrefix(io, ro, wo, p.name);
        }

        var out: std.ArrayList(MEntry) = .empty;
        defer out.deinit(alloc);

        var first_key = Key{ .path = "", .end_at = 0 };
        var first_mkey = try emptyMKey(io, wo);
        var prev_key = Key{ .path = "", .end_at = 0 };
        var have = false;
        var byte_count: u64 = 0;

        for (sorted) |p| {
            const placed = try p.file.addPrefix(io, ro, wo, p.name);
            byte_count += placed.idx.byte_count;

            const mentries = try zmyc.unmarshal([]MEntry, alloc, io, ro, placed.idx.entries);
            defer alloc.free(mentries);
            if (mentries.len == 0) continue;

            const first_end: u64 = if (placed.idx.first.end_at_delta == END_AT_RESET)
                0
            else
                placed.idx.first.end_at_delta;
            const name_key = Key{ .path = p.name, .end_at = first_end };

            // Replay the file's end_at chain to its last key.
            var end_at = first_end;
            for (mentries) |me| {
                end_at = if (me.key.end_at_delta == END_AT_RESET)
                    0
                else
                    end_at + @as(u64, me.key.end_at_delta);
            }
            const last_key = Key{ .path = p.name, .end_at = end_at };

            var e0 = mentries[0];
            if (have) {
                // Re-base this file's first entry on the previous file's last
                // key; its later entries stay relative to it.
                e0.key = try mkeyOf(name_key.delta(prev_key), io, wo);
            } else {
                // First file: its own full key, already encoded by addPrefix.
                first_mkey = placed.idx.first;
                first_key = name_key;
                have = true;
            }
            try out.append(alloc, e0);
            try out.appendSlice(alloc, mentries[1..]);
            prev_key = last_key;
        }

        const entries_list = try zmyc.marshal([]MEntry, io, wo, out.items);
        var last_mkey = try emptyMKey(io, wo);
        if (have) last_mkey = try mkeyOf(prev_key.delta(first_key), io, wo);

        return Segment{
            .idx = .{
                .entries = entries_list,
                .first = first_mkey,
                .last = last_mkey,
                .item_count = out.items.len,
                .byte_count = byte_count,
            },
        };
    }
};

/// lessAssembleEnt orders entries by name, the order the merged entries
/// require after each file is mounted at its name (see comparePaths).
fn lessAssembleEnt(_: void, a: AssembleEnt, b: AssembleEnt) bool {
    return comparePaths(a.name, b.name) == .lt;
}

/// emptyMKey is the wire key of an empty path, for an index with no entries.
fn emptyMKey(io: std.Io, wo: stores.WO) !MKey {
    return .{
        .append = try zmyc.marshal([]const u8, io, wo, ""),
        .backup = 0,
        .padding = 0,
        .end_at_delta = 0,
    };
}

/// mkeyOf posts a wire key's append bytes and returns its stored form.
fn mkeyOf(d: WireKey, io: std.Io, wo: stores.WO) !MKey {
    return .{
        .append = try zmyc.marshal([]const u8, io, wo, d.append),
        .backup = d.backup,
        .padding = 0,
        .end_at_delta = d.end_at_delta,
    };
}

/// FileAgg is an in-memory aggregate of file information, which is spread
/// across multiple entries in the on-disk format.
/// FileAgg is private and should not be exported, it is an implementation detail.
const FileAgg = struct {
    info: Info,
    extents: std.ArrayList(Extent) = .empty,
    size: usize = 0,

    pub fn init(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, seg: Segment, path: []const u8) !FileAgg {
        var it = try Iter.init(io, alloc, ro, seg, Iter.PathSpan.unit(path));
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
/// For a file at the segment root: the Segment must have been created by importPath (flat, depth 0).
/// TODO: move this to a method on Segment.
pub fn readFileAlloc(io: std.Io, a: std.mem.Allocator, ro: stores.RO, seg: Segment, path: []const u8) ![]u8 {
    var fileAgg = try FileAgg.init(io, a, ro, seg, path);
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
/// a Segment on flush. Files are added one at a time via `startFile` (which posts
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
pub const freeEntries = porting.freeEntries;

/// Importer imports host files/directories into the store with a reusable
/// per-path extent cache. importPath above is its one-shot form; importPath
/// is also the method to use on an Importer for importing one file or
/// directory tree.
pub const Importer = porting.Importer;

/// filter applies a predicate over all the entries in the segment, producing a new Segment in dst.
pub fn filter(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, seg: Segment, pred: *const FilterFn) !Segment {
    var it = try Iter.init(io, alloc, s.ro(), seg, .{});
    defer it.deinit();
    var w = Writer.init(alloc, s.wo());
    defer w.deinit();
    while (try it.next(io)) |entry| {
        if (!pred(entry)) continue;
        try w.push(io, entry);
    }
    return w.flush(io);
}

/// merge merges a stack of segments, with later segments taking precedence:
/// an entry from a later segment replaces an earlier entry under the same
/// key. The merge is a streaming k-way merge over the segments' iterators, so
/// entries are written once, in order, without buffering the whole result or
/// sorting it.
pub fn merge(io: std.Io, a: std.mem.Allocator, s: stores.RW, segs: []const Segment) !Segment {
    // Merging nothing is the empty tree; merging one segment is that segment
    // (a later segment can only replace an earlier one, and there is none).
    if (segs.len == 0) {
        var w = Writer.init(a, s.wo());
        defer w.deinit();
        return w.flush(io);
    }
    if (segs.len == 1) return segs[0];

    // Cur is one iterator's current entry. The path is copied out of the
    // iterator's reused buffer and owned here until the entry is consumed.
    const Cur = struct {
        key: Key,
        value: Value,
    };
    const clear = struct {
        fn clear(a2: std.mem.Allocator, c: *?Cur) void {
            if (c.*) |cc| a2.free(@constCast(cc.key.path));
            c.* = null;
        }
    }.clear;

    var iters = try a.alloc(Iter, segs.len);
    var inited: usize = 0;
    defer {
        for (iters[0..inited]) |*it| it.deinit();
        a.free(iters);
    }
    var cur = try a.alloc(?Cur, segs.len);
    defer {
        for (cur) |*c| clear(a, c);
        a.free(cur);
    }
    for (segs, 0..) |seg, i| {
        iters[i] = try Iter.init(io, a, s.ro(), seg, .{});
        inited = i + 1;
        cur[i] = null;
        if (try iters[i].next(io)) |ent| {
            cur[i] = .{
                .key = .{ .path = try a.dupe(u8, ent.key.path), .end_at = ent.key.end_at },
                .value = ent.value,
            };
        }
    }

    var w = Writer.init(a, s.wo());
    defer w.deinit();
    while (true) {
        // Pick the smallest current key; on a tie the later segment wins, so
        // update on equality while walking ascending.
        var best: ?usize = null;
        for (cur, 0..) |c, i| {
            const cc = c orelse continue;
            if (best == null or Key.compare(cc.key, cur[best.?].?.key) != .gt) best = i;
        }
        const win = cur[best orelse break] orelse break;
        // Copy the winning key's path out of the owned buffer before any of
        // the buffers are freed below; the comparisons that follow must not
        // read a path an earlier iteration cleared.
        var win_buf: PathBuf = undefined;
        const win_len = win.key.path.len;
        if (win_len > win_buf.len) return error.PathTooLong;
        @memcpy(win_buf[0..win_len], win.key.path);
        const win_key = Key{ .path = win_buf[0..win_len], .end_at = win.key.end_at };
        try w.push(io, .{ .key = win_key, .value = win.value });

        // Consume every entry with the winning key: the losers are replaced
        // and the winner is written. Advancing them all keeps later keys in
        // the running merge.
        for (cur, 0..) |*c, i| {
            const cc = c.* orelse continue;
            if (Key.compare(cc.key, win_key) != .eq) continue;
            clear(a, c);
            if (try iters[i].next(io)) |ent| {
                c.* = .{
                    .key = .{ .path = try a.dupe(u8, ent.key.path), .end_at = ent.key.end_at },
                    .value = ent.value,
                };
            }
        }
    }
    return w.flush(io);
}

/// mergeOD merges ordered, disjoint segments
pub fn mergeOD(io: std.Io, a: std.mem.Allocator, s: stores.RW, segs: []const Segment) !Segment {
    var spans = try a.alloc(KeySpan, segs.len);
    defer a.free(spans);
    var span_count: usize = 0;
    defer for (spans[0..span_count]) |span| freeSpan(a, span);
    for (segs, 0..) |seg, i| {
        spans[i] = try seg.spanAlloc(io, a, s.ro());
        span_count = i + 1;
    }
    // isSorted fails only when a span is before its predecessor; overlapping
    // spans pass here and are reported as NotDisjoint by the loop below.
    if (!std.sort.isSorted(KeySpan, spans, {}, spanLessThan)) return error.NotOrdered;
    if (spans.len > 1) {
        for (0..spans.len - 1) |i| {
            if (KeySpan.compare(spans[i], spans[i + 1]) == .eq) return error.NotDisjoint;
        }
    }

    var w = Writer.init(a, s.wo());
    defer w.deinit();
    for (segs) |seg| {
        var it = try Iter.init(io, a, s.ro(), seg, .{});
        defer it.deinit();
        try w.copyAll(io, &it);
    }
    return w.flush(io);
}

/// spanLessThan orders spans by KeySpan.compare for std.sort: `x` strictly
/// before `y`. Overlaps compare equal, so mergeOD's ordering check lets them
/// through and reports them as NotDisjoint instead.
fn spanLessThan(_: void, x: KeySpan, y: KeySpan) bool {
    return KeySpan.compare(x, y) == .lt;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("wantfs_test.zig");
    _ = @import("writer_test.zig");
}
