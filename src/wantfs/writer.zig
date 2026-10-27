//! Writer accumulates a filesystem tree as a sequence of entries and produces
//! a Segment on flush. Entries are fed to a bottom-level EntryWriter, which
//! packs them into Node0 blocks; each flushed block feeds an IndexWriter, which
//! packs the blocks into IndexNode levels. Nothing is serialized through
//! mycelium: every node is posted as its own wire blob via the builder's
//! `vec()` slices (`stores.WO.postv`).
//!
//! The tree is closed on `flush`: the pending leaf is written, then every index
//! level is closed bottom-up. The last node flushed is the root, and the
//! Segment points at it (its `Index`, its full first key, and the root's
//! depth).
const This = @This();

const std = @import("std");
const stores = @import("stores");

const wantfs = @import("wantfs.zig");
const Entry = wantfs.Entry;
const Value = wantfs.Value;
const Key = wantfs.Key;
const Segment = wantfs.Segment;
const MAX_PATH_LEN = wantfs.MAX_PATH_LEN;
const END_AT_RESET = wantfs.END_AT_RESET;

const node = @import("node.zig");

const Index = wantfs.Index;
const IndexFn = fn (us: *anyopaque, io: std.Io, idx: *const Index, depth: u8) anyerror!void;

/// ENTRY_MAX_BYTES is the target serialized size of a bottom-level Node0.
/// EntryWriter flushes once the pending node grows past it.
pub const ENTRY_MAX_BYTES: u32 = 256 * 1024;
/// INDEX_MAX_BYTES is the target serialized size of an upper-level IndexNode.
pub const INDEX_MAX_BYTES: u32 = 16 * 1024;
/// NODE_HINT is the initial entry-count hint for a pending node builder.
const NODE_HINT: usize = 1024;
/// MAX_LEVELS bounds the index tree height.
const MAX_LEVELS = 16;

allocator: std.mem.Allocator,
dst: stores.WO,

/// entryw is the bottom level; indexws[0] builds the level above it, and so on.
entryw: EntryWriter,
indexws: [MAX_LEVELS]IndexWriter = undefined,
indexw_len: u8 = 0,

/// prev is the most recent key written, used by appendData to place further
/// extents of the current file.
prev: wantfs.KeyBuf = .{},
byte_count: u64 = 0,
wrote: bool = false,

/// The last Index emitted is the segment root once the tree is drained.
root_ref: stores.CID = 0,
root_imm: u32 = 0,
root_cumm: u64 = 0,
root_first: wantfs.KeyBuf = .{},
root_last: wantfs.KeyBuf = .{},
root_depth: u8 = 0,

pub fn init(allocator: std.mem.Allocator, dst: stores.WO) !This {
    return .{
        .allocator = allocator,
        .dst = dst,
        .entryw = try EntryWriter.init(allocator, dst, undefined, onIndex, ENTRY_MAX_BYTES),
    };
}

pub fn deinit(self: *This) void {
    self.entryw.deinit();
    var d: u8 = 0;
    while (d < self.indexw_len) : (d += 1) self.indexws[d].deinit();
    self.* = undefined;
}

/// setup points the bottom writer's callback at this Writer. It cannot be done
/// in init because the Writer's address is not stable until it is placed.
fn setup(self: *This) void {
    self.entryw.userdata = self;
    self.entryw.on_index = onIndex;
}

/// onIndex receives every flushed node's Index. It records it as the current
/// root candidate (the last one wins) and pushes it into the next index level.
fn onIndex(ud: *anyopaque, io: std.Io, idx: *const Index, depth: u8) anyerror!void {
    const self: *This = @ptrCast(@alignCast(ud));

    self.root_ref = idx.ref;
    self.root_imm = idx.imm_count;
    self.root_cumm = idx.cumm_count;
    self.root_depth = depth;
    self.root_first.set(.{
        .path = idx.first.append,
        .end_at = if (idx.first.end_at_delta == END_AT_RESET) 0 else idx.first.end_at_delta,
    });
    // The node's last key is a delta off its first; recover the full key so the
    // Segment can re-encode it against first.
    self.root_last.set(self.root_first.key());
    try self.root_last.applyOne(idx.last);

    if (depth >= self.indexws.len) return error.TreeTooDeep;
    if (depth >= self.indexw_len) {
        self.indexws[depth] = IndexWriter.init(
            self.allocator,
            self.dst,
            self,
            depth + 1,
            onIndex,
            INDEX_MAX_BYTES,
        );
        self.indexw_len = depth + 1;
    }
    try self.indexws[depth].push(io, idx.*);
}

