const std = @import("std");
const stores = @import("stores");
const I = @import("isa.zig").I;
const values = @import("values.zig");
const dyn = @import("dyn.zig");

pub const BIT_TYPE_BITS = 0;
pub const ARRAY_TYPE_BITES = values.ANY_VALUE_BITS + values.SIZE_BITS;

const Opaque = anyopaque;

pub const TypeCode = enum(u8) {
    TYPE2 = 0,
    BIT = 1,
    ARRAY = 2,
    PROG = 3,
    REF = 4,
    SUM = 5,
    PRODUCT = 6,
    LIST = 7,
    LAZY = 8,
    PROC = 9,
    TREE = 10,
    PORT = 11,
    DISTINCT = 12,
    ANY_PROG = 13,
    ANY_TYPE = 14,
    ANY_VALUE = 15,

    OPAQUE = 255,
};

// Type2 is the type of a type in Mycelium.
pub const Type2 = packed struct(u32) {
    code: TypeCode,
    data: u24 = 0,

    pub const mtype: dyn.Type = .{ .type2 = _Type2 };

    pub const Opaque: Type2 = .{ .code = TypeCode.OPAQUE };

    pub const _Type2: Type2 = .{ .code = TypeCode.TYPE2 };

    pub const Bit: Type2 = .{ .code = TypeCode.BIT };

    pub const Array: Type2 = .{ .code = TypeCode.ARRAY };

    pub const List: Type2 = .{ .code = TypeCode.LIST };

    pub const Ref: Type2 = .{ .code = TypeCode.REF };

    pub fn Sum(len: u24) Type2 {
        return .{ .code = TypeCode.SUM, .data = len };
    }

    pub fn Product(len: u24) Type2 {
        return .{ .code = TypeCode.PRODUCT, .data = len };
    }

    pub const Prog: Type2 = .{ .code = TypeCode.PROG };

    pub const Lazy = .{ .code = TypeCode.LAZY };

    pub const Proc = .{ .code = TypeCode.PROC };

    pub const Tree: Type2 = .{ .code = TypeCode.TREE };

    pub const Distinct: Type2 = .{ .code = TypeCode.DISTINCT };

    pub const Port: Type2 = .{ .code = TypeCode.PORT };

    pub const AnyProg: Type2 = .{ .code = TypeCode.ANY_PROG };

    pub const AnyType: Type2 = .{ .code = TypeCode.ANY_TYPE };

    pub const AnyValue: Type2 = .{ .code = TypeCode.ANY_VALUE };
};

/// Bit is the type of a Bit;
pub const Bit = packed struct {
    pub const mtype: dyn.Type = .{ .type2 = Type2.Bit };
};

pub const Array = packed struct {
    elem: values.AnyType,
    len: u32,

    pub const mtype: dyn.Type = .{ .type2 = Type2.Array };

    pub fn init(elem: dyn.Type, len: u32) Array {
        var s = stores.Null;
        const elemAT = values.AnyType.init(undefined, s.wo(), elem);
        return .{ .elem = elemAT, .len = len };
    }

    pub fn sync(self: Array, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.elem.sync(io, alloc, src, dst);
    }

    pub fn syncValue(self: Array, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, value: []const u8) anyerror!void {
        if (self.elem.ref.cid == 0) return;
        var elem_ty = try dyn.HeapType.init(io, alloc, src, self.elem);
        defer elem_ty.deinit();
        const elem_bits = try elem_ty.sizeOf(io, alloc, src);
        if (elem_bits == 0) return;
        for (0..self.len) |i| {
            const elem = try sliceBits(alloc, value, @as(usize, i) * elem_bits, elem_bits);
            defer alloc.free(elem);
            try elem_ty.x.syncValue(io, alloc, src, dst, elem);
        }
    }
};

pub const Prog = packed struct(u32) {
    len: u31,
    has_data: bool,

    pub const mtype: dyn.Type = .{ .type2 = Type2.Prog };

    pub fn sizeOf(self: Prog) u32 {
        AnyValue.sizeOf() + (self.len * 32);
    }
};

/// Ref is the type of a Ref
pub const Ref = packed struct {
    elem: values.AnyType,

    pub const mtype: dyn.Type = .{ .type2 = Type2.Ref };

    pub fn sync(self: Ref, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.elem.sync(io, alloc, src, dst);
    }

    pub fn syncValue(self: Ref, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, cid: stores.CID) anyerror!void {
        if (cid == 0) return;
        if (self.elem.ref.cid == 0) {
            try stores.copy(io, src, dst, cid);
            return;
        }
        const pointee = values.AnyValue{ .ref = .{ .cid = cid }, ._type = self.elem };
        try pointee.sync(io, alloc, src, dst);
    }
};

