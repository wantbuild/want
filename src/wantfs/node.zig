const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs.zig");

const Value = wantfs.Value;
const DeltaKey = wantfs.DeltaKey;
const END_AT_RESET = wantfs.END_AT_RESET;

/// Node0s are layed out as follows:
/// 0-32b : Pointer to the root block (absolute offset from the start)
/// then, in order:
///   heap:    the concatenated DeltaKey.append bytes of every entry
///   keys:    one WireKey per entry
///   is_exts: one bit per entry (1 = extent, 0 = info), LSB first
///   infos:   one WireInfo per non-extent entry, in entry order
///   exts:    one WireExtent per extent entry, in entry order
///   root:    the NodeRoot, at the offset named by the prefix pointer
pub const Node0Builder = struct {
    root_offset: u32 = 0,
    /// holds key data
    heap: std.ArrayList(u8),
    keys: std.ArrayList(WireKey),
    infos: std.ArrayList(WireInfo),
    exts: std.ArrayList(WireExtent),
    is_exts: std.BitStack,
    root: NodeRoot = undefined,

    pub fn init(a: std.mem.Allocator, len_hint: usize) !Node0Builder {
        var is_exts = std.BitStack.init(a);
        try is_exts.ensureTotalCapacity(len_hint);
        return .{
            .heap = try std.ArrayList(u8).initCapacity(a, len_hint),
            .keys = try std.ArrayList(WireKey).initCapacity(a, len_hint),
            .infos = try std.ArrayList(WireInfo).initCapacity(a, len_hint),
            .exts = try std.ArrayList(WireExtent).initCapacity(a, len_hint),
            .is_exts = is_exts,
        };
    }

    pub fn deinit(self: *Node0Builder, a: std.mem.Allocator) void {
        self.heap.deinit(a);
        self.keys.deinit(a);
        self.infos.deinit(a);
        self.exts.deinit(a);
        self.is_exts.deinit();
    }

    /// adds entry data to the pending Node0
    pub fn add(self: *Node0Builder, a: std.mem.Allocator, key: DeltaKey, val: Value) !void {
        if (key.append.len > std.math.maxInt(u16)) return error.PathTooLong;
        try self.heap.appendSlice(a, key.append);
        try self.keys.append(a, .{
            .path_len = @intCast(key.append.len),
            .path_backspace = key.backup,
            .end_at_delta = try entryEndAt(key.end_at_delta),
        });
        switch (val) {
            .info => |info| {
                try self.infos.append(a, .{ .mode = info.mode });
                try self.is_exts.push(0);
            },
            .extent => |ext| {
                try self.exts.append(a, .{ .ref = @bitCast(ext.ref), .len = ext.len });
                try self.is_exts.push(1);
            },
        }
    }

    /// size returns the size in bytes of this node as it would be serialized,
    /// including the 32-bit root pointer and the trailing NodeRoot.
    pub fn size(self: Node0Builder) u32 {
        return @intCast(@sizeOf(u32) +
            self.heap.items.len +
            self.keys.items.len * @sizeOf(WireKey) +
            @divCeil(self.is_exts.bit_len, 8) +
            self.infos.items.len * @sizeOf(WireInfo) +
            self.exts.items.len * @sizeOf(WireExtent) +
            @sizeOf(NodeRoot));
    }

    pub fn len(self: Node0Builder) u32 {
        return @intCast(self.keys.items.len);
    }

    /// node returns the in-progress Node.
    /// Node's buffers are valid until the next mutating call to Node0Builder
    pub fn node(self: Node0Builder) Node0 {
        return .{
            .heap = self.heap.items,
            .keys = self.keys.items,
            .infos = self.infos.items,
            .extents = self.exts.items,
            .is_exts = self.is_exts.bytes.items,
        };
    }

    /// vec returns the node as an ordered list of byte slices: root pointer,
    /// heap, keys, is_exts, infos, exts, then the root block. Concatenating
    /// them in order produces the serialized form expected by Node0.init.
    pub fn vec(self: *Node0Builder) [7][]const u8 {
        self.root = .{
            .heap_end = @intCast(@sizeOf(u32) + self.heap.items.len),
            .len = self.len(),
        };
        self.root_offset = self.size() - @sizeOf(NodeRoot);
        return .{
            std.mem.asBytes(&self.root_offset),
            self.heap.items,
            std.mem.sliceAsBytes(self.keys.items),
            self.is_exts.bytes.items,
            std.mem.sliceAsBytes(self.infos.items),
            std.mem.sliceAsBytes(self.exts.items),
            std.mem.asBytes(&self.root),
        };
    }
};

