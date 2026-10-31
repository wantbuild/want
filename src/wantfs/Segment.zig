//! Segment is a contiguous section of a wantfs filesystem.
//! Segments hold their first key (as a true Key, not delta) and an index
//! referencing all their data. The index points at a root node (a Node0 at
//! depth 0, an IndexNode above), and every node's delta chain is rooted at
//! `first_`.
const Segment = @This();

const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");

const wantfs = @import("wantfs.zig");
const node = @import("node.zig");

/// Wire is the data at the Ref used to represent the Segment.
/// It is kept in the store.
const Wire = struct {
    root_ptr: u32,
    heap: []const u8,
    root: RootV1,

    const RootV1 = extern struct {
        version: u8 align(1) = 1,
        heap_size: u32 align(1),
        first: Key align(1),
        last: DeltaKey align(1),
        index: node.WireIndex align(1),
        depth: u8 align(1),
    };
    const Key = extern struct {
        path_len: u16 align(1),
        end_at: u64 align(1),
    };
    const DeltaKey = extern struct {
        append_len: u16 align(1),
        backup: u16 align(1),
        end_at_delta: u64 align(1),
    };
    const MAX_SIZE = 3 * wantfs.MAX_PATH_LEN;
    const ROOT_BYTES = @sizeOf(RootV1);

    /// load reads ROOT_BYTES of root. A buffer larger than the serialized Wire
    /// is tolerated (the extra bytes are ignored); a smaller one is an error.
    pub fn load(buf: []const u8) !Wire {
        if (buf.len < 4) return error.ShortBuffer;
        const root_ptr = std.mem.readInt(u32, buf[0..4], .little);
        const end = @as(usize, root_ptr) + ROOT_BYTES;
        if (buf.len < end) return error.ShortBuffer;
        var bytes: [ROOT_BYTES]u8 = undefined;
        @memcpy(&bytes, buf[root_ptr..end]);
        const root = std.mem.bytesToValue(RootV1, &bytes);
        const heap_end = @as(usize, 4) + root.heap_size;
        if (heap_end > buf.len) return error.ShortBuffer;
        return .{
            .root_ptr = root_ptr,
            .heap = buf[4..heap_end],
            .root = root,
        };
    }

    /// scratch holds the heap, and Wire references into it. The serialized
    /// root bytes are derived here so no padding ever reaches the store.
    pub fn init(scratch: []u8, first_: wantfs.Key, last_: wantfs.DeltaKey, index: node.WireIndex, depth: u8) !Wire {
        const heap_size = first_.path.len + last_.append.len;
        @memcpy(scratch[0..first_.path.len], first_.path);
        @memcpy(scratch[first_.path.len..heap_size], last_.append);
        const root = RootV1{
            .version = 1,
            .heap_size = @intCast(heap_size),
            .first = .{ .path_len = @intCast(first_.path.len), .end_at = first_.end_at },
            .last = .{ .append_len = @intCast(last_.append.len), .backup = last_.backup, .end_at_delta = last_.end_at_delta },
            .index = index,
            .depth = depth,
        };
        return .{
            .root_ptr = @intCast(heap_size + 4),
            .heap = scratch[0..heap_size],
            .root = root,
        };
    }

    /// vec is a slice of slices, suitable for being written out to the store.
    /// The pointer receiver avoids copying the packed root by value, which
    /// Zig 0.17 miscompiles.
    pub fn vec(self: *const Wire) [3][]const u8 {
        return .{
            std.mem.asBytes(&self.root_ptr),
            self.heap,
            std.mem.asBytes(&self.root),
        };
    }
};

first: wantfs.Key,
index: wantfs.Index,
depth: u8,

/// marshaller makes a Segment marshal as an opaque content-addressed ref, the
/// spore build.FS wire type.
pub const marshaller: zmyc.Marshaller = .{ .marshalRefOpaque = wantfs.ref_opaque };

pub fn init(first_: wantfs.Key, idx: wantfs.Index, depth: u8) Segment {
    return .{
        .first = first_,
        .index = idx,
        .depth = depth,
    };
}