pub const List = packed struct {
    elem: values.AnyType,

    pub const mtype: dyn.Type = .{ .type2 = Type2.List };

    pub fn sync(self: List, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.elem.sync(io, alloc, src, dst);
    }

    pub fn syncValue(self: List, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, list: values.List(values.Opaque)) anyerror!void {
        if (list.ref.cid == 0) return;
        var cids = [_]stores.CID{list.ref.cid};
        if (try dst.exists(io, &cids)) return;
        if (self.elem.ref.cid != 0) {
            var elem_ty = try dyn.HeapType.init(io, alloc, src, self.elem);
            defer elem_ty.deinit();
            const elem_bits = try elem_ty.sizeOf(io, alloc, src);
            if (elem_bits != 0) {
                // Elements are packed back-to-back at byte granularity, so use
                // the byte size (not the bit size) to locate each element.
                const elem_bytes = (elem_bits + 7) / 8;
                const buf = try alloc.alloc(u8, @as(usize, list.len) * elem_bytes);
                defer alloc.free(buf);
                _ = try src.get(io, list.ref.cid, buf);
                for (0..list.len) |i| {
                    const elem = buf[@as(usize, i) * elem_bytes ..][0..elem_bytes];
                    try elem_ty.x.syncValue(io, alloc, src, dst, elem);
                }
            }
        }
        try stores.copy(io, src, dst, list.ref.cid);
    }
};

/// Sum is the type of a sum value
pub fn Sum(comptime n: u32) type {
    return packed struct {
        fields: values.Array(values.AnyType, n),
        pub const mtype: dyn.Type = .{ .type2 = Type2.Sum(@intCast(n)) };

        pub fn init(fields: [n]values.AnyType) @This() {
            return .{ .fields = values.Array(values.AnyType, n).init(fields) };
        }
    };
}

/// Product is the type of a product value
pub fn Product(comptime n: u32) type {
    return packed struct {
        fields: values.Array(values.AnyType, n),
        pub const mtype: dyn.Type = .{ .type2 = Type2.Product(@intCast(n)) };

        pub fn init(fields: [n]values.AnyType) @This() {
            return .{ .fields = values.Array(values.AnyType, n).init(fields) };
        }
    };
}

pub fn syncSum(self: []align(1) const values.AnyType, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
    for (self) |e| try e.sync(io, alloc, src, dst);
}

pub fn syncProduct(self: []align(1) const values.AnyType, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
    for (self) |e| try e.sync(io, alloc, src, dst);
}

pub fn syncSumValue(self: []align(1) const values.AnyType, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, value: []const u8) anyerror!void {
    var max_bits: usize = 0;
    for (self) |e| {
        if (e.ref.cid == 0) continue;
        var e_ty = try dyn.HeapType.init(io, alloc, src, e);
        defer e_ty.deinit();
        max_bits = @max(max_bits, try e_ty.sizeOf(io, alloc, src));
    }
    const tag_bits: usize = if (self.len <= 1) 0 else blk: {
        var bits: usize = 1;
        while ((@as(usize, 1) << @intCast(bits)) < self.len) bits += 1;
        break :blk bits;
    };
    const tag: usize = if (tag_bits == 0) 0 else @intCast(readBits(value, max_bits, tag_bits));
    if (tag >= self.len) return;
    if (self[tag].ref.cid == 0) return;
    var active_ty = try dyn.HeapType.init(io, alloc, src, self[tag]);
    defer active_ty.deinit();
    const bits = try active_ty.sizeOf(io, alloc, src);
    const elem = try sliceBits(alloc, value, 0, bits);
    defer alloc.free(elem);
    try active_ty.x.syncValue(io, alloc, src, dst, elem);
}

pub fn syncProductValue(self: []align(1) const values.AnyType, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, value: []const u8) anyerror!void {
    var off: usize = 0;
    for (self) |e| {
        const bits: usize = blk: {
            if (e.ref.cid != 0) {
                var e_ty = try dyn.HeapType.init(io, alloc, src, e);
                defer e_ty.deinit();
                const b = try e_ty.sizeOf(io, alloc, src);
                const elem = try sliceBits(alloc, value, off, b);
                defer alloc.free(elem);
                try e_ty.x.syncValue(io, alloc, src, dst, elem);
                break :blk b;
            }
            break :blk structuralBits(e.type2);
        };
        off += bits;
    }
}

pub const Lazy = packed struct {
    out: values.AnyType,

    pub const mtype: dyn.Type = .{ .type2 = Type2.Lazy };

    pub fn sizeOf() u32 {
        return @bitSizeOf(values.Lazy);
    }

    pub fn sync(self: Lazy, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.out.sync(io, alloc, src, dst);
    }
};

pub const Proc = packed struct {
    in: values.AnyType,
    out: values.AnyType,

    pub const mtype: dyn.Type = .{ .type2 = Type2{ .code = TypeCode.PROC } };

    pub fn sizeOf() u32 {
        return @bitSizeOf(values.Proc);
    }

    pub fn sync(self: Proc, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.in.sync(io, alloc, src, dst);
        try self.out.sync(io, alloc, src, dst);
    }
};