/// WireKey is the format of an entry's key stored in a Node0.
/// It corresponds to one DeltaKey.
const WireKey = extern struct {
    path_len: u16 align(1),
    path_backspace: u16 align(1),
    /// An entry delta is between adjacent entries, so an extent's length
    /// bounds it; u32 is plenty and the sentinel is the u32 max.
    end_at_delta: u32 align(1),
};

/// WireSpanKey is the format of a key stored in an IndexNode span. Unlike an
/// entry's WireKey, a span covers a whole subtree whose end_at range can
/// exceed u32, so it carries a u64 delta.
const WireSpanKey = extern struct {
    path_len: u16 align(1),
    path_backspace: u16 align(1),
    end_at_delta: u64 align(1),
};

comptime {
    std.debug.assert(@alignOf(WireKey) == 1);
    std.debug.assert(@alignOf(WireSpanKey) == 1);
    std.debug.assert(@alignOf(WireSpan) == 1);
    std.debug.assert(@alignOf(WireInfo) == 1);
    std.debug.assert(@alignOf(WireExtent) == 1);
}

/// ENTRY_END_AT_RESET is the u32 sentinel for an entry's end_at_delta. The
/// in-memory sentinel (wantfs.END_AT_RESET) is u64, so it is narrowed here.
const ENTRY_END_AT_RESET: u32 = std.math.maxInt(u32);

/// entryEndAt narrows an in-memory end_at delta to the u32 stored in an
/// entry's WireKey. END_AT_RESET is preserved as the u32 sentinel; any other
/// delta that does not fit u32 (or collides with the sentinel) is an error.
fn entryEndAt(delta: u64) !u32 {
    if (delta == END_AT_RESET) return ENTRY_END_AT_RESET;
    if (delta >= ENTRY_END_AT_RESET) return error.EndAtDeltaTooLarge;
    return @intCast(delta);
}

/// entryEndAtFromWire widens an entry's u32 end_at_delta back to the
/// in-memory u64 representation, restoring the reset sentinel.
fn entryEndAtFromWire(delta: u32) u64 {
    return if (delta == ENTRY_END_AT_RESET) END_AT_RESET else delta;
}

const WireInfo = extern struct {
    mode: u32 align(1),
};

const WireExtent = extern struct {
    ref: [32]u8 align(1),
    len: u32 align(1),
};

const NodeRoot = extern struct {
    /// heap_end is the end index (exclusive) of the packed heap data.
    heap_end: u32 align(1),
    /// len is the number of entries in this node.
    len: u32 align(1),
};

/// slice returns x[beg..end], allowing empty ranges.
fn slice(x: []const u8, beg: usize, end: usize) ![]const u8 {
    if (beg > x.len) return error.OutOfBounds;
    if (end > x.len) return error.OutOfBounds;
    if (beg > end) return error.InvalidRange;
    return x[beg..end];
}

/// addU32 returns a + b as a u32, or error.OutOfBounds if the sum would
/// overflow. Every node offset is a u32, so a wrapping sum would name the
/// wrong byte (or panic in safety-checked builds); callers use this before
/// slicing a node buffer.
fn addU32(a: u32, b: u32) !u32 {
    return std.math.add(u32, a, b) catch error.OutOfBounds;
}

/// bytesAsSlice reinterprets little-endian-packed bytes as `[]align(1) T`.
/// The result stays 1-aligned: the serialized layout places the tables at
/// arbitrary (heap-dependent) offsets, so `T`'s natural alignment cannot be
/// assumed.
fn bytesAsSlice(comptime T: type, bytes: []const u8) []align(1) const T {
    const p: [*]align(1) const T = @ptrCast(bytes.ptr);
    return p[0 .. bytes.len / @sizeOf(T)];
}

