const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const zmyc = @import("zigcelium");
const Span = @import("misc").Span;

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
pub const PathBuf = struct {
    buf: [MAX_PATH_LEN]u8 = undefined,
    len: u16 = 0,

    pub fn path(self: *const PathBuf) Path {
        return self.buf[0..self.len];
    }

    pub fn set(self: *PathBuf, x: Path) void {
        std.mem.copyForwards(u8, self.buf[0..x.len], x);
        self.len = @intCast(x.len);
    }

    pub fn applyOne(self: *PathBuf, backup: u16, append_: []const u8) !void {
        if (backup > self.len) return error.BackupUnderflow;
        const keep = self.len - backup;
        const len = keep + append_.len;
        if (len > MAX_PATH_LEN) return error.PathTooLong;
        self.len = keep;
        self.append(append_);
    }

    fn append(self: *PathBuf, x: []const u8) void {
        @memcpy(self.buf[self.len..][0..x.len], x);
        self.len += @intCast(x.len);
    }
};

pub const KeyBuf = struct {
    path: PathBuf = .{},
    end_at: u64 = 0,

    pub fn apply(self: *KeyBuf, dks: []const DeltaKey) !void {
        for (dks) |dk| {
            try self.applyOne(dk);
        }
    }

    pub fn applyOne(self: *KeyBuf, dk: DeltaKey) !void {
        try self.path.applyOne(dk.backup, dk.append);
        self.end_at = if (dk.end_at_delta == END_AT_RESET)
            0
        else
            std.math.add(u64, self.end_at, dk.end_at_delta) catch return error.EndAtOverflow;
    }

    pub fn key(self: *KeyBuf) Key {
        return .{ .path = self.path.path(), .end_at = self.end_at };
    }

    /// keyAlloc returns the key with an owned copy of its path.
    pub fn keyAlloc(self: *const KeyBuf, alloc: std.mem.Allocator) !Key {
        return .{ .path = try alloc.dupe(u8, self.path.path()), .end_at = self.end_at };
    }

    pub fn set(self: *KeyBuf, x: Key) void {
        self.path.set(x.path);
        self.end_at = x.end_at;
    }
};

// END_AT_RESET is the sentinel end_at_delta value. A real end_at delta is a
// byte range within the filesystem, so it can never reach the top of the u64
// range; this value marks "end_at resets to zero" (a new path begins).
pub const END_AT_RESET: u64 = std.math.maxInt(u64);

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
    pub fn delta(self: Key, prev: Key) DeltaKey {
        std.debug.assert(self.path.len <= MAX_PATH_LEN);
        std.debug.assert(prev.path.len <= MAX_PATH_LEN);
        const common_len = commonPrefixLen(prev.path, self.path);
        const end_at_delta: u64 = if (self.end_at < prev.end_at)
            END_AT_RESET
        else
            self.end_at - prev.end_at;
        return .{
            .append = self.path[common_len..],
            .backup = @intCast(prev.path.len - common_len),
            .end_at_delta = end_at_delta,
        };
    }

    /// apply applies a slice of deltas left to right to self, and returns the
    /// result with an owned path.
    pub fn apply(self: Key, alloc: std.mem.Allocator, ds: []const DeltaKey) !Key {
        var k: KeyBuf = .{};
        k.set(self);
        try k.apply(ds);
        return k.keyAlloc(alloc);
    }

    /// applyOne applies a single delta to self, returning an owned key.
    pub fn applyOne(self: Key, alloc: std.mem.Allocator, d: DeltaKey) !Key {
        var k: KeyBuf = .{};
        k.set(self);
        try k.applyOne(d);
        return k.keyAlloc(alloc);
    }
};

pub const Value = union(enum) {
    info: Info,
    extent: Extent,
};

pub const Info = struct {
    mode: u32,
};

pub const Extent = struct {
    ref: stores.CID,
    len: u32,
};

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
};

fn commonPrefixLen(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[i] == b[i]) : (i += 1) {}
    return i;
}

/// DeltaKey is the delta-encoded representation used on the wire.
pub const DeltaKey = struct {
    // backup is the number of bytes to remove.
    backup: u16,
    // append is the new bytes to append to the path.
    append: []const u8,
    // end_at_delta is added to the previous end_at. It is u64 because an
    // index's first/last key spans a whole subtree, which can cover more
    // than u32 bytes of file data; entry wire keys still narrow it to u32.
    end_at_delta: u64,
};