/// push writes an entry. The entry's path bytes are not retained.
pub fn push(self: *This, io: std.Io, ent: Entry) !void {
    if (ent.key.path.len > MAX_PATH_LEN) return error.PathTooLong;
    switch (ent.value) {
        .extent => |ext| {
            if (!try self.dst.existsUnit(io, ext.ref)) return error.ExtentRefIntegrity;
            self.byte_count += ext.len;
        },
        .info => {},
    }
    self.setup();
    try self.entryw.push(io, ent);
    self.prev.set(ent.key);
    self.wrote = true;
}

/// putFile appends a regular file at `path`, posting `data` as extents.
pub fn putFile(self: *This, io: std.Io, path: []const u8, mode: u32, data: []const u8) !void {
    try self.startFile(io, path, mode);
    try self.appendData(io, data);
}

/// startFile begins a new file at `path`, posting its info entry. Paths must be
/// added in strictly increasing order (the node format delta-encodes them).
pub fn startFile(self: *This, io: std.Io, path: []const u8, mode: u32) !void {
    try self.push(io, .{
        .key = .{ .path = path, .end_at = 0 },
        .value = .{ .info = .{ .mode = mode } },
    });
}

/// PostRet is returned by postData.
pub const PostRet = struct {
    ext_count: usize,
    byte_count: u64,
};

// postData posts `data` as raw blobs and returns the extents, without touching
// the writer state. Safe to call concurrently with other postData calls.
pub fn postData(self: *This, io: std.Io, data: []const u8, exts: []wantfs.Extent) !PostRet {
    var offset: usize = 0;
    var ext_count = 0;
    while (offset < data.len) {
        if (ext_count >= exts.len) return error.ShortExtentOutputBuffer;
        const n = @min(data.len - offset, stores.MAX_BLOB_SIZE);
        const cid = try self.dst.post(io, 0, data[offset .. offset + n]);
        exts[ext_count] = .{ .ref = cid, .len = @intCast(n) };
        ext_count += 1;
        offset += n;
    }
    return .{
        .byte_count = @intCast(offset),
        .ext_count = ext_count,
    };
}

/// appendData posts `data` as one or more extents of the most recent file.
pub fn appendData(self: *This, io: std.Io, data: []const u8) !void {
    if (data.len == 0) return;
    if (!self.wrote) return error.AppendWithoutFile;
    var offset: usize = 0;
    while (offset < data.len) {
        const n = @min(data.len - offset, stores.MAX_BLOB_SIZE);
        const cid = try self.dst.post(io, 0, data[offset .. offset + n]);
        try self.push(io, .{
            .key = .{ .path = self.prev.path.path(), .end_at = self.prev.end_at + n },
            .value = .{ .extent = .{ .ref = cid, .len = @intCast(n) } },
        });
        offset += n;
    }
}