/// countExts returns the number of set bits among the first `l` bits of a
/// packed LSB-first bitmap (the node's is_exts section).
fn countExts(bits: []const u8, l: u32) u32 {
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < l) : (i += 1) {
        const byte = bits[@as(usize, i / 8)];
        const mask: u8 = @as(u8, 1) << @intCast(i % 8);
        if (byte & mask != 0) n += 1;
    }
    return n;
}

/// Node0 contains entries.
pub const Node0 = struct {
    heap: []const u8,
    keys: []align(1) const WireKey,
    infos: []align(1) const WireInfo,
    extents: []align(1) const WireExtent,
    is_exts: []const u8,

    pub fn init(buf: []const u8) !Node0 {
        if (buf.len < @sizeOf(u32) + @sizeOf(NodeRoot)) return error.ShortBuffer;
        const root_ptr = std.mem.readInt(u32, buf[0..4], .little);

        const root_buf = try slice(buf, root_ptr, @as(usize, root_ptr) + @sizeOf(NodeRoot));
        const root: *align(1) const NodeRoot = @ptrCast(root_buf.ptr);
        const heap_end = root.heap_end;
        const l = root.len;

        const key_beg = @as(usize, heap_end);
        const key_end = key_beg + @as(usize, l) * @sizeOf(WireKey);
        const is_ext_beg = key_end;
        const is_ext_end = is_ext_beg + @divCeil(@as(usize, l), 8);
        const is_exts = try slice(buf, is_ext_beg, is_ext_end);

        // The infos and exts are packed separately, so their sizes are the
        // number of 0/1 bits in is_exts. Recover the split by accumulating the
        // bits (LSB first).
        const n_exts = countExts(is_exts, l);
        const n_infos = l - n_exts;

        const info_beg = is_ext_end;
        const info_end = info_beg + @as(usize, n_infos) * @sizeOf(WireInfo);
        const ext_beg = info_end;
        const ext_end = ext_beg + @as(usize, n_exts) * @sizeOf(WireExtent);
        return .{
            .heap = try slice(buf, @sizeOf(u32), heap_end),
            .keys = bytesAsSlice(WireKey, try slice(buf, key_beg, key_end)),
            .infos = bytesAsSlice(WireInfo, try slice(buf, info_beg, info_end)),
            .extents = bytesAsSlice(WireExtent, try slice(buf, ext_beg, ext_end)),
            .is_exts = is_exts,
        };
    }

    pub fn len(self: Node0) u32 {
        return @intCast(self.keys.len);
    }

    /// accumulates key_bytes up until, but not including idx.
    /// This allows random access to be supported with get.
    pub fn acc_keybytes(self: Node0, idx: u32) !u32 {
        if (idx > self.len()) return error.OutOfBounds;
        var acc: u32 = 0;
        for (self.keys[0..@as(usize, idx)]) |key| {
            acc = try addU32(acc, key.path_len);
        }
        return acc;
    }

    pub const OffsetAcc = struct {
        key_bytes: u32 = 0,
        infos_seen: u32 = 0,
        exts_seen: u32 = 0,
    };

    /// get retrieves the entry at idx. `off_acc` positions just before entry
    /// idx: it may be null for the first entry, but for every later entry it
    /// must be the accumulator returned by the previous call. The info/extent
    /// sections are packed separately, so which slot to read is tracked by
    /// `infos_seen`/`exts_seen` rather than by idx directly.
    pub fn get(self: Node0, idx: u32, off_acc: ?OffsetAcc) !struct { DeltaKey, Value, OffsetAcc } {
        if (idx >= self.len()) return error.OutOfBounds;
        if (idx > 0 and off_acc == null) return error.MustProvideAccKeyBytes;

        const acc = off_acc orelse OffsetAcc{ .infos_seen = 0, .exts_seen = 0 };
        const key = self.keys[@as(usize, idx)];
        const key_beg = acc.key_bytes;
        const key_end = try addU32(key_beg, key.path_len);

        const is_ext = self.isExt(idx);
        const dk = DeltaKey{
            .append = try slice(self.heap, key_beg, key_end),
            .backup = key.path_backspace,
            .end_at_delta = entryEndAtFromWire(key.end_at_delta),
        };
        const value: Value = if (is_ext) blk: {
            if (@as(usize, acc.exts_seen) >= self.extents.len) return error.OutOfBounds;
            const ext = self.extents[@as(usize, acc.exts_seen)];
            break :blk .{ .extent = .{ .ref = @bitCast(ext.ref), .len = ext.len } };
        } else blk: {
            if (@as(usize, acc.infos_seen) >= self.infos.len) return error.OutOfBounds;
            const info = self.infos[@as(usize, acc.infos_seen)];
            break :blk .{ .info = .{ .mode = info.mode } };
        };
        return .{
            dk,
            value,
            .{
                .key_bytes = key_end,
                .infos_seen = acc.infos_seen + @as(u32, @intFromBool(!is_ext)),
                .exts_seen = acc.exts_seen + @as(u32, @intFromBool(is_ext)),
            },
        };
    }

    fn isExt(self: Node0, idx: u32) bool {
        const i: usize = idx / 8;
        const mask: u8 = @as(u8, 1) << @intCast(idx % 8);
        return (self.is_exts[i] & mask) != 0;
    }
};