/// last returns the segment's last key: `first_` with the index's last delta
/// applied. The returned path is allocated with `alloc`.
pub fn last(seg: Segment, alloc: std.mem.Allocator) !wantfs.Key {
    return seg.first.applyOne(alloc, seg.index.last);
}

/// asRoot attempts to convert this segment into a Root. Not every segment can
/// be converted: a root must start at the empty path.
pub fn asRoot(seg: Segment) !wantfs.Root {
    if (seg.first.path.len != 0 or seg.first.end_at != 0) return error.SegmentNotRoot;
    return .{ .index = seg.index, .depth = seg.depth };
}

/// spanAlloc returns the key range the segment covers, from `first_` through
/// `last`. Both returned paths are allocated with `a` and owned by the caller,
/// who must release them with `wantfs.freeSpan`.
pub fn spanAlloc(seg: Segment, io: std.Io, a: std.mem.Allocator, ro: stores.RO) !wantfs.KeySpan {
    _ = io;
    _ = ro;
    const first_path = try a.dupe(u8, seg.first.path);
    errdefer a.free(first_path);
    const last_key = try seg.last(a);
    return .{
        .beg = .{ .include = .{ .path = first_path, .end_at = seg.first.end_at } },
        .end = .{ .include = last_key },
    };
}

/// clone returns a copy of the segment with every path (the first key and the
/// index's first/last appends) copied into `alloc`.
pub fn clone(seg: Segment, alloc: std.mem.Allocator) !Segment {
    const first_path = try alloc.dupe(u8, seg.first.path);
    errdefer alloc.free(first_path);
    const first_append = try alloc.dupe(u8, seg.index.first.append);
    errdefer alloc.free(first_append);
    const last_append = try alloc.dupe(u8, seg.index.last.append);
    errdefer alloc.free(last_append);
    return .{
        .first = .{ .path = first_path, .end_at = seg.first.end_at },
        .index = .{
            .ref = seg.index.ref,
            .imm_count = seg.index.imm_count,
            .cumm_count = seg.index.cumm_count,
            .first = .{
                .append = first_append,
                .backup = seg.index.first.backup,
                .end_at_delta = seg.index.first.end_at_delta,
            },
            .last = .{
                .append = last_append,
                .backup = seg.index.last.backup,
                .end_at_delta = seg.index.last.end_at_delta,
            },
        },
        .depth = seg.depth,
    };
}

/// deinit frees the paths that `myceliumUnmarshal`, `clone`, `addPrefix`, or
/// `removePrefix` allocated. A Segment returned directly by `Writer.flush`
/// borrows the writer's buffers and must NOT be deinited; `clone` it first
/// (before the writer is deinited) if it must outlive the writer.
pub fn deinit(seg: Segment, alloc: std.mem.Allocator) void {
    alloc.free(seg.first.path);
    alloc.free(seg.index.first.append);
    alloc.free(seg.index.last.append);
}

/// addPrefix prepends `prefix` to every entry's path, in O(1) in the number
/// of entries. Every entry is a delta off its node's first key, and prepending
/// a common prefix to both a key and its `prev` leaves the delta unchanged, so
/// only `first_` has to change. `alloc` allocates the new first path; the
/// input segment is left untouched, and the caller decides whether to free it.
pub fn addPrefix(seg: Segment, alloc: std.mem.Allocator, prefix: wantfs.Path) !Segment {
    const total = prefix.len + seg.first.path.len;
    if (total > wantfs.MAX_PATH_LEN) return error.PathTooLong;
    const new_path = try alloc.alloc(u8, total);
    @memcpy(new_path[0..prefix.len], prefix);
    @memcpy(new_path[prefix.len..], seg.first.path);
    return .{
        .first = .{ .path = new_path, .end_at = seg.first.end_at },
        .index = seg.index,
        .depth = seg.depth,
    };
}