/// flush closes the tree and returns the Segment rooted at the top node. A
/// segment always has a root, so an empty writer flushes an empty leaf.
pub fn flush(self: *This, io: std.Io) !Segment {
    self.setup();
    if (self.entryw.count > 0 or self.indexw_len == 0) {
        try self.entryw.flush(io);
    }

    // Close the index levels bottom-up. A top level holding a single child is
    // the root: that child was already emitted and recorded by onIndex, so
    // wrapping it would add a needless level.
    var d: u8 = 0;
    while (d < self.indexw_len) : (d += 1) {
        if (d == self.indexw_len - 1 and self.indexws[d].count <= 1) break;
        try self.indexws[d].flush(io);
    }

    // The returned Segment must outlive this Writer, so its paths are copied
    // off the writer-owned root buffers. They come from the page allocator:
    // there is no Segment.deinit yet, and borrowing the writer's buffers would
    // dangle the moment the caller deinits it.
    const seg_alloc = std.heap.page_allocator;
    const first_key = self.root_first.key();
    const last_key = self.root_last.key();
    const first_path = try seg_alloc.dupe(u8, first_key.path);
    errdefer seg_alloc.free(first_path);
    const first_append = try seg_alloc.dupe(u8, first_key.path);
    errdefer seg_alloc.free(first_append);
    const last_delta = last_key.delta(first_key);
    const last_append = try seg_alloc.dupe(u8, last_delta.append);
    errdefer seg_alloc.free(last_append);
    return Segment.init(.{ .path = first_path, .end_at = first_key.end_at }, .{
        .ref = self.root_ref,
        .imm_count = self.root_imm,
        .cumm_count = self.root_cumm,
        .first = .{
            .append = first_append,
            .backup = 0,
            .end_at_delta = @intCast(first_key.end_at),
        },
        .last = .{
            .append = last_append,
            .backup = last_delta.backup,
            .end_at_delta = last_delta.end_at_delta,
        },
    }, self.root_depth);
}

/// copyAll copies all entries from an iterator.
pub fn copyAll(w: *This, io: std.Io, it: *wantfs.Iter) !void {
    while (try it.next(io)) |ent| {
        try w.push(io, ent);
    }
}

/// EntryWriter writes the lowest level of entries (Node0). Every entry in a
/// node is delta-encoded against that node's first key, so the first entry's
/// WireKey is all zeros and the node's last entry is exactly the delta off the
/// first that the parent index stores.
const EntryWriter = struct {
    allocator: std.mem.Allocator,
    dst: stores.WO,
    userdata: *anyopaque,
    on_index: *const IndexFn,
    max_size: u32,

    pending: node.Node0Builder,
    /// first is the current node's first key (the delta root of every entry).
    first: wantfs.KeyBuf = .{},
    /// last is the current node's last key, kept as a full key.
    last: wantfs.KeyBuf = .{},
    /// prev is the most recent key written, retained across flushes so push
    /// can enforce global ordering.
    prev: wantfs.KeyBuf = .{},
    count: u32 = 0,

    fn init(a: std.mem.Allocator, dst: stores.WO, ud: *anyopaque, cb: *const IndexFn, max_size: u32) !EntryWriter {
        return .{
            .allocator = a,
            .dst = dst,
            .userdata = ud,
            .on_index = cb,
            .max_size = max_size,
            .pending = try node.Node0Builder.init(a, NODE_HINT),
        };
    }

    fn deinit(self: *EntryWriter) void {
        self.pending.deinit(self.allocator);
        self.* = undefined;
    }

    /// push pushes another entry, flushing the node if it has grown past
    /// `max_size`. `ent` is not retained after the call.
    fn push(self: *EntryWriter, io: std.Io, ent: Entry) !void {
        if (ent.key.path.len > MAX_PATH_LEN) return error.PathTooLong;
        if (self.count > 0 and Key.compare(self.prev.key(), ent.key) != .lt) return error.OutOfOrderEntries;
        if (self.count > 0 and self.pending.size() >= self.max_size) try self.flush(io);
        if (self.count == 0) self.first.set(ent.key);
        // Delta-encode against the previous entry: the first entry is its own
        // node's first key, so its WireKey is all zeros. A sequential chain is
        // required because end_at wraps to END_AT_RESET (0) between files, and
        // a delta off the node's first would collapse every later extent to 0
        // whenever the node's first entry happened to be an extent.
        const base = if (self.count == 0) self.first.key() else self.prev.key();
        const dk = ent.key.delta(base);
        try self.pending.add(self.allocator, dk, ent.value);
        self.last.set(ent.key);
        self.prev.set(ent.key);
        self.count += 1;
    }

    /// flush ends the current node and empties the EntryWriter. It always
    /// posts, so an empty leaf can serve as the root of an empty segment.
    fn flush(self: *EntryWriter, io: std.Io) !void {
        const parts = self.pending.vec();
        const cid = try self.dst.postv(io, 0, &parts);
        const first_key = self.first.key();
        const last_key = self.last.key();
        var idx = Index{
            .ref = cid,
            .imm_count = self.count,
            .cumm_count = self.count,
            .first = .{
                .append = first_key.path,
                .backup = 0,
                .end_at_delta = @intCast(first_key.end_at),
            },
            .last = last_key.delta(first_key),
        };
        try self.on_index(self.userdata, io, &idx, 0);

        // Start a fresh node; the callback has already copied anything it
        // needs.
        self.pending.deinit(self.allocator);
        self.pending = try node.Node0Builder.init(self.allocator, NODE_HINT);
        self.count = 0;
    }
};