/// WireSpan is the key portion of an index entry: the first and last keys of
/// the child subtree. Each key carries its own heap string, so the accumulator
/// counts both.
pub const WireSpan = extern struct {
    first: WireSpanKey align(1),
    last: WireSpanKey align(1),
};

/// WireIndex is the value stored in an index entry: a reference to the child
/// node plus the counts needed to skip its subtree.
pub const WireIndex = extern struct {
    ref: [32]u8 align(1),
    imm_count: u32 align(1),
    cumm_count: u64 align(1),
};

/// IndexNodeBuilder builds an IndexNode: a run of (span, index) entries laid
/// out exactly like Node0, with WireSpan/WireIndex in place of
/// WireKey/WireValue and no is_exts bitstack.
pub const IndexNodeBuilder = struct {
    root_offset: u32 = 0,
    /// holds the first and last key bytes of every span
    heap: std.ArrayList(u8),
    spans: std.ArrayList(WireSpan),
    indexes: std.ArrayList(WireIndex),
    root: NodeRoot,

    pub fn init(a: std.mem.Allocator, len_hint: usize) IndexNodeBuilder {
        const bytes_per_key_hint = 8;
        return .{
            .heap = std.ArrayList(u8).initCapacity(a, bytes_per_key_hint * len_hint) catch unreachable,
            .spans = std.ArrayList(WireSpan).initCapacity(a, len_hint) catch unreachable,
            .indexes = std.ArrayList(WireIndex).initCapacity(a, len_hint) catch unreachable,
            .root = .{ .heap_end = 0, .len = 0 },
        };
    }

    pub fn deinit(self: *IndexNodeBuilder, a: std.mem.Allocator) void {
        self.heap.deinit(a);
        self.spans.deinit(a);
        self.indexes.deinit(a);
    }

    /// add appends one entry. `first` and `last` are the span's delta keys;
    /// both appends are copied into the heap, first then last.
    pub fn add(self: *IndexNodeBuilder, a: std.mem.Allocator, first: DeltaKey, last: DeltaKey, index: WireIndex) !void {
        if (first.append.len > std.math.maxInt(u16)) return error.PathTooLong;
        if (last.append.len > std.math.maxInt(u16)) return error.PathTooLong;
        try self.heap.appendSlice(a, first.append);
        try self.heap.appendSlice(a, last.append);
        try self.spans.append(a, .{
            .first = .{
                .path_len = @intCast(first.append.len),
                .path_backspace = first.backup,
                .end_at_delta = first.end_at_delta,
            },
            .last = .{
                .path_len = @intCast(last.append.len),
                .path_backspace = last.backup,
                .end_at_delta = last.end_at_delta,
            },
        });
        try self.indexes.append(a, index);
    }

    /// size returns the size in bytes of this node as it would be serialized,
    /// including the 32-bit root pointer and the trailing NodeRoot.
    pub fn size(self: IndexNodeBuilder) u32 {
        return @intCast(@sizeOf(u32) +
            self.heap.items.len +
            self.spans.items.len * @sizeOf(WireSpan) +
            self.indexes.items.len * @sizeOf(WireIndex) +
            @sizeOf(NodeRoot));
    }

    pub fn len(self: IndexNodeBuilder) u32 {
        return @intCast(self.spans.items.len);
    }

    /// node returns the in-progress IndexNode.
    /// Its buffers are valid until the next mutating call to IndexNodeBuilder.
    pub fn node(self: IndexNodeBuilder) IndexNode {
        return .{
            .heap = self.heap.items,
            .spans = self.spans.items,
            .indexes = self.indexes.items,
        };
    }

    /// vec returns the node as an ordered list of byte slices: root pointer,
    /// heap, spans, indexes, then the root block. Concatenating them in order
    /// produces the serialized form expected by IndexNode.init.
    pub fn vec(self: *IndexNodeBuilder) [5][]const u8 {
        self.root = .{
            .heap_end = @intCast(@sizeOf(u32) + self.heap.items.len),
            .len = self.len(),
        };
        self.root_offset = self.size() - @sizeOf(NodeRoot);
        return .{
            std.mem.asBytes(&self.root_offset),
            self.heap.items,
            std.mem.sliceAsBytes(self.spans.items),
            std.mem.sliceAsBytes(self.indexes.items),
            std.mem.asBytes(&self.root),
        };
    }
};