/// removePrefix strips `prefix` from every entry's path, in O(1) in the number
/// of entries: as with addPrefix, only `first_` changes. Entries are sorted,
/// so the first and last keys bracket every other path; the segment is
/// contained in `prefix` iff both start with it. `error.PrefixNotFound` is
/// returned otherwise. `alloc` allocates the new first path; the input segment
/// is left untouched, and the caller decides whether to free it.
pub fn removePrefix(seg: Segment, alloc: std.mem.Allocator, prefix: wantfs.Path) !Segment {
    if (!std.mem.startsWith(u8, seg.first.path, prefix)) return error.PrefixNotFound;
    const last_key = try seg.last(alloc);
    defer alloc.free(last_key.path);
    if (!std.mem.startsWith(u8, last_key.path, prefix)) return error.PrefixNotFound;
    const new_path = try alloc.dupe(u8, seg.first.path[prefix.len..]);
    return .{
        .first = .{ .path = new_path, .end_at = seg.first.end_at },
        .index = seg.index,
        .depth = seg.depth,
    };
}

/// pick re-roots the segment at `path`: it keeps the target and its subtree,
/// rewriting each kept path by stripping the target prefix. An empty path
/// returns the input segment itself (borrowed); otherwise the returned
/// Segment's paths are allocated from `alloc` and the caller frees them with
/// `Segment.deinit(alloc)`.
pub fn pick(seg: Segment, io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, path: []const u8) !Segment {
    const target = std.mem.trim(u8, path, "/");
    if (target.len == 0) return seg;
    var it = try wantfs.Iter.init(io, alloc, ro, seg, .{});
    defer it.deinit();
    var w = try wantfs.Writer.init(alloc, wo);
    defer w.deinit();
    var found = false;
    while (try it.next(io)) |ent| {
        const p = ent.key.path;
        const stripped: ?[]const u8 = blk: {
            if (std.mem.eql(u8, p, target)) break :blk p[target.len..];
            if (p.len > target.len and std.mem.startsWith(u8, p, target) and p[target.len] == '/') break :blk p[target.len + 1 ..];
            break :blk null;
        };
        const s = stripped orelse continue;
        found = true;
        try w.push(io, .{ .key = .{ .path = s, .end_at = ent.key.end_at }, .value = ent.value });
    }
    if (!found) return error.FileNotFound;
    return (try w.flush(io)).clone(alloc);
}

/// assemble mounts each single-file segment at its name by prefixing every
/// path, then merges them in name order. The returned Segment's paths are
/// allocated from `alloc`; the caller owns it and frees it with
/// `Segment.deinit(alloc)`.
pub fn assemble(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, ents: []const wantfs.AssembleEnt) !Segment {
    const sorted = try alloc.dupe(wantfs.AssembleEnt, ents);
    defer alloc.free(sorted);
    std.mem.sort(wantfs.AssembleEnt, sorted, {}, lessAssembleEnt);
    var w = try wantfs.Writer.init(alloc, wo);
    defer w.deinit();
    var buf: [wantfs.MAX_PATH_LEN]u8 = undefined;
    for (sorted) |p| {
        var it = try wantfs.Iter.init(io, alloc, ro, p.file, .{});
        defer it.deinit();
        while (try it.next(io)) |ent| {
            const len = p.name.len + ent.key.path.len;
            if (len > buf.len) return error.PathTooLong;
            @memcpy(buf[0..p.name.len], p.name);
            @memcpy(buf[p.name.len..len], ent.key.path);
            try w.push(io, .{ .key = .{ .path = buf[0..len], .end_at = ent.key.end_at }, .value = ent.value });
        }
    }
    return (try w.flush(io)).clone(alloc);
}

fn lessAssembleEnt(_: void, a: wantfs.AssembleEnt, b: wantfs.AssembleEnt) bool {
    return wantfs.comparePaths(a.name, b.name) == .lt;
}

const store_key = stores.hash(0, "wantfs");

/// myceliumMarshal encodes this segment as an opaque ref: the Wire value is
/// posted together with the first key's bytes, and the returned ref names it.
pub fn myceliumMarshal(seg: Segment, io: std.Io, wo: stores.WO) !myc.Ref(myc.Opaque) {
    var scratch: [Wire.MAX_SIZE]u8 = undefined;
    var wire = try Wire.init(&scratch, seg.first, seg.index.last, .{
        .ref = @bitCast(seg.index.ref),
        .imm_count = seg.index.imm_count,
        .cumm_count = seg.index.cumm_count,
    }, seg.depth);
    const parts = wire.vec();
    const cid = try wo.postv(io, store_key, &parts);
    return myc.Ref(myc.Opaque){ .cid = cid };
}

