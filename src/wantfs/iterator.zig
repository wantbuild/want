const std = @import("std");
const stores = @import("stores");

const wantfs = @import("wantfs.zig");
const Entry = wantfs.Entry;
const Value = wantfs.Value;
const Key = wantfs.Key;
const Segment = wantfs.Segment;

const node = @import("node.zig");
const Span = @import("misc").Span;

/// MAX_LEVELS bounds the index tree height the iterator will descend.
const MAX_LEVELS = 16;

pub const PathSpan = Span(wantfs.Path, wantfs.comparePaths);

const This = @This();

/// Iter is a stateful, depth-first iterator over the entries of a
/// wantfs.Segment. It descends the index tree from the segment's root, reading
/// one node blob per level into an EntryReader (leaves) or IndexReader (index
/// levels), and yields one decoded Entry at a time. Each Entry's path is
/// decoded into a reader-owned buffer and remains valid only until the next
/// call to `next`; callers that need to retain a path must copy it out.
allocator: std.mem.Allocator,
ro: stores.RO,
span: PathSpan,
depth: u8,
/// readers[level] holds the node currently on the descent path at that level:
/// level 0 is always an EntryReader, the rest are IndexReaders.
readers: [MAX_LEVELS]Reader = undefined,
/// alive is a bitmask of which readers[level] hold a node (and so must be
/// deinitialized). It is a bitmask rather than a count because when a leaf is
/// exhausted its slot is dropped while the index levels above stay live.
alive: u32 = 0,
done: bool = false,
/// pending is an entry skipPrefix consumed but must return first.
pending: ?Entry = null,

const Reader = union(enum) {
    entry: EntryReader,
    index: IndexReader,
};

/// Child is one index entry's child: the node it references and that node's
/// full first key. `first` borrows the IndexReader's path buffer and is valid
/// only until the next call to IndexReader.next.
pub const Child = struct {
    ref: stores.CID,
    imm_count: u32,
    cumm_count: u64,
    first: Key,
    /// last is the child's full final key, used for the initial span seek.
    last: Key,
};

/// EntryReader decodes the entries of one Node0. The node's first key is
/// borrowed from the parent; every entry is a delta off it, so decoding an
/// entry never depends on the entry before it.
pub const EntryReader = struct {
    allocator: std.mem.Allocator,
    /// bytes owns the node blob; its length may exceed the node (readBlob
    /// rounds up), which Node0.init tolerates.
    bytes: []u8,
    node: node.Node0,
    first: Key,
    idx: u32 = 0,
    acc: ?node.Node0.OffsetAcc = null,
    path: wantfs.KeyBuf = .{},
    /// prev is the previously decoded key, the base for the next entry's delta.
    prev: wantfs.KeyBuf = .{},

    pub fn init(io: std.Io, a: std.mem.Allocator, ro: stores.RO, cid: stores.CID, first: Key) !EntryReader {
        const bytes = try readBlob(io, a, ro, cid);
        errdefer a.free(bytes);
        return .{
            .allocator = a,
            .bytes = bytes,
            .node = try node.Node0.init(bytes),
            .first = first,
        };
    }

    pub fn deinit(self: *EntryReader) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    /// next decodes the next entry, or null at the end of the node.
    pub fn next(self: *EntryReader) !?Entry {
        if (self.idx >= self.node.len()) return null;
        const first_entry = self.idx == 0;
        const got = try self.node.get(self.idx, self.acc);
        self.idx += 1;
        self.acc = got[2];

        const base = if (first_entry) self.first else self.prev.key();
        self.path.set(base);
        try self.path.applyOne(got[0]);
        self.prev.set(self.path.key());
        return .{
            .key = self.path.key(),
            .value = got[1],
        };
    }
};

/// IndexReader decodes the spans of one IndexNode. The node's first key is
/// borrowed from the parent; each span's first key is a delta off it.
pub const IndexReader = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    node: node.IndexNode,
    first: Key,
    idx: u32 = 0,
    acc: ?u32 = null,
    /// path is the current span's decoded first key (the returned Child.first).
    path: wantfs.KeyBuf = .{},
    /// last is the previous span's last key, the base for the next span's first.
    last: wantfs.KeyBuf = .{},

    pub fn init(io: std.Io, a: std.mem.Allocator, ro: stores.RO, cid: stores.CID, first: Key) !IndexReader {
        const bytes = try readBlob(io, a, ro, cid);
        errdefer a.free(bytes);
        return .{
            .allocator = a,
            .bytes = bytes,
            .node = try node.IndexNode.init(bytes),
            .first = first,
        };
    }

    pub fn deinit(self: *IndexReader) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    /// next decodes the next child, or null at the end of the node.
    pub fn next(self: *IndexReader) !?Child {
        if (self.idx >= self.node.len()) return null;
        const first_entry = self.idx == 0;
        const got = try self.node.get(self.idx, self.acc);
        self.idx += 1;
        self.acc = got[3];

        const wi = got[2];
        const base = if (first_entry) self.first else self.last.key();
        self.path.set(base);
        try self.path.applyOne(got[0]); // span first
        self.last.set(self.path.key());
        try self.last.applyOne(got[1]); // span last: base for the next span
        return .{
            .ref = @bitCast(wi.ref),
            .imm_count = wi.imm_count,
            .cumm_count = wi.cumm_count,
            .first = self.path.key(),
            .last = self.last.key(),
        };
    }
};