/// IndexNode contains index entries: a span (first/last key) and a child node
/// reference per entry. Its layout matches Node0 with WireSpan/WireIndex in
/// place of WireKey/WireValue and no is_exts bitstack.
pub const IndexNode = struct {
    heap: []const u8,
    spans: []align(1) const WireSpan,
    indexes: []align(1) const WireIndex,

    pub fn init(buf: []const u8) !IndexNode {
        if (buf.len < @sizeOf(u32) + @sizeOf(NodeRoot)) return error.ShortBuffer;
        const root_ptr = std.mem.readInt(u32, buf[0..4], .little);

        const root_buf = try slice(buf, root_ptr, @as(usize, root_ptr) + @sizeOf(NodeRoot));
        const root: *align(1) const NodeRoot = @ptrCast(root_buf.ptr);
        const heap_end = root.heap_end;
        const l = root.len;

        const span_beg = @as(usize, heap_end);
        const span_end = span_beg + @as(usize, l) * @sizeOf(WireSpan);
        const idx_beg = span_end;
        const idx_end = idx_beg + @as(usize, l) * @sizeOf(WireIndex);
        return .{
            .heap = try slice(buf, @sizeOf(u32), heap_end),
            .spans = bytesAsSlice(WireSpan, try slice(buf, span_beg, span_end)),
            .indexes = bytesAsSlice(WireIndex, try slice(buf, idx_beg, idx_end)),
        };
    }

    pub fn len(self: IndexNode) u32 {
        return @intCast(self.spans.len);
    }

    /// acc_keybytes accumulates the heap bytes of every span up to, but not
    /// including, idx. Each span contributes two strings (first then last).
    pub fn acc_keybytes(self: IndexNode, idx: u32) !u32 {
        if (idx > self.len()) return error.OutOfBounds;
        var acc: u32 = 0;
        for (self.spans[0..@as(usize, idx)]) |span| {
            acc = try addU32(acc, span.first.path_len);
            acc = try addU32(acc, span.last.path_len);
        }
        return acc;
    }

    /// get retrieves the entry at idx. acc_key_bytes can be null for the first
    /// span, but then must be provided for each span after.
    pub fn get(self: IndexNode, idx: u32, acc_key_bytes: ?u32) !struct { DeltaKey, DeltaKey, WireIndex, u32 } {
        if (idx >= self.len()) return error.OutOfBounds;
        if (idx > 0 and acc_key_bytes == null) return error.MustProvideAccKeyBytes;

        const span = self.spans[@as(usize, idx)];
        const first_len: u32 = span.first.path_len;
        const last_len: u32 = span.last.path_len;
        const begin: u32 = if (acc_key_bytes) |acc| acc else 0;
        const mid = try addU32(begin, first_len);
        const end = try addU32(mid, last_len);

        const first = DeltaKey{
            .append = try slice(self.heap, begin, mid),
            .backup = span.first.path_backspace,
            .end_at_delta = span.first.end_at_delta,
        };
        const last = DeltaKey{
            .append = try slice(self.heap, mid, end),
            .backup = span.last.path_backspace,
            .end_at_delta = span.last.end_at_delta,
        };
        return .{ first, last, self.indexes[@as(usize, idx)], end };
    }
};

test {
    _ = @import("node_test.zig");
}
