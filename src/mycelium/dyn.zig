const std = @import("std");
const stores = @import("stores");
const values = @import("values.zig");
const types = @import("types.zig");

/// Type is the tagged union discriminating the concrete mycelium type
/// representations loaded by `Type.init`.
pub const Type = union(enum) {
    type2: types.Type2,
    bit: types.Bit,
    array: types.Array,
    prog: types.Prog,
    ref: types.Ref,
    sum: []align(1) const values.AnyType,
    product: []align(1) const values.AnyType,
    list: types.List,
    lazy: types.Lazy,
    proc: types.Proc,
    tree: types.Tree,
    port: types.Port,
    distinct: types.Distinct,
    any_prog: types.AnyProg,
    any_type: types.AnyType,
    any_value: types.AnyValue,
    opaque_kind: void,

    /// sync copies this type descriptor's child types into `dst`.
    pub fn sync(self: Type, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        switch (self) {
            .type2, .bit, .prog, .any_prog, .any_type, .any_value, .opaque_kind => {},
            .array => |a| try a.sync(io, alloc, src, dst),
            .ref => |r| try r.sync(io, alloc, src, dst),
            .sum => |s| try types.syncSum(s, io, alloc, src, dst),
            .product => |p| try types.syncProduct(p, io, alloc, src, dst),
            .list => |l| try l.sync(io, alloc, src, dst),
            .lazy => |l| try l.sync(io, alloc, src, dst),
            .proc => |p| try p.sync(io, alloc, src, dst),
            .tree => |t| try t.sync(io, alloc, src, dst),
            .port => |p| try p.sync(io, alloc, src, dst),
            .distinct => |d| try d.sync(io, alloc, src, dst),
        }
    }

    /// syncValue copies every blob referenced by `value` (a raw payload of
    /// this type) into `dst`.
    pub fn syncValue(self: Type, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, value: []const u8) anyerror!void {
        switch (self) {
            .ref => |r| try r.syncValue(io, alloc, src, dst, std.mem.bytesToValue(stores.CID, value[0..32])),
            .list => |l| try l.syncValue(io, alloc, src, dst, .{
                .ref = .{ .cid = std.mem.bytesToValue(stores.CID, value[0..32]) },
                .len = std.mem.bytesToValue(u32, value[32..36]),
            }),
            .array => |a| try a.syncValue(io, alloc, src, dst, value),
            .sum => |s| try types.syncSumValue(s, io, alloc, src, dst, value),
            .product => |p| try types.syncProductValue(p, io, alloc, src, dst, value),
            .any_value => {
                const tight = comptime (@bitSizeOf(values.AnyValue) + 7) / 8;
                var av: values.AnyValue = std.mem.zeroes(values.AnyValue);
                @memcpy(std.mem.asBytes(&av)[0..tight], value[0..tight]);
                try av.sync(io, alloc, src, dst);
            },
            .any_type => {
                const tight = comptime (@bitSizeOf(values.AnyType) + 7) / 8;
                var at: values.AnyType = std.mem.zeroes(values.AnyType);
                @memcpy(std.mem.asBytes(&at)[0..tight], value[0..tight]);
                try at.sync(io, alloc, src, dst);
            },
            else => {},
        }
    }

    /// containsRefs reports whether a value of this type can reference blobs
    /// outside its own inline representation. Types whose syncValue is a no-op
    /// (bits, type2, opaque, prog, ports, &c) and arrays of such scalars cannot,
    /// so list/array element-wise syncing can skip them entirely.
    pub fn containsRefs(self: Type, io: std.Io, alloc: std.mem.Allocator, s: stores.RO) anyerror!bool {
        return switch (self) {
            .ref, .list, .sum, .product, .any_value => true,
            .array => |a| blk: {
                var elem_ty = try HeapType.init(io, alloc, s, a.elem);
                defer elem_ty.deinit();
                break :blk try elem_ty.x.containsRefs(io, alloc, s);
            },
            else => false,
        };
    }
};