pub const Tree = packed struct {
    node: values.AnyType,

    pub const mtype: dyn.Type = .{ .type2 = Type2.Tree };

    pub fn sync(self: Tree, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.node.sync(io, alloc, src, dst);
    }
};

pub const Port = packed struct {
    sample: values.AnyType = undefined,
    tell: values.AnyType = undefined,
    req: values.AnyType,
    resp: values.AnyType,

    pub const mtype: dyn.Type = .{ .type2 = Type2.Port };

    pub fn sync(self: Port, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.sample.sync(io, alloc, src, dst);
        try self.tell.sync(io, alloc, src, dst);
        try self.req.sync(io, alloc, src, dst);
        try self.resp.sync(io, alloc, src, dst);
    }
};

pub const Distinct = packed struct {
    base: values.AnyType, // base is the underlying type that dictates behavior
    mark: values.AnyValue, // mark is a arbitrary distinction.

    pub const mtype: dyn.Type = .{ .type2 = Type2.Distinct };

    pub fn sizeOf(self: Distinct) u32 {
        return self.base.sizeOf();
    }

    pub fn sync(self: Distinct, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        try self.base.sync(io, alloc, src, dst);
        try self.mark.sync(io, alloc, src, dst);
    }
};

pub const AnyProg = packed struct {
    pub const mtype: dyn.Type = .{ .type2 = Type2.AnyProg };

    pub fn sizeOf() u32 {
        Ref.sizeOf + 32;
    }
};

// AnyTypeType is the type of AnyType
pub const AnyType = packed struct {
    pub const mtype: dyn.Type = .{ .type2 = Type2.AnyType };

    pub fn sizeOf() u32 {
        Ref.sizeOf + 32;
    }
};

// AnyValueType is the type of AnyValue
pub const AnyValue = packed struct {
    pub const mtype: dyn.Type = .{ .type2 = Type2.AnyValue };

    pub fn sizeOf() u32 {
        Ref.sizeOf * 2 + Type2.sizeOf;
    }
};

pub fn is_type(T: type) bool {
    if (T == Bit) return true;
    if (T == Array) return true;
    if (T == Ref) return true;
    if (T == Sum) return true;
    if (T == List) return true;
    if (T == Lazy) return true;
    if (T == Proc) return true;
    if (T == Tree) return true;
    if (T == Port) return true;
    if (T == AnyProg) return true;
    if (T == AnyType) return true;
    if (T == AnyValue) return true;
    return false;
}

// post posts a type, erroring if T is not a type.
// values.post works in strictly more cases, and should be preffered.
pub fn post(comptime T: type, io: std.Io, s: stores.WO, x: T) !values.Ref(values.Opaque) {
    var x2 = x;
    const cid = try s.post(io, @as([]u8, values.asBytes(T, &x2)));
    return .{ .cid = cid };
}

pub fn get(comptime T: type, s: stores.WO, ref: Ref) !T {
    if (!is_type(T)) {
        @compileError("not a type");
    }
    try values.get(T, s, ref);
}

// readBits extracts `bit_count` bits starting at `bit_offset` from `value`
// as a little-endian unsigned integer.
fn readBits(value: []const u8, bit_offset: usize, bit_count: usize) u256 {
    var out: u256 = 0;
    for (0..bit_count) |i| {
        const si = bit_offset + i;
        const bit: u256 = (value[si / 8] >> @intCast(si % 8)) & 1;
        out |= bit << @intCast(i);
    }
    return out;
}

// sliceBits copies `bit_count` bits starting at `bit_offset` from `value`
// into a freshly allocated byte buffer (little-endian, zero-padded).
fn sliceBits(alloc: std.mem.Allocator, value: []const u8, bit_offset: usize, bit_count: usize) ![]u8 {
    const out = try alloc.alloc(u8, (bit_count + 7) / 8);
    @memset(out, 0);
    for (0..bit_count) |i| {
        const si = bit_offset + i;
        const bit: u8 = (value[si / 8] >> @intCast(si % 8)) & 1;
        out[i / 8] |= bit << @intCast(i % 8);
    }
    return out;
}

// structuralBits returns the bit width of a type with no stored descriptor
// (ref.cid == 0). Only leaf types need this for offset arithmetic in packed
// composites; dependency-bearing types always have a stored descriptor.
fn structuralBits(type2: Type2) usize {
    return switch (type2.code) {
        .BIT => 1,
        .REF, .PORT => 256,
        .LIST, .LAZY, .PROC, .ANY_PROG, .ANY_TYPE, .TREE => 288,
        .ANY_VALUE => 544,
        .TYPE2 => 32,
        else => 0,
    };
}