/// IndexWriter writes the upper levels of the index (IndexNode). Each span's
/// first and last keys are deltas off the node's first key, exactly as the
/// child Index reported them.
const IndexWriter = struct {
    allocator: std.mem.Allocator,
    dst: stores.WO,
    userdata: *anyopaque,
    on_index: *const IndexFn,
    depth: u8,
    max_size: u32,

    pending: node.IndexNodeBuilder,
    first: wantfs.KeyBuf = .{},
    last: wantfs.KeyBuf = .{},
    count: u32 = 0,
    cumm_count: u64 = 0,

    fn init(a: std.mem.Allocator, dst: stores.WO, ud: *anyopaque, depth: u8, cb: *const IndexFn, max_size: u32) IndexWriter {
        return .{
            .allocator = a,
            .dst = dst,
            .userdata = ud,
            .on_index = cb,
            .depth = depth,
            .max_size = max_size,
            .pending = node.IndexNodeBuilder.init(a, NODE_HINT),
        };
    }

    fn deinit(self: *IndexWriter) void {
        self.pending.deinit(self.allocator);
        self.* = undefined;
    }

    /// push adds a child index, flushing if the node has grown past
    /// `max_size`. `idx` is not retained after the call.
    fn push(self: *IndexWriter, io: std.Io, idx: Index) !void {
        if (self.pending.size() >= self.max_size) try self.flush(io);

        const child_first = Key{ .path = idx.first.append, .end_at = idx.first.end_at_delta };
        if (self.count == 0) self.first.set(child_first);

        // Sequential delta chain: a span's first is a delta off the previous
        // span's last (the node's first for the first span), and its last is a
        // delta off its own first.
        var child_last_buf: wantfs.KeyBuf = .{};
        child_last_buf.set(child_first);
        try child_last_buf.applyOne(idx.last);
        const child_last = child_last_buf.key();
        const base = if (self.count == 0) self.first.key() else self.last.key();
        const span_first = child_first.delta(base);
        const span_last = child_last.delta(child_first);

        try self.pending.add(self.allocator, span_first, span_last, .{
            .ref = idx.ref,
            .imm_count = idx.imm_count,
            .cumm_count = idx.cumm_count,
        });
        self.last.set(child_last);
        self.count += 1;
        self.cumm_count += idx.cumm_count;
    }

    /// flush ends the current node and empties the IndexWriter.
    fn flush(self: *IndexWriter, io: std.Io) !void {
        if (self.count == 0) return;
        const parts = self.pending.vec();
        const cid = try self.dst.postv(io, 0, &parts);
        const first_key = self.first.key();
        const last_key = self.last.key();
        var idx = Index{
            .ref = cid,
            .imm_count = self.count,
            .cumm_count = self.cumm_count,
            .first = .{
                .append = first_key.path,
                .backup = 0,
                .end_at_delta = @intCast(first_key.end_at),
            },
            .last = last_key.delta(first_key),
        };
        try self.on_index(self.userdata, io, &idx, self.depth);

        self.pending.deinit(self.allocator);
        self.pending = node.IndexNodeBuilder.init(self.allocator, NODE_HINT);
        self.count = 0;
        self.cumm_count = 0;
    }
};