/// Index points to data in the store, and has aggregated information.
pub const Index = struct {
    ref: stores.CID,
    imm_count: u32,
    cumm_count: u64,

    /// first key in this subtree
    first: DeltaKey,
    /// last key in this subtree expressed as a delta off of first.
    last: DeltaKey,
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
                    try writer.print("{s} end_at={d} extent ref=@{d} len={d}\n", .{ entry.key.path, entry.key.end_at, extent.ref, extent.len });
                },
            }
        }
    }
};

/// ref_opaque is the set of wantfs types whose wire form is an opaque ref:
/// the host keeps the structural encoding private behind the ref, and spore
/// only passes the 256-bit content address around.
pub const ref_opaque: []const type = &.{Segment};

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

pub const Segment = @import("Segment.zig");

/// MSegment is the mycelium wire type of a Segment: an opaque content-
/// addressed ref. It is the fs Proc's out type on the wire and, through
/// models.MyFS, the spore build.FS.
pub const MSegment = (zmyc.Marshaller{ .marshalRefOpaque = ref_opaque }).typeOfMarshal(Segment);

/// AssembleEnt is one entry for `Segment.assemble`: a name and the
/// single-file Segment placed at it.
pub const AssembleEnt = struct {
    name: Path,
    file: Segment,
};

// Root is the root of the filesystem: a Segment whose first key is always the
// empty path.
pub const Root = struct {
    index: Index,
    depth: u8,

    pub const first: Key = .{ .path = "", .end_at = 0 };

    /// segment returns a segment with equivalent content to the Root.
    pub fn segment(self: Root) Segment {
        return .init(first, self.index, self.depth);
    }
};

