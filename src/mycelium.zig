const std = @import("std");
const stores = @import("./stores.zig");

pub const TypeCode = enum(u8) {
    Type2 = 0,
    Bit = 1,
    Array = 2,
    Tensor = 3,
    Ref = 4,
    Sum = 5,
    Product = 6,
    List = 7,
    Lazy = 8,
    Proc = 9,
    Fractal = 10,
    Distinct = 11,
    Port = 12,

    AnyType = 14,
    AnyValue = 15,
};

// Type2 is the type of a type in Mycelium.
pub const Type2 = packed struct(u32) {
    code: TypeCode,
    data: u24,
};

// Bit is either 0 or 1.
pub const Bit = u1;

// BitType is the type of a Bit;
pub const BitType = struct {};

pub const CID = stores.CID;
pub const RO = stores.RO;
pub const RW = stores.RW;
pub const WO = stores.WO;

// Ref is a reference to a Value in the store
pub const Ref = packed struct {
    cid: CID,
};

// RefType is the type of a Ref
pub const RefType = packed struct {
    elem: AnyType,
};

pub const ArrayType = packed struct {
    elem: AnyType,
    n: u32,
};

pub fn Sum(xs: anytype) type {
    const args = @typeInfo(@TypeOf(xs)).Struct.fields;
    const bits: u16 = if (args.len <= 1) 0 else @intCast(@log2(args.len - 1) + 1);
    const TagInt = type(.{ .Int = .{ .signedness = .unsigned, .bits = bits } });
    var union_fields: [args.len]std.builtin.Type.UnionField = undefined;
    for (args, 0..) |arg, i| {
        union_fields[i] = .{
            .name = std.fmt.comptimePrint("{}", .{i}),
            .type = arg.type,
            .alignment = 0,
        };
    }
    const Data = type(.{ .Union = .{
        .layout = .Packed,
        .fields = &union_fields,
        .decls = &.{},
        .tag_type = null,
    } });
    return packed struct {
        data: Data,
        tag: TagInt,
    };
}

// SumType is the type of a sum value
pub const SumType = []const AnyType;

// Product is a compile time function that takes a variable number of values
// of arbitrary types and returns a packed tuple struct, compatible with mycelium.
pub fn Product(xs: anytype) type {
    const args = @typeInfo(@TypeOf(xs)).Struct.fields;
    var struct_fields: [args.len]std.builtin.Type.StructField = undefined;
    for (args, 0..) |arg, i| {
        struct_fields[i] = .{
            .name = std.fmt.comptimePrint("{}", .{i}),
            .type = arg.type,
            .default_value_ptr = null,
            .is_comptime = false,
            .alignment = 0,
        };
    }
    return type(.{ .Struct = .{
        .layout = .Packed,
        .fields = &struct_fields,
        .decls = &.{},
        .is_tuple = true,
    } });
}

// ProductType is the type of a product value
pub const ProductType = []const AnyType;

pub const List = packed struct {
    // ref points to an Array in the store.
    ref: Ref,
    len: u32,
};

pub const ListType = struct {
    elem: AnyType,
};

// Proc is a procedure that can be called on input to produce output.
pub const Proc = struct {
    ref: Ref,
    len: u32,
};

pub const ProcType = struct {
    in: AnyType,
    out: AnyType,
};

// Port is used for IO.
pub const Port = packed struct {
    token: u256,
};

pub const PortType = packed struct {
    req: AnyType,
    resp: AnyType,
};

pub const DistinctType = packed struct {
    base: AnyType, // base is the underlying type that dictates behavior
    mark: AnyValue, // mark is a arbitrary distinction.
};

// AnyType is a Value capable of storing any type.
pub const AnyType = packed struct {
    // Ref points to an intance of the type.
    ref: Ref,
    type2: Type2,
};

// AnyTypeType is the type of AnyType
pub const AnyTypeType = packed struct {};

// AnyValue returns the type of AnyValue.
pub const AnyValue = packed struct {
    ref: Ref,
    _type: AnyType,
};

// AnyValueType is the type of AnyValue
pub const AnyValueType = packed struct {};

// size_of returns the size of an instance of the Type in bits.
pub fn size_of(comptime T: anytype, x: T) u32 {
    _ = x;
    switch (T) {}
}

// bytesize_of returns the size of an instance of the Type in bytes.
pub fn bytesize_of(comptime T: anytype, x: T) u32 {
    return size_of(T, x) * 8;
}

// post writes a mycelium Value to the store
pub fn post(T: type, wo: stores.WO, x: T) !Ref {
    const cid = try wo.post(std.mem.asBytes(&[_]T{x}));
    return Ref{ .cid = cid };
}

// load retrieves a mycelium Value from the store.
pub fn load(T: type, ro: stores.RO, ref: Ref) !T {
    var bytes: [@sizeOf(T)]u8 = undefined;
    _ = try ro.get(ref.cid, &bytes);
    return @bitCast(bytes);
}

// marshalString takes a slice of bytes and converts it to
// the canonical String type in Mycelium: List[Array[Bit, 8]]
pub fn marshalString(wo: stores.WO, str: []const u8) !List {
    if (str.len > std.math.maxInt(u32)) return error.StringTooLong;
    const cid = try wo.post(str);
    return .{ .ref = .{ .cid = cid }, .len = @intCast(str.len) };
}

pub fn unmarshalString(ro: stores.RO, list: List, buf: []u8) ![]const u8 {
    if (list.len > buf.len) return error.BufferTooSmall;
    const n = try ro.get(list.ref.cid, buf[0..list.len]);
    if (n != list.len) return error.InvalidStringLength;
    return buf[0..n];
}

pub fn makeAnyType(T: type, s: stores.WO, x: T) AnyType {
    _ = s;
    _ = x;
}

pub fn makeAnyValue(T: type, s: stores.WO, x: T) AnyValue {
    _ = s;
    _ = x;
}