/// myceliumUnmarshal reverses myceliumMarshal. The decoded segment's first
/// path is allocated with `alloc`; its index carries only the fields the Wire
/// records (first/last deltas are empty).
pub fn myceliumUnmarshal(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, ref: myc.Ref(myc.Opaque)) !Segment {
    var scratch: [Wire.MAX_SIZE]u8 = undefined;
    const n = try ro.get(io, ref.cid, &scratch);
    const wire = try Wire.load(scratch[0..n]);
    // The heap must hold both key byte ranges. A malformed Wire could name a
    // range past the heap, so validate before slicing it.
    const paths_len = @as(usize, wire.root.first.path_len) + wire.root.last.append_len;
    if (paths_len > wire.heap.len) return error.ShortBuffer;
    const last_end_at_delta = std.math.cast(u32, wire.root.last.end_at_delta) orelse return error.InvalidWire;
    // The first/last paths are owned by `alloc`: addPrefix/removePrefix free
    // and replace them through the same allocator.
    const first_path = try alloc.alloc(u8, wire.root.first.path_len);
    if (wire.root.first.path_len > 0) {
        @memcpy(first_path, wire.heap[0..wire.root.first.path_len]);
    }
    const last_append = try alloc.alloc(u8, wire.root.last.append_len);
    if (wire.root.last.append_len > 0) {
        @memcpy(last_append, wire.heap[wire.root.first.path_len..][0..wire.root.last.append_len]);
    }
    return .{
        .first = .{ .path = first_path, .end_at = wire.root.first.end_at },
        .index = .{
            .ref = @bitCast(wire.root.index.ref),
            .imm_count = wire.root.index.imm_count,
            .cumm_count = wire.root.index.cumm_count,
            // The Wire does not carry the index's own first delta (nothing
            // reads it), so leave it empty; deinit then frees only the paths
            // that were actually allocated.
            .first = .{ .append = "", .backup = 0, .end_at_delta = 0 },
            .last = .{ .append = last_append, .backup = wire.root.last.backup, .end_at_delta = last_end_at_delta },
        },
        .depth = wire.root.depth,
    };
}

/// myceliumSync copies the segment's node blobs and every extent they
/// reference from `src` into `dst`, then posts the opaque ref itself, so a ref
/// minted in `src` is usable there. Nodes are content-addressed with a zero
/// salt, matching the writer.
pub fn myceliumSync(seg: Segment, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) !void {
    try syncNode(io, alloc, src, dst, seg.index.ref, seg.first, seg.depth);
    _ = try seg.myceliumMarshal(io, dst);
}

fn syncNode(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, cid: stores.CID, node_first: wantfs.Key, depth: u8) !void {
    try stores.copy(io, alloc, src, dst, cid, 0);
    const bytes = try readNode(io, alloc, src, cid);
    defer alloc.free(bytes);
    if (depth == 0) {
        const n = try node.Node0.init(bytes);
        var acc: ?node.Node0.OffsetAcc = null;
        var i: u32 = 0;
        while (i < n.len()) : (i += 1) {
            const got = try n.get(i, acc);
            acc = got[2];
            switch (got[1]) {
                .extent => |ext| try stores.copy(io, alloc, src, dst, ext.ref, 0),
                .info => {},
            }
        }
        return;
    }
    const n = try node.IndexNode.init(bytes);
    var acc: ?u32 = null;
    var span_last: wantfs.KeyBuf = .{};
    span_last.set(node_first);
    var i: u32 = 0;
    while (i < n.len()) : (i += 1) {
        const got = try n.get(i, acc);
        acc = got[3];
        var child_first: wantfs.KeyBuf = .{};
        child_first.set(span_last.key());
        try child_first.applyOne(got[0]);
        try syncNode(io, alloc, src, dst, @bitCast(got[2].ref), child_first.key(), depth - 1);
        span_last.set(child_first.key());
        try span_last.applyOne(got[1]);
    }
}

fn readNode(io: std.Io, a: std.mem.Allocator, ro: stores.RO, cid: stores.CID) ![]u8 {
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