/// lessAssembleEnt orders entries by name, the order the merged entries
/// require after each file is mounted at its name (see comparePaths).
fn lessAssembleEnt(_: void, a: AssembleEnt, b: AssembleEnt) bool {
    return comparePaths(a.name, b.name) == .lt;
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

/// File is an open file on a segment: the metadata needed to serve range
/// reads without materializing the whole file. It is `readFileAlloc` made
/// lazy, for a host that serves a file's bytes a window at a time. `scratch`
/// holds an extent prefix when a read begins partway into a blob, because the
/// store reads a blob from its start; it is reused across reads.
pub const File = struct {
    agg: FileAgg,
    /// cache holds the bytes of the extent named by `cache_index`. The store
    /// reads a blob only from its start, so a partial read of an extent goes
    /// through this buffer; caching one extent at a time makes a sequential
    /// walk read each blob once.
    cache: []u8 = &.{},
    cache_index: ?usize = null,

    /// open resolves `path` in `seg` and collects its extents. It reads no
    /// file data.
    pub fn open(io: std.Io, a: std.mem.Allocator, ro: stores.RO, seg: Segment, path: []const u8) !File {
        return .{ .agg = try FileAgg.init(io, a, ro, seg, path) };
    }

    /// fromExtents builds a File from an info mode and an extent list without
    /// re-walking the segment. The returned file owns its extents.
    pub fn fromExtents(a: std.mem.Allocator, file_mode: u32, ext_list: []const Extent) !File {
        var ext: std.ArrayListUnmanaged(Extent) = .empty;
        errdefer ext.deinit(a);
        try ext.appendSlice(a, ext_list);
        var total_size: usize = 0;
        for (ext_list) |e| total_size += e.len;
        return .{ .agg = .{ .info = .{ .mode = file_mode }, .extents = ext, .size = total_size } };
    }

    /// clone makes a shallow metadata copy with a fresh extent list and no
    /// data cache. The clone owns its extents and is closed like any File.
    pub fn clone(self: *const File, a: std.mem.Allocator) !File {
        var ext: std.ArrayListUnmanaged(Extent) = .empty;
        errdefer ext.deinit(a);
        try ext.appendSlice(a, self.agg.extents.items);
        return .{ .agg = .{ .info = self.agg.info, .extents = ext, .size = self.agg.size } };
    }

    /// close frees the extent list and cache buffer. The segment is owned by
    /// the caller.
    pub fn close(self: *File, a: std.mem.Allocator) void {
        self.agg.deinit(a);
        if (self.cache.len != 0) a.free(self.cache);
    }

    /// size is the file's length in bytes.
    pub fn size(self: *const File) u64 {
        return @intCast(self.agg.size);
    }

    /// extents exposes the file's content extents in order.
    pub fn extents(self: *const File) []const Extent {
        return self.agg.extents.items;
    }

    /// mode is the file's mode from its info entry.
    pub fn mode(self: *const File) u32 {
        return self.agg.info.mode;
    }

    /// read copies at most `buf.len` bytes starting at `offset` into `buf` and
    /// returns how many it copied (0 at EOF). It reads only the extents that
    /// overlap the requested range.
    pub fn read(self: *File, io: std.Io, a: std.mem.Allocator, ro: stores.RO, offset: u64, buf: []u8) !usize {
        if (buf.len == 0) return 0;
        var base: u64 = 0;
        var out: usize = 0;
        for (self.agg.extents.items, 0..) |ext, i| {
            const ext_start = base;
            const ext_end = base + ext.len;
            base = ext_end;
            // `pos` advances with the bytes already copied; a later extent
            // starts where this one ended.
            const pos = offset + out;
            if (ext_end <= pos) continue;
            const skip: usize = if (pos > ext_start) @intCast(pos - ext_start) else 0;
            const avail = ext_end - @max(pos, ext_start);
            const take: usize = @intCast(@min(@as(u64, buf.len - out), avail));
            if (take == 0) continue;
            if (self.cache_index == null or self.cache_index.? != i) {
                if (self.cache.len < ext.len) {
                    if (self.cache.len != 0) a.free(self.cache);
                    self.cache = try a.alloc(u8, ext.len);
                }
                const n = try ro.get(io, ext.ref, self.cache[0..ext.len]);
                if (n != ext.len) return error.InvalidLoadSize;
                self.cache_index = i;
            }
            @memcpy(buf[out .. out + take], self.cache[skip .. skip + take]);
            out += take;
            if (out == buf.len) break;
        }
        return out;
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
        const got = try ro.get(io, ext.ref, out[off .. off + ext.len]);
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

/// filter applies a predicate over all the entries in the segment, producing a
/// new Segment in dst. The returned Segment's paths are allocated from `alloc`;
/// the caller owns it and frees it with `Segment.deinit(alloc)`.
pub fn filter(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, seg: Segment, pred: *const FilterFn) !Segment {
    var it = try Iter.init(io, alloc, s.ro(), seg, .{});
    defer it.deinit();
    var w = try Writer.init(alloc, s.wo());
    defer w.deinit();
    while (try it.next(io)) |entry| {
        if (!pred(entry)) continue;
        try w.push(io, entry);
    }
    return (try w.flush(io)).clone(alloc);
}

/// merge merges a stack of segments, with later segments taking precedence:
/// an entry from a later segment replaces an earlier entry under the same
/// key. The merge is a streaming k-way merge over the segments' iterators, so
/// entries are written once, in order, without buffering the whole result or
/// sorting it. One input transfers directly (the caller then owns that input);
/// zero or two-or-more inputs return a new Segment whose paths are allocated
/// from `a`, which the caller frees with `Segment.deinit(a)`.
pub fn merge(io: std.Io, a: std.mem.Allocator, s: stores.RW, segs: []const Segment) !Segment {
    // Merging nothing is the empty tree; merging one segment is that segment
    // (a later segment can only replace an earlier one, and there is none).
    if (segs.len == 0) {
        var w = try Writer.init(a, s.wo());
        defer w.deinit();
        return (try w.flush(io)).clone(a);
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

    var w = try Writer.init(a, s.wo());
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
        var win_buf: KeyBuf = .{};
        win_buf.set(win.key);
        const win_key = win_buf.key();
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
    return (try w.flush(io)).clone(a);
}

/// mergeOD merges ordered, disjoint segments. The returned Segment's paths are
/// allocated from `a`; the caller owns it and frees it with `Segment.deinit(a)`.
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

    var w = try Writer.init(a, s.wo());
    defer w.deinit();
    for (segs) |seg| {
        var it = try Iter.init(io, a, s.ro(), seg, .{});
        defer it.deinit();
        try w.copyAll(io, &it);
    }
    return (try w.flush(io)).clone(a);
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