/// HeapType is capable of representing any mycelium Type at runtime.
pub const HeapType = struct {
    alloc: std.heap.ArenaAllocator,
    at: values.AnyType,
    x: Type,

    pub fn init(io: std.Io, alloc: std.mem.Allocator, s: stores.RO, at: values.AnyType) !HeapType {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();

        const x: Type = switch (at.type2.code) {
            .TYPE2 => .{ .type2 = try loadCID(types.Type2, io, s, at.ref.cid) },
            .BIT => .{ .bit = try loadCID(types.Bit, io, s, at.ref.cid) },
            .ARRAY => .{ .array = try loadCID(types.Array, io, s, at.ref.cid) },
            .PROG => .{ .prog = try loadCID(types.Prog, io, s, at.ref.cid) },
            .REF => .{ .ref = try loadCID(types.Ref, io, s, at.ref.cid) },
            .SUM => blk: {
                const n = at.type2.data;
                const buf = try readAnyTypeSlice(io, arena.allocator(), s, at.ref.cid, n);
                break :blk .{ .sum = buf };
            },
            .PRODUCT => blk: {
                const n = at.type2.data;
                const buf = try readAnyTypeSlice(io, arena.allocator(), s, at.ref.cid, n);
                break :blk .{ .product = buf };
            },
            .LIST => .{ .list = try loadCID(types.List, io, s, at.ref.cid) },
            .LAZY => .{ .lazy = try loadCID(types.Lazy, io, s, at.ref.cid) },
            .PROC => .{ .proc = try loadCID(types.Proc, io, s, at.ref.cid) },
            .TREE => .{ .tree = try loadCID(types.Tree, io, s, at.ref.cid) },
            .PORT => .{ .port = try loadCID(types.Port, io, s, at.ref.cid) },
            .DISTINCT => .{ .distinct = try loadCID(types.Distinct, io, s, at.ref.cid) },
            // below here are empty types
            // TODO: should validate that the ref is zero.
            .ANY_PROG => .{ .any_prog = .{} },
            .ANY_TYPE => .{ .any_type = .{} },
            .ANY_VALUE => .{ .any_value = .{} },
            .OPAQUE => .{ .opaque_kind = {} },
        };

        return .{
            .alloc = arena,
            .at = at,
            .x = x,
        };
    }

    fn readAnyTypeSlice(io: std.Io, alloc: std.mem.Allocator, s: stores.RO, cid: stores.CID, n: u24) ![]align(1) values.AnyType {
        const tight = comptime (@bitSizeOf(values.AnyType) + 7) / 8;
        const raw = try alloc.alloc(u8, @as(usize, n) * tight);
        defer alloc.free(raw);
        const got = try s.get(io, cid, raw);
        if (got != raw.len) return error.ShortRead;

        const buf = try alloc.allocWithOptions(values.AnyType, n, std.mem.Alignment.@"1", null);
        for (0..n) |i| {
            var elem: values.AnyType = undefined;
            @memset(std.mem.asBytes(&elem), 0);
            @memcpy(std.mem.asBytes(&elem)[0..tight], raw[i * tight ..][0..tight]);
            buf[i] = elem;
        }
        return buf;
    }

    pub fn deinit(self: *HeapType) void {
        self.alloc.deinit();
    }

    pub fn as(self: HeapType, comptime T: type) T {
        switch (self.x) {
            .type2 => self.x.type2,
        }
    }

    /// sizeOf returns the size of an instance of the type, in bits.
    pub fn sizeOf(self: HeapType, io: std.Io, alloc: std.mem.Allocator, s: stores.RO) anyerror!types.Size {
        return switch (self.x) {
            .type2 => 32,
            .bit => 1,
            .array => |a| blk: {
                if (a.elem.ref.cid == 0) break :blk 0;
                var elem_ty = try HeapType.init(io, alloc, s, a.elem);
                defer elem_ty.deinit();
                break :blk a.len * (try elem_ty.sizeOf(io, alloc, s));
            },
            .prog => |p| 544 + (p.len * 32),
            .ref => 256,
            .sum => |elems| blk: {
                var max_bits: types.Size = 0;
                for (elems) |e| {
                    if (e.ref.cid == 0) continue;
                    var e_ty = try HeapType.init(io, alloc, s, e);
                    defer e_ty.deinit();
                    max_bits = @max(max_bits, try e_ty.sizeOf(io, alloc, s));
                }
                const tag_bits: types.Size = if (elems.len <= 1) 0 else blk2: {
                    var bits: usize = 1;
                    while ((@as(usize, 1) << @intCast(bits)) < elems.len) bits += 1;
                    break :blk2 @intCast(bits);
                };
                break :blk max_bits + tag_bits;
            },
            .product => |elems| blk: {
                var total: types.Size = 0;
                for (elems) |e| {
                    if (e.ref.cid == 0) continue;
                    var e_ty = try HeapType.init(io, alloc, s, e);
                    defer e_ty.deinit();
                    total += try e_ty.sizeOf(io, alloc, s);
                }
                break :blk total;
            },
            .list => 288,
            .lazy => 288,
            .proc => 288,
            .tree => 288,
            .port => 256,
            .distinct => |d| blk: {
                var base_ty = try HeapType.init(io, alloc, s, d.base);
                defer base_ty.deinit();
                break :blk try base_ty.sizeOf(io, alloc, s);
            },
            .any_prog => 288,
            .any_type => 288,
            .any_value => 544,
            .opaque_kind => 0,
        };
    }

    pub fn sync(self: HeapType, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        if (self.at.ref.cid != 0) try stores.copy(io, src, dst, self.at.ref.cid);
        try self.x.sync(io, alloc, src, dst);
    }
};

