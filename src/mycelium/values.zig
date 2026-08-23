const types = @import("types.zig");
const isa = @import("isa.zig");
const std = @import("std");

pub const CID = @import("stores").CID;

pub const Opaque = anyopaque;

// Bit is the atomic mycelium Value.
pub const Bit = u1;

// Array produces a type capable of holding a mycelium Array.
pub fn Array(comptime T: type, n: comptime_int) type {
    if (!isValue(T)) {
        @compileError(std.fmt.comptimePrint("cannot have array of non-value {}", .{T}));
    }
    if (T == u1) {
        return @Int(.unsigned, n);
    }
    return packed struct(@Int(.unsigned, n * @bitSizeOf(T))) {
        slots: @Int(.unsigned, n * @bitSizeOf(T)),

        pub const elem = T;
        pub const len: u32 = n;

        pub const mtype: dyn.Type = .{ .array = types.Array{ .elem = AnyType.comptimeInit(T), .len = @intCast(n) } };

        pub fn init(slots: [n]T) @This() {
            const Raw = @Int(.unsigned, @bitSizeOf(T));
            const Slots = @Int(.unsigned, n * @bitSizeOf(T));
            var acc: Slots = 0;
            inline for (slots, 0..) |slot, i| {
                acc |= @as(Slots, @as(Raw, @bitCast(slot))) << @intCast(i * @bitSizeOf(T));
            }
            return .{ .slots = acc };
        }

        pub fn sync(self: @This(), io: std.Io, src: stores.RO, dst: stores.WO) anyerror!void {
            if (T == u1) return;
            const bs = comptime @bitSizeOf(T);
            inline for (0..n) |i| {
                const Raw = @Int(.unsigned, bs);
                const bits: Raw = @truncate(self.slots >> @intCast(i * bs));
                try sync_value(T, io, src, dst, @bitCast(bits));
            }
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

pub const Byte = Array(Bit, 8);

comptime {
    assertBitSize(Array(Bit, 3), 3);
    assertBitSize(Array(Bit, 1), 1);
    assertBitSize(Array(Byte, 1), 8);
}

// Prog is the type of a program
pub fn Prog(comptime n: u32) type {
    return struct {
        /// data is data available to the function.
        data: AnyValue,
        code: Array(isa.I, n),

        pub const len: u32 = n;
        pub const mtype: dyn.Type = .{ .prog = types.Prog{ .len = n, .has_data = true } };

        pub fn sync(self: @This(), io: std.Io, src: stores.RO, dst: stores.WO) anyerror!void {
            try self.data.sync(io, src, dst);
        }

        // asBytes is needed because this is not a packed struct
        // will be able to remove once "no arrays in packed structs is fixed"
        pub fn asBytes(self: *const Prog) []const u8 {
            return std.mem.asBytes(self);
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

pub fn Ref(comptime T: type) type {
    if (T != Opaque and !isValue(T)) {
        @compileError(std.fmt.comptimePrint("cannot have ref to non-value {any}", .{T}));
    }
    return packed struct(u256) {
        cid: u256,

        pub const elem = T;
        pub const mtype: dyn.Type = .{ .ref = types.Ref{ .elem = AnyType.comptimeInit(T) } };

        pub fn init(io: std.Io, dst: stores.WO, x: T) !@This() {
            return post(T, io, dst, x);
        }

        pub fn sync(self: @This(), io: std.Io, src: stores.RO, dst: stores.WO) anyerror!void {
            const val = try load(elem, io, src, self);
            try sync_value(elem, io, src, dst, val);
            try stores.copy(io, src, dst, self.cid);
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

// Sum return a mycelium Sum type
pub fn Sum(comptime _fields: []const type) type {
    var max_field_bits: u32 = 0;
    for (_fields) |field| {
        max_field_bits = @max(max_field_bits, @bitSizeOf(field));
    }
    const tag_bits: u32 = if (_fields.len <= 1) 0 else blk: {
        var bits: u32 = 1;
        while ((@as(u32, 1) << bits) < _fields.len) bits += 1;
        break :blk bits;
    };
    const dataType = @Int(.unsigned, max_field_bits);
    const tagType = @Int(.unsigned, tag_bits);
    const total_bits = max_field_bits + tag_bits;

    return packed struct(@Int(.unsigned, total_bits)) {
        data: dataType,
        tag: tagType,

        pub const fields = _fields;
        pub const mtype: dyn.Type = .{ .sum = childAnyTypes(_fields) };

        pub fn init(comptime T: type, comptime idx: tagType, x: T) @This() {
            inline for (_fields, 0..) |f, i| {
                if (idx == i) if (f != T) @compileError(std.fmt.comptimePrint("set: {} WANT:{} HAVE:{}", .{ i, f, T }));
            }
            if (comptime @bitSizeOf(T) == 0) {
                return .{ .tag = idx, .data = 0 };
            }
            const srcInt = @Int(.unsigned, @bitSizeOf(T));
            const xbits = @as(srcInt, @bitCast(x));
            const data: dataType = @as(dataType, xbits);
            return .{ .tag = idx, .data = data };
        }

        pub fn field(self: @This(), comptime i: comptime_int) fields[i] {
            const ty = fields[i];
            return @as(ty, self.data);
        }

        pub fn sync(self: @This(), io: std.Io, src: stores.RO, dst: stores.WO) anyerror!void {
            inline for (_fields, 0..) |T, i| {
                if (self.tag == i) {
                    if (comptime @bitSizeOf(T) == 0) continue;
                    const Raw = @Int(.unsigned, @bitSizeOf(T));
                    const val: T = @bitCast(@as(Raw, @truncate(self.data)));
                    try sync_value(T, io, src, dst, val);
                }
            }
        }

        fn isValue() isValuePrivate {}
    };
}

pub fn Product(comptime _fields: []const type) type {
    @setEvalBranchQuota(1_000_000);
    comptime var bitlen = 0;
    for (_fields) |field| {
        bitlen += @bitSizeOf(field);
    }
    const field_names = comptime blk: {
        var names: [_fields.len][]const u8 = undefined;
        for (0.._fields.len) |i| {
            names[i] = std.fmt.comptimePrint("{d}", .{i});
        }
        break :blk names;
    };
    const field_types = comptime blk: {
        var ftypes: [_fields.len]type = undefined;
        for (_fields, 0..) |field, i| {
            ftypes[i] = field;
        }
        break :blk ftypes;
    };
    const field_attrs: [_fields.len]std.lang.Type.Struct.FieldAttributes = @splat(.{});
    const Inner = @Struct(.@"packed", @Int(.unsigned, bitlen), &field_names, &field_types, &field_attrs);
    return packed struct {
        data: Inner,

        pub const fields = _fields;
        pub const mtype: dyn.Type = .{ .product = childAnyTypes(_fields) };

        pub fn sync(self: @This(), io: std.Io, src: stores.RO, dst: stores.WO) anyerror!void {
            inline for (_fields, 0..) |T, i| {
                const fname = comptime std.fmt.comptimePrint("{d}", .{i});
                try sync_value(T, io, src, dst, @field(self.data, fname));
            }
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

pub fn List(comptime T: type) type {
    assertIsValue(T);
    return packed struct {
        ref: Ref(Opaque),
        len: u32,

        pub const elem = T;

        pub const mtype: dyn.Type = .{ .list = types.List{ .elem = AnyType.comptimeInit(T) } };

        pub fn init(io: std.Io, wo: stores.WO, items: []const T) !@This() {
            if (items.len > std.math.maxInt(u32)) return error.ListTooLong;
            const bits = @bitSizeOf(T);
            const total_bytes = (items.len * bits + 7) / 8;
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(std.heap.page_allocator);
            try buf.ensureTotalCapacity(std.heap.page_allocator, total_bytes);
            for (0..total_bytes) |_| buf.appendAssumeCapacity(0);
            for (items, 0..) |item, i| {
                var m = item;
                const elem_bytes = asBytes(T, &m);
                const base = i * bits;
                for (0..bits) |bit| {
                    const src_byte = elem_bytes[bit / 8];
                    const v = (src_byte >> @intCast(bit % 8)) & 1;
                    if (v == 1) {
                        const dst = base + bit;
                        buf.items[dst / 8] |= @as(u8, 1) << @intCast(dst % 8);
                    }
                }
            }
            const cid = try wo.post(io, buf.items);
            return .{ .ref = .{ .cid = cid }, .len = @intCast(items.len) };
        }

        pub fn sync(self: @This(), io: std.Io, src: stores.RO, dst: stores.WO) anyerror!void {
            if (self.ref.cid != 0) try stores.copy(io, src, dst, self.ref.cid);
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

/// String is a list of bytes
pub const String = List(u8);

/// Unit is the empty product.
pub const Unit = Product(&.{});

pub fn Lazy(comptime T: type) type {
    return packed struct {
        prog: AnyProg,

        pub const elem = T;

        pub fn sync(self: @This(), io: std.Io, src: stores.RO, dst: stores.WO) anyerror!void {
            try self.prog.sync(io, src, dst);
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

pub fn Proc(comptime _in: type, comptime _out: type) type {
    return packed struct {
        prog: AnyProg,

        pub const in = _in;
        pub const out = _out;

        pub const mtype: dyn.Type = .{ .proc = types.Proc{
            .in = AnyType.comptimeInit(_in),
            .out = AnyType.comptimeInit(_out),
        } };

        pub fn sync(self: @This(), io: std.Io, src: stores.RO, dst: stores.WO) anyerror!void {
            try self.prog.sync(io, src, dst);
        }

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

pub fn Port(comptime _samp: type, comptime _tell: type, comptime _req: type, comptime _resp: type) type {
    return packed struct {
        token: u256,

        const samp = _samp;
        const tell = _tell;
        const req = _req;
        const resp = _resp;

        pub const mtype: dyn.Type = .{ .port = types.Port{
            .sample = AnyType.comptimeInit(_samp),
            .tell = AnyType.comptimeInit(_tell),
            .req = AnyType.comptimeInit(_req),
            .resp = AnyType.comptimeInit(_resp),
        } };

        pub fn sync(_: @This(), _: std.Io, _: stores.RO, _: stores.WO) anyerror!void {}

        pub fn isValue() isValuePrivate {
            return .{};
        }
    };
}

pub const AnyProg = packed struct {
    ref: Ref(Opaque),
    len: u31,
    has_data: bool,

    pub const mtype: dyn.Type = .{ .any_prog = types.AnyProg{} };

    pub fn sync(self: AnyProg, io: std.Io, src: stores.RO, dst: stores.WO) anyerror!void {
        if (self.ref.cid != 0) try stores.copy(io, src, dst, self.ref.cid);
    }

    pub fn isValue() isValuePrivate {
        return .{};
    }
};

/// the zero value for AnyType is a self reference to the
/// closest containing Tree.
/// This is what allows recursive types.
pub fn Self() AnyType {
    return .{ .ref = .{ .cid = 0 }, .type2 = types.Type2.AnyValue }; // TODO: Or 0 for Type2?
}

pub const AnyType = packed struct {
    ref: Ref(Opaque),
    type2: types.Type2,

    pub fn init(comptime T: type, io: std.Io, s: stores.WO, x: T) !AnyType {
        const ref = try types.post(T, io, s, x);
        return .{ .ref = ref, .type2 = type2Of(T) };
    }

    /// comptimeInit computes the canonical AnyType descriptor for the comptime
    /// type `T` using a comptime Null store, so the returned AnyType carries a
    /// real content-addressed ref without runtime IO.
    pub fn comptimeInit(comptime T: type) AnyType {
        return anyTypeOf(T, undefined, stores.Null.wo()) catch unreachable;
    }

    pub const mtype: dyn.Type = .{ .any_type = types.AnyType{} };

    pub fn sync(self: AnyType, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        if (self.ref.cid == 0) return;
        var cids = [_]stores.CID{self.ref.cid};
        if (try dst.exists(io, &cids)) return;
        var x = try dyn.HeapType.init(io, alloc, src, self);
        defer x.deinit();
        try x.sync(io, alloc, src, dst);
    }

    // isSelf returns true if this type is a self reference.
    pub fn isSelf(self: AnyType) bool {
        return self.ref != .{};
    }

    pub fn isValue() isValuePrivate {
        return .{};
    }
};

pub const AnyValue = packed struct {
    ref: Ref(Opaque),
    _type: AnyType,

    pub const mtype: dyn.Type = .{ .any_value = types.AnyValue{} };

    pub fn init(comptime T: type, io: std.Io, s: stores.WO, x: T) !AnyValue {
        const at = try anyTypeOf(T, io, s);
        const ref = try post(T, io, s, x);
        return .{ .ref = .{ .cid = ref.cid }, ._type = at };
    }

    pub fn sync(self: AnyValue, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) anyerror!void {
        if (self.ref.cid == 0) return;
        var cids = [_]stores.CID{self.ref.cid};
        if (try dst.exists(io, &cids)) return;
        var val = try dyn.HeapValue.init(io, alloc, src, self);
        defer val.deinit();
        try val.sync(io, alloc, src, dst);
    }

    pub fn isValue() isValuePrivate {
        return .{};
    }
};

comptime {
    assertBitSize(AnyProg, (256 + 32));
    assertBitSize(AnyValue, 256 + 256 + 32);
    assertBitSize(AnyType, 256 + 32);
}

/// Comptime assertion that `T` is exactly `bits` bits wide.
fn assertBitSize(comptime T: type, comptime bits: comptime_int) void {
    if (@bitSizeOf(T) != bits) {
        @compileError("expected " ++ @typeName(T) ++ " to be " ++ std.fmt.comptimePrint("{d}", .{bits}) ++ " bits, got " ++ std.fmt.comptimePrint("{d}", .{@bitSizeOf(T)}) ++ " bits");
    }
}

// isValuePrivate is the return type of the isValue method
// used for structs and unions which are already mycelium values.
const isValuePrivate = struct {};

/// isValue returns true if this zig type was created by
/// one of the functions in this file.
pub inline fn isValue(T: type) bool {
    if (T == anyopaque) return true;
    const type_info = @typeInfo(T);
    return switch (type_info) {
        .int => true,
        .array => |arr| isValue(arr.child),
        .void => true,
        .@"struct" => hasMethodReturning(T, "isValue", isValuePrivate),
        .@"union" => hasMethodReturning(T, "isValue", isValuePrivate),

        else => false,
    };
}

inline fn assertIsValue(comptime T: type) void {
    if (!isValue(T)) @compileError(std.fmt.comptimePrint("{} is not a mycelium value", .{T}));
}

/// Returns true if `T` has a function declaration named `name`
/// whose return type is exactly `ret`.
inline fn hasMethodReturning(comptime T: type, comptime name: []const u8, comptime ret: type) bool {
    if (!@hasDecl(T, name)) return false;

    const decl = @field(T, name);
    const info = @typeInfo(@TypeOf(decl));
    if (info != .@"fn") return false;

    // return_type is `?type`; coerce `ret` to `?type` so a `null`
    // return (noreturn) just compares unequal instead of failing to compile.
    return info.@"fn".return_type == @as(?type, ret);
}

// toBytes converts Value x, of a type defined in this file to an array of u8.
fn toBytes(comptime T: type, bitlen: comptime_int, x: T) [bitlen]u8 {
    if (@hasDecl(T, "toBytes")) {
        return x.toBytes();
    }
    switch (T) {
        else => @compileError(std.fmt.comptimePrint("toBytes on unsupported type {v}", T)),
    }
}

fn fromBytes(comptime T: type, data: []const u8) !T {
    if (@hasDecl(T, "fromBytes")) {
        return T.fromBytes(data);
    }
    switch (T) {
        else => @compileError(std.fmt.comptimePrint("toBytes on unsupported type {v}", T)),
    }
}

const stores = @import("stores");

/// asBytes is just std.mem.asBytes, but correct for packed structs.
pub fn asBytes(comptime T: type, x: *T) *[byteSizeOf(T)]u8 {
    const rem = @bitSizeOf(T) % 8;
    if (rem != 0) {
        const p: [*]u8 = @ptrCast(x);
        const mask: u8 = @as(u8, (@as(u16, 1) << @intCast(rem)) - 1);
        p[byteSizeOf(T) - 1] &= mask; // zero the bit-padding in the last byte
    }
    return @ptrCast(x);
}

fn byteSizeOf(comptime T: type) comptime_int {
    return divCeil(@bitSizeOf(T), 8);
}

fn divCeil(x: comptime_int, q: comptime_int) comptime_int {
    var ret = x / q;
    if (x % q != 0) {
        ret = ret + 1;
    }
    return ret;
}

// post writes a mycelium Value to the store. Content-addressing (CIDs)
// is deterministic because mycelium value types are packed (no padding)
// and the high bits of the final byte are masked off by asBytes.
pub fn post(T: type, io: std.Io, s: stores.WO, x: T) !Ref(T) {
    var x2 = x;
    if (!isValue(T)) return error.NotAMyceliumValue;
    const cid = try s.post(io, @as([]u8, asBytes(T, &x2)));
    return Ref(T){ .cid = cid };
}

// load retrieves a mycelium Value from the store.
// load calls std.mem.asBytes to copy data from the ref into
// a new instance of T.
pub fn load(T: type, io: std.Io, s: stores.RO, ref: Ref(T)) !T {
    if (!isValue(T)) return error.NotAMyceliumValue;
    var ret: T = undefined;
    _ = try s.get(io, ref.cid, @as([]u8, asBytes(T, &ret)));
    return ret;
}

pub fn sync_value(comptime T: type, io: std.Io, src: stores.RO, dst: stores.WO, x: T) anyerror!void {
    if (!isValue(T)) @compileError("sync called on non-value");
    if (T == AnyType) return x.sync(io, std.heap.page_allocator, src, dst);
    if (T == AnyValue) return x.sync(io, std.heap.page_allocator, src, dst);
    if (hasSync(T)) {
        return try x.sync(io, src, dst);
    }
    switch (@typeInfo(T)) {
        .int, .void => {},
        .array => |a| inline for (0..a.len) |i| try sync_value(a.child, io, src, dst, x[i]),
        else => {},
    }
}

inline fn hasSync(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "sync"),
        else => false,
    };
}

const dyn = @import("dyn.zig");

// type2Of returns the Type2 tag for a comptime type T, suitable for
// building a structural values.AnyType (with ref.cid = 0).
fn type2Of(comptime T: type) types.Type2 {
    if (T == anyopaque) return types.Type2.Opaque;
    if (@typeInfo(T) == .@"struct" or @typeInfo(T) == .@"union") {
        if (@hasDecl(T, "mtype")) {
            return switch (T.mtype) {
            .type2 => |t2| t2,
            .bit => types.Type2.Bit,
            .array => types.Type2.Array,
            .prog => types.Type2.Prog,
            .ref => types.Type2.Ref,
            .sum => |s| types.Type2.Sum(@intCast(s.len)),
            .product => |p| types.Type2.Product(@intCast(p.len)),
            .list => types.Type2.List,
            .lazy => types.Type2.Lazy,
            .proc => types.Type2.Proc,
            .tree => types.Type2.Tree,
            .port => types.Type2.Port,
            .distinct => types.Type2.Distinct,
            .any_prog => types.Type2.AnyProg,
            .any_type => types.Type2.AnyType,
            .any_value => types.Type2.AnyValue,
            .opaque_kind => types.Type2.Opaque,
            };
        }
    }
    return switch (@typeInfo(T)) {
        .int => types.Type2.Bit,
        .void => types.Type2.Product(0),
        .array => |a| types.Type2.Product(@intCast(a.len)),
        .@"struct" => |s| types.Type2.Product(@intCast(s.fields.len)),
        .@"union" => |u| types.Type2.Sum(@intCast(u.fields.len)),
        .pointer => |p| if (p.size == .slice) types.Type2.List else types.Type2.Ref,
        .@"enum" => |e| type2Of(e.tag_type),
        else => types.Type2.Opaque,
    };
}

// childAnyTypes maps a comptime list of field types to structural AnyTypes.
fn childAnyTypes(comptime fields: []const type) []align(1) const AnyType {
    const array: [fields.len]AnyType = comptime blk: {
        var a: [fields.len]AnyType = undefined;
        for (fields, 0..) |f, i| a[i] = AnyType.comptimeInit(f);
        break :blk a;
    };
    return @alignCast(array[0..]);
}

// packAnyTypes packs a comptime list of AnyTypes into an Array(AnyType, n).
fn packAnyTypes(comptime n: u32, comptime fields: []align(1) const AnyType) Array(AnyType, n) {
    comptime var slots: @Int(.unsigned, n * @bitSizeOf(AnyType)) = 0;
    inline for (fields, 0..) |f, i| {
        const Raw = @Int(.unsigned, @bitSizeOf(AnyType));
        const bits: Raw = @bitCast(f);
        slots |= @as(@Int(.unsigned, n * @bitSizeOf(AnyType)), bits) << @intCast(i * @bitSizeOf(AnyType));
    }
    return .{ .slots = slots };
}

// typeOf returns the dyn.Type for a comptime type T.
fn typeOf(comptime T: type) dyn.Type {
    if (@typeInfo(T) == .@"struct" or @typeInfo(T) == .@"union") {
        if (@hasDecl(T, "mtype")) return T.mtype;
    }
    return switch (@typeInfo(T)) {
        .int => |i| blk: {
            if (i.bits == 1) break :blk .{ .bit = types.Bit{} };
            break :blk .{ .array = .{ .elem = AnyType.comptimeInit(u1), .len = @intCast(i.bits) } };
        },
        .void => .{ .product = &.{} },
        .pointer => |p| if (p.size == .slice)
            .{ .list = .{ .elem = AnyType.comptimeInit(p.child) } }
        else
            .{ .ref = .{ .elem = AnyType.comptimeInit(p.child) } },
        .array => |a| .{ .array = types.Array{ .elem = AnyType.comptimeInit(a.child), .len = @intCast(a.len) } },
        .@"opaque" => .{ .opaque_kind = {} },
        else => @compileError("typeOf: unsupported type " ++ @typeName(T)),
    };
}

// childTypesOf returns the comptime types that make up the semantic structure
// of T, mirroring typeOf: the children whose own descriptors must be posted
// alongside T's descriptor. Leaf kinds (u1, void, opaque, any_*, prog, etc.)
// have no children.
fn childTypesOf(comptime T: type) []const type {
    @setEvalBranchQuota(1_000_000);
    if (@typeInfo(T) == .@"struct" or @typeInfo(T) == .@"union") {
        if (@hasDecl(T, "mtype")) {
            return switch (T.mtype) {
                .array, .ref, .list => &.{@field(T, "elem")},
                .sum, .product => @field(T, "fields"),
                .port => &.{ @field(T, "samp"), @field(T, "tell"), @field(T, "req"), @field(T, "resp") },
                .proc => &.{ @field(T, "in"), @field(T, "out") },
                else => &.{},
            };
        }
    }
    return switch (@typeInfo(T)) {
        .int => |i| if (i.bits == 1) &.{} else &.{u1},
        .array => |a| &.{a.child},
        .pointer => |p| &.{p.child},
        .void => &.{},
        .@"struct" => |s| blk: {
            const array: [s.fields.len]type = comptime blk2: {
                var a: [s.fields.len]type = undefined;
                for (s.fields, 0..) |f, i| a[i] = f.type;
                break :blk2 a;
            };
            break :blk array[0..];
        },
        .@"union" => |u| blk: {
            const array: [u.fields.len]type = comptime blk2: {
                var a: [u.fields.len]type = undefined;
                for (u.fields, 0..) |f, i| a[i] = f.type;
                break :blk2 a;
            };
            break :blk array[0..];
        },
        else => &.{},
    };
}

// anyTypeOf builds and posts the AnyType descriptor for a comptime type T,
// recursively posting the descriptors of every child type in its structure.
fn anyTypeOf(comptime T: type, io: std.Io, s: stores.WO) !AnyType {
    @setEvalBranchQuota(1_000_000);
    const mt = comptime typeOf(T);
    const at: AnyType = switch (mt) {
        .bit => |b| try AnyType.init(types.Bit, io, s, b),
        .array => |a| try AnyType.init(types.Array, io, s, a),
        .prog => |p| try AnyType.init(types.Prog, io, s, p),
        .ref => |r| try AnyType.init(types.Ref, io, s, r),
        .list => |l| try AnyType.init(types.List, io, s, l),
        .port => |p| try AnyType.init(types.Port, io, s, p),
        .proc => |p| try AnyType.init(types.Proc, io, s, p),
        .sum => |su| blk: {
            const n: u32 = @intCast(su.len);
            const ref = try types.post(types.Sum(n), io, s, types.Sum(n){ .fields = packAnyTypes(n, su) });
            break :blk AnyType{ .ref = ref, .type2 = types.Type2.Sum(n) };
        },
        .product => |pr| blk: {
            const n: u32 = @intCast(pr.len);
            const ref = try types.post(types.Product(n), io, s, types.Product(n){ .fields = packAnyTypes(n, pr) });
            break :blk AnyType{ .ref = ref, .type2 = types.Type2.Product(n) };
        },
        .any_prog => try AnyType.init(types.AnyProg, io, s, .{}),
        .any_type => try AnyType.init(types.AnyType, io, s, .{}),
        .any_value => try AnyType.init(types.AnyValue, io, s, .{}),
        .opaque_kind => .{ .ref = .{ .cid = 0 }, .type2 = types.Type2.Opaque },
        else => @compileError("anyTypeOf: unsupported type kind"),
    };

    inline for (comptime childTypesOf(T)) |child| {
        _ = try anyTypeOf(child, io, s);
    }

    return at;
}