/// init constructs an Iter over `seg` reading from `ro`, primed for the first
/// entry. `seg.depth` selects the root node type: 0 is a leaf Node0, higher
/// values are IndexNodes. `seg.first_` roots every node's delta chain.
pub fn init(io: std.Io, allocator: std.mem.Allocator, ro: stores.RO, seg: Segment, span: PathSpan) !This {
    if (seg.depth >= MAX_LEVELS) return error.TreeTooDeep;
    var self = This{
        .allocator = allocator,
        .ro = ro,
        .span = span,
        .depth = seg.depth,
    };
    errdefer self.release();
    try self.makeReader(seg.depth, io, seg.index.ref, seg.first);
    if (seg.depth > 0) try self.seekInitial(io, seg.depth);
    return self;
}

/// seekInitial descends directly to the first leaf that can overlap the
/// requested span. Later advancement uses the ordinary sequential path.
fn seekInitial(self: *This, io: std.Io, top: u8) !void {
    while (try self.readers[top].index.next()) |child| {
        if (self.span.spanIsAfter(child.last.path)) continue;
        if (self.span.spanIsBefore(child.first.path)) break;
        var level = top;
        var current = child;
        const found = while (true) {
            try self.makeReader(level - 1, io, current.ref, current.first);
            level -= 1;
            if (level == 0) return;
            const next_child: ?Child = blk: {
                while (try self.readers[level].index.next()) |candidate| {
                    if (self.span.spanIsAfter(candidate.last.path)) continue;
                    if (self.span.spanIsBefore(candidate.first.path)) break :blk null;
                    break :blk candidate;
                }
                break :blk null;
            };
            if (next_child == null) break false;
            current = next_child.?;
        };
        if (found) return;
    }
    self.done = true;
    self.release();
}

/// deinit releases every live reader.
pub fn deinit(self: *This) void {
    self.release();
    self.* = undefined;
}

fn release(self: *This) void {
    var l: u8 = 0;
    while (l <= self.depth) : (l += 1) self.dropReader(l);
}

fn dropReader(self: *This, level: u8) void {
    const bit = @as(u32, 1) << @intCast(level);
    if (self.alive & bit == 0) return;
    if (level == 0) {
        self.readers[0].entry.deinit();
    } else {
        self.readers[level].index.deinit();
    }
    self.alive &= ~bit;
}

fn makeReader(self: *This, level: u8, io: std.Io, cid: stores.CID, first: Key) !void {
    if (level == 0) {
        self.readers[0] = .{ .entry = try EntryReader.init(io, self.allocator, self.ro, cid, first) };
    } else {
        self.readers[level] = .{ .index = try IndexReader.init(io, self.allocator, self.ro, cid, first) };
    }
    self.alive |= @as(u32, 1) << @intCast(level);
}

/// buildDown creates readers for levels `top-1 .. 0` by taking each new node's
/// first child in turn. It returns false if some index node has no children
/// (which the writer never emits).
fn buildDown(self: *This, io: std.Io, top: u8, child: Child) !bool {
    var level = top;
    var ref = child.ref;
    var first = child.first;
    while (true) {
        try self.makeReader(level - 1, io, ref, first);
        level -= 1;
        if (level == 0) return true;
        const next_child = (try self.readers[level].index.next()) orelse return false;
        ref = next_child.ref;
        first = next_child.first;
    }
}

/// advance moves to the next leaf. It advances the reader at `start`; if that
/// is exhausted it drops it and tries the level above, rebuilding the readers
/// below whichever level yields a child. Returns false when the whole tree is
/// exhausted.
fn advance(self: *This, io: std.Io, start: u8) !bool {
    var l: u8 = start;
    while (l <= self.depth) : (l += 1) {
        while (try self.readers[l].index.next()) |child| {
            if (try self.buildDown(io, l, child)) return true;
        }
        self.dropReader(l);
    }
    return false;
}

/// next returns the next entry in the iterator's span, or null when the
/// iteration is complete.
pub fn next(self: *This, io: std.Io) !?Entry {
    if (self.pending) |ent| {
        self.pending = null;
        return ent;
    }
    if (self.done) return null;

    while (true) {
        if (self.alive & 1 != 0) {
            if (try self.readers[0].entry.next()) |ent| {
                if (self.span.contains(ent.key.path)) return ent;
                // Paths are strictly increasing: a path past the span's end
                // means every remaining entry is out of span too.
                if (self.span.spanIsBefore(ent.key.path)) {
                    self.done = true;
                    self.release();
                    return null;
                }
                continue; // before the span's start; skip
            }
            self.dropReader(0);
        }
        if (!try self.advance(io, 1)) {
            self.done = true;
            return null;
        }
    }
}

/// skipPrefix advances past every entry whose path starts with `prefix`: the
/// next entry `next` returns has a path without that prefix (or the iteration
/// is complete). Matching is by bytes, not path components. An empty prefix
/// skips everything.
pub fn skipPrefix(self: *This, io: std.Io, prefix: []const u8) !void {
    while (try self.next(io)) |ent| {
        if (std.mem.startsWith(u8, ent.key.path, prefix)) continue;
        self.pending = ent;
        return;
    }
}

/// readBlob reads the blob at `cid` into a freshly allocated buffer. It retries
/// with a larger buffer when the store reports ShortBuffer; the returned slice
/// is the allocation, so its length may exceed the blob and Node0.init /
/// IndexNode.init tolerate trailing bytes.
fn readBlob(io: std.Io, a: std.mem.Allocator, ro: stores.RO, cid: stores.CID) ![]u8 {
    var cap: usize = 512;
    while (true) {
        const buf = try a.alloc(u8, cap);
        _ = ro.get(io, cid, buf) catch |err| switch (err) {
            error.ShortBuffer => {
                a.free(buf);
                if (cap >= stores.MAX_BLOB_SIZE) return error.NodeTooLarge;
                cap = @min(cap * 2, stores.MAX_BLOB_SIZE);
                continue;
            },
            else => {
                a.free(buf);
                return err;
            },
        };
        return buf;
    }
}