pub const Value = union(enum) {
    bit: values.Bit,
    array: []const u8,
    ref: values.Ref(values.Opaque),
    sum: []const u8,
    product: []const u8,
    list: values.List(values.Opaque),
    lazy: values.AnyProg,
    proc: values.AnyProg,
    prog: void,
    port: void,
    distinct: []const u8,
    tree: []const u8,
    any_prog: values.AnyProg,
    any_type: values.AnyType,
    any_value: values.AnyValue,
    type2: types.Type2,
    opaque_kind: []const u8,

    /// sync copies every blob this value depends on into `dst`. `ty` is the
    /// concrete type of this value (needed to interpret the erased
    /// array/sum/product/ref/list payloads).
    pub fn sync(self: Value, ty: Type, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        switch (self) {
            .bit, .type2, .opaque_kind, .port => {},
            .ref => |r| try ty.ref.syncValue(io, alloc, src, dst, r.cid),
            .list => |l| try ty.list.syncValue(io, alloc, src, dst, l),
            .array => |p| try ty.array.syncValue(io, alloc, src, dst, p),
            .sum => |p| try types.syncSumValue(ty.sum, io, alloc, src, dst, p),
            .product => |p| try types.syncProductValue(ty.product, io, alloc, src, dst, p),
            .lazy, .proc, .any_prog => |ap| try ap.sync(io, src, dst),
            .any_type => |at| try at.sync(io, alloc, src, dst),
            .any_value => |av| try av.sync(io, alloc, src, dst),
            // A Distinct value is a raw blob over its base type; whether it
            // carries nested references is decided by the base type, which
            // syncs itself (and is not declared to containRefs). For now the
            // blob copies through.
            .distinct => |p| {
                _ = p;
            },
            .prog, .tree => @panic("TODO: dyn.Value.sync for this kind"),
        }
    }
};

pub const HeapValue = struct {
    arena: std.heap.ArenaAllocator,
    av: values.AnyValue,
    ty: HeapType,
    x: Value,

    pub fn init(io: std.Io, alloc: std.mem.Allocator, s: stores.RO, av: values.AnyValue) !HeapValue {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();

        var ty = try HeapType.init(io, alloc, s, av._type);
        errdefer ty.deinit();

        const x: Value = switch (ty.x) {
            .bit => blk: {
                var b: [1]u8 = .{0};
                _ = try s.get(io, av.ref.cid, &b);
                break :blk .{ .bit = @as(u1, @truncate(b[0])) };
            },
            .array => .{ .array = try loadBlob(io, s, arena.allocator(), av.ref.cid) },
            .ref => blk: {
                const r = try loadCID(values.Ref(values.Opaque), io, s, av.ref.cid);
                break :blk .{ .ref = r };
            },
            .sum => .{ .sum = try loadBlob(io, s, arena.allocator(), av.ref.cid) },
            .product => .{ .product = try loadBlob(io, s, arena.allocator(), av.ref.cid) },
            .list => .{ .list = try loadCID(values.List(values.Opaque), io, s, av.ref.cid) },
            .lazy => .{ .lazy = try loadCID(values.AnyProg, io, s, av.ref.cid) },
            .proc => .{ .proc = try loadCID(values.AnyProg, io, s, av.ref.cid) },
            .prog => @panic("TODO: dyn.Value.init for prog"),
            .port => blk: {
                // A port is a self-contained token; load (and discard) it so
                // the value is materializable for sync/print.
                var buf: [32]u8 = undefined;
                _ = try s.get(io, av.ref.cid, &buf);
                break :blk .{ .port = {} };
            },
            .distinct => .{ .distinct = try loadBlob(io, s, arena.allocator(), av.ref.cid) },
            .tree => @panic("TODO: dyn.Value.init for tree"),
            .any_prog => .{ .any_prog = try loadCID(values.AnyProg, io, s, av.ref.cid) },
            .any_type => .{ .any_type = try loadCID(values.AnyType, io, s, av.ref.cid) },
            .any_value => .{ .any_value = try loadCID(values.AnyValue, io, s, av.ref.cid) },
            .type2 => .{ .type2 = try loadCID(types.Type2, io, s, av.ref.cid) },
            .opaque_kind => .{ .opaque_kind = try loadBlob(io, s, arena.allocator(), av.ref.cid) },
        };

        return .{
            .arena = arena,
            .av = av,
            .ty = ty,
            .x = x,
        };
    }

    pub fn deinit(self: *HeapValue) void {
        self.ty.deinit();
        self.arena.deinit();
    }

    pub fn sync(self: HeapValue, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        if (self.av.ref.cid != 0) try stores.copy(io, src, dst, self.av.ref.cid);
        try self.ty.sync(io, alloc, src, dst);
        try self.x.sync(self.ty.x, io, alloc, src, dst);
    }
};

// load loads a CID directly.
fn loadCID(comptime T: type, io: std.Io, s: stores.RO, cid: stores.CID) !T {
    var x: T = undefined;
    const bytes = values.asBytes(T, &x);
    const n = try s.get(io, cid, bytes);
    if (n < bytes.len) return error.ShortRead;
    return x;
}

fn loadBlob(io: std.Io, s: stores.RO, arena_alloc: std.mem.Allocator, cid: stores.CID) ![]u8 {
    var stack: [stores.MAX_BLOB_SIZE]u8 = undefined;
    const n = try s.get(io, cid, &stack);
    const buf = try arena_alloc.alloc(u8, n);
    @memcpy(buf, stack[0..n]);
    return buf;
}
