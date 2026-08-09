const std = @import("std");
const stores = @import("stores");

pub const CID = stores.CID;
pub const RO = stores.RO;
pub const RW = stores.RW;
pub const WO = stores.WO;

pub const TypeCode = enum(u8) {
    Opaque = 0,
    Bit = 1,
    Array = 2,
    I = 3,
    Ref = 4,
    Sum = 5,
    Product = 6,
    List = 7,
    Lazy = 8,
    Proc = 9,
    Fractal = 10,
    Port = 11,
    Distinct = 12,
    AnyProg = 13,
    AnyType = 14,
    AnyValue = 15,

    Type2 = 255,
};

// Type2 is the type of a type in Mycelium.
pub const Type2 = packed struct(u32) {
    code: TypeCode,
    data: u24,

    pub fn Opaque() Type2 {
        .{ .code = TypeCode.Opaque };
    }

    pub fn _Type2() Type2 {
        .{ .code = TypeCode.Type2 };
    }

    pub fn Bit() Type2 {
        .{ .code = TypeCode.Bit };
    }

    pub fn Array() Type2 {
        .{ .code = TypeCode.Array };
    }

    pub fn List() Type2 {
        .{ .code = TypeCode.List };
    }

    pub fn Ref() Type2 {
        .{ .code = TypeCode.Ref };
    }

    pub fn Sum(len: u24) Type2 {
        .{ .code = TypeCode.Sum, .data = len };
    }

    pub fn Product(len: u24) Type2 {
        .{ .code = TypeCode.Product, .data = len };
    }

    pub fn I() Type2 {
        .{ .code = TypeCode.I };
    }

    pub fn Lazy() Type2 {
        .{ .code = TypeCode.Lazy };
    }

    pub fn Proc() Type2 {
        .{ .code = TypeCode.Proc };
    }

    pub fn Fractal(max_depth: u24) Type2 {
        .{ .code = TypeCode.Fractal, .data = max_depth };
    }

    pub fn DistinctType() Type2 {
        .{ .code = TypeCode.Distinct };
    }

    pub fn Port(can_sample: bool, can_tell: bool, can_ask: bool) Type2 {
        const data = u3{ .can_sample = can_sample, .can_tell = can_tell, .can_ask = can_ask };
        .{ .code = TypeCode.Port, .data = data };
    }
};

// TypeOf is the return type of typeOf
pub const TypeOf = union(enum) {
    Type2: Type2,
    Bit: BitType,
    Array: ArrayType,
    List: ListType,
    Ref: RefType,
    Sum: SumType,
    Product: ProductType,
    Lazy: LazyType,
    Proc: ProcType,
    Port: PortType,
    Distinct: DistinctType,
    Fractal: FractalType,
    AnyProg: AnyProg,
    AnyType: AnyTypeType,
    AnyValue: AnyValueType,
};

pub fn typeOf(x: anytype) TypeOf {
    switch (@TypeOf(x)) {}
}

// Bit is either 0 or 1.
pub const Bit = u1;

/// BitType is the type of a Bit;
pub const BitType = struct {};

pub const ArrayType = packed struct {
    elem: AnyType,
    n: u32,
};

// Ref is a reference to a Value in the store
pub const Ref = packed struct {
    cid: CID,
};

// RefType is the type of a Ref
pub const RefType = packed struct {
    elem: AnyType,
};

pub const List = packed struct {
    // ref points to an Array in the store.
    ref: Ref,
    len: u32,
};

pub const ListType = packed struct {
    elem: AnyType,
};

// SumType is the type of a sum value
pub const SumType = []const AnyType;

// Product is a compile time function that takes a variable number of values
// of arbitrary types and returns a packed tuple struct, compatible with mycelium.
pub fn Product(xs: anytype) type {
    const args = @typeInfo(@TypeOf(xs)).@"struct".fields;
    var field_names: [args.len][]const u8 = undefined;
    var field_types: [args.len]type = undefined;
    var field_attrs: [args.len]std.builtin.Type.StructField.Attributes = undefined;

    for (args, 0..) |arg, i| {
        field_names[i] = std.fmt.comptimePrint("{}", .{i});
        field_types[i] = arg.type;
        field_attrs[i] = .{
            .@"comptime" = false,
            .@"align" = arg.alignment,
            .default_value_ptr = null,
        };
    }
    return @Struct(.auto, null, &field_names, &field_types, &field_attrs);
}

// ProductType is the type of a product value
pub const ProductType = []const AnyType;

pub const I = @import("isa.zig").I;

// AnyProg is capable of holding AnyProg
pub const AnyProg = struct {
    data: AnyValue,
    nodes: []const I,
};

// Prog returns a zig type that represents a Prog.
pub fn Prog(comptime has_data: bool, n: comptime_int) type {
    if (has_data) {
        packed struct {
            data: AnyValue,
            nodes: [n]I,
        };
    } else {
        packed struct {
            nodes: [n]I,
        };
    }
}

pub const Lazy = packed struct {
    prog: Prog,
};

pub const LazyType = packed struct {
    out: AnyType,
};

// Proc is a procedure that can be called on input to produce output.
pub const Proc = packed struct {
    prog: Prog,
};

pub const ProcType = packed struct {
    in: AnyType,
    out: AnyType,
};

pub const FractalType = packed struct {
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

/// sizeOf returns the size of an instance of the Type in bits.
/// the type must be a mycelium type.
pub fn sizeOf(x: TypeOf) u32 {
    switch (x) {
        x.Bit => 1,
    }
    return 0;
}

// post writes a mycelium Value to the store
pub fn post(T: type, wo: stores.WO, x: T) !Ref {
    const cid = try wo.post(std.mem.asBytes(&[_]T{x}));
    return Ref{ .cid = cid };
}

// load retrieves a mycelium Value from the store.
pub fn load(T: type, ro: stores.RO, ref: Ref) !T {
    var bytes: [@sizeOf(T)]u8 = undefined;
    const n = try ro.get(ref.cid, &bytes);
    if (n != @sizeOf(T)) return error.InvalidLoadSize;
    var out: T = undefined;
    @memcpy(std.mem.asBytes(&out), &bytes);
    return out;
}

pub fn makeAnyType(T: type, s: stores.WO, x: T) AnyType {
    _ = s;
    _ = x;
}

pub fn makeAnyValue(T: type, s: stores.WO, x: T) AnyValue {
    _ = s;
    _ = x;
}

// is_type returns true if a value of type x could
// be passed to marshal.
pub fn is_type(x: type) bool {
    return switch (@typeInfo(x)) {
        .int => |int_info| int_info.signedness == .unsigned,
        .array => |arr_info| is_type(arr_info.child),
        .@"struct" => |struct_info| blk: {
            inline for (struct_info.fields) |field| {
                if (!is_type(field.type)) break :blk false;
            }
            break :blk true;
        },
        .@"union" => |union_info| blk: {
            if (union_info.tag_type == null) break :blk false;
            inline for (union_info.fields) |field| {
                if (!is_type(field.type)) break :blk false;
            }
            break :blk true;
        },
        .pointer => |ptr_info| ptr_info.size == .slice and ptr_info.child == u8,
        else => false,
    };
}

pub fn is_value(x: anytype) bool {
    return is_type(@TypeOf(x));
}

/// typeOfMarshal returns a mycelium type for the zig type x
/// It is a recursive mapping over all of the values in x.
/// the following mappings are applied:
///   - myc.Ref is inert.
///   - pointers are replaced with Refs.
///   - slices are replaced with pointers.
///   - packed structs are replaced with ordered types.
///   - non-packed structs return an error
///   - tagged unions are converted to sum types
///   - untagged unions return an error
///   - unsigned integers => bit array.
pub fn typeOfMarshal(x: type) type {
    if (x == Ref) return Ref;

    return switch (@typeInfo(x)) {
        .int => |int_info| blk: {
            if (int_info.signedness != .unsigned) @compileError("typeOfMarshal: only unsigned integers are supported");
            if (int_info.bits == 1) break :blk Bit;
            break :blk [int_info.bits]Bit;
        },
        .array => |arr_info| [arr_info.len]typeOfMarshal(arr_info.child),
        .@"struct" => |struct_info| blk: {
            if (struct_info.layout != .@"packed") {
                inline for (struct_info.fields) |field| {
                    if (!is_type(field.type)) @compileError("typeOfMarshal: only packed structs are supported");
                }
                break :blk x;
            }

            var field_names: [struct_info.fields.len][]const u8 = undefined;
            var field_types: [struct_info.fields.len]type = undefined;
            var field_attrs: [struct_info.fields.len]std.builtin.Type.StructField.Attributes = undefined;

            for (struct_info.fields, 0..) |field, i| {
                field_names[i] = field.name;
                field_types[i] = typeOfMarshal(field.type);
                field_attrs[i] = .{
                    .@"comptime" = field.is_comptime,
                    .@"align" = field.alignment,
                    .default_value_ptr = null,
                };
            }

            break :blk @Struct(.auto, null, &field_names, &field_types, &field_attrs);
        },
        .@"union" => |union_info| blk: {
            if (union_info.tag_type == null) @compileError("typeOfMarshal: only tagged unions are supported");
            var mapped_types: [union_info.fields.len]type = undefined;
            for (union_info.fields, 0..) |field, i| {
                mapped_types[i] = typeOfMarshal(field.type);
            }
            const tuple_type = std.meta.Tuple(&mapped_types);
            break :blk Sum(@as(tuple_type, undefined));
        },
        .pointer => |ptr_info| blk: {
            if (ptr_info.size == .slice) {
                if (ptr_info.child != u8) @compileError("typeOfMarshal: only []u8 / []const u8 slices are supported");
                break :blk List;
            }
            if (ptr_info.size != .one) @compileError("typeOfMarshal: only single-item pointers are supported");
            break :blk Ref;
        },
        else => @compileError("marshalType: unsupported Zig type"),
    };
}

fn Sum(xs: anytype) type {
    const args = @typeInfo(@TypeOf(xs)).@"struct".fields;
    const Tag = std.meta.FieldEnum(@TypeOf(xs));

    var field_names: [args.len][]const u8 = undefined;
    var field_types: [args.len]type = undefined;
    var field_attrs: [args.len]std.builtin.Type.UnionField.Attributes = undefined;
    for (args, 0..) |arg, i| {
        field_names[i] = arg.name;
        field_types[i] = arg.type;
        field_attrs[i] = .{ .@"align" = arg.alignment };
    }
    return @Union(.auto, Tag, &field_names, &field_types, &field_attrs);
}

// marshal returns a mycelium Value corresponding to the Zig value x.
// This is a mapping, where the same rules as marshalType are applied.
// post is used to write data to s.
pub fn marshal(comptime T: type, s: stores.WO, x: T) !typeOfMarshal(T) {
    return switch (@typeInfo(T)) {
        .int => |int_info| blk: {
            if (int_info.signedness != .unsigned) @compileError("marshal: only unsigned integers are supported");
            if (int_info.bits == 1) break :blk x;
            var out: typeOfMarshal(T) = undefined;
            inline for (0..int_info.bits) |i| {
                out[i] = @truncate(x >> @intCast(i));
            }
            break :blk out;
        },
        .array => |arr_info| blk: {
            var out: typeOfMarshal(T) = undefined;
            for (0..arr_info.len) |i| {
                out[i] = try marshal(arr_info.child, s, x[i]);
            }
            break :blk out;
        },
        .@"struct" => |struct_info| blk: {
            if (typeOfMarshal(T) == T) break :blk x;
            var out: typeOfMarshal(T) = undefined;
            inline for (struct_info.fields) |field| {
                @field(out, field.name) = try marshal(field.type, s, @field(x, field.name));
            }
            break :blk out;
        },
        .@"union" => |union_info| blk: {
            if (union_info.tag_type == null) @compileError("marshal: only tagged unions are supported");
            const Marshaled = typeOfMarshal(T);
            const marshaled_fields = @typeInfo(Marshaled).@"union".fields;
            const Tag = union_info.tag_type.?;
            const active = std.meta.activeTag(x);
            inline for (union_info.fields, 0..) |field, i| {
                if (active == @field(Tag, field.name)) {
                    const marshaled_value = try marshal(field.type, s, @field(x, field.name));
                    break :blk @unionInit(Marshaled, marshaled_fields[i].name, marshaled_value);
                }
            }
            unreachable;
        },
        .pointer => |ptr_info| blk: {
            if (ptr_info.size == .slice) {
                if (ptr_info.child != u8) @compileError("marshal: only []u8 / []const u8 slices are supported");
                break :blk try marshalString(s, x);
            }
            if (ptr_info.size != .one) @compileError("marshal: only single-item pointers are supported");
            const child_marshaled = try marshal(ptr_info.child, s, x.*);
            break :blk try post(typeOfMarshal(ptr_info.child), s, child_marshaled);
        },
        else => @compileError("marshal: unsupported Zig type"),
    };
}

pub fn unmarshal(comptime T: type, allocator: std.mem.Allocator, ro: stores.RO, x: typeOfMarshal(T)) !T {
    return switch (@typeInfo(T)) {
        .int => blk: {
            const int_info = @typeInfo(T).int;
            if (int_info.bits == 1) break :blk x;
            var out: T = 0;
            inline for (0..int_info.bits) |i| {
                if (x[i] == 1) out |= (@as(T, 1) << @intCast(i));
            }
            break :blk out;
        },
        .array => |arr_info| blk: {
            var out: T = undefined;
            for (0..arr_info.len) |i| {
                out[i] = try unmarshal(arr_info.child, allocator, ro, x[i]);
            }
            break :blk out;
        },
        .@"struct" => |struct_info| blk: {
            if (typeOfMarshal(T) == T) break :blk x;
            var out: T = undefined;
            inline for (struct_info.fields) |field| {
                @field(out, field.name) = try unmarshal(field.type, allocator, ro, @field(x, field.name));
            }
            break :blk out;
        },
        .@"union" => |union_info| {
            if (union_info.tag_type == null) @compileError("unmarshal: only tagged unions are supported");
            const x_info = @typeInfo(@TypeOf(x)).@"union";
            const x_fields = x_info.fields;
            const XTag = x_info.tag_type.?;
            const active = std.meta.activeTag(x);

            inline for (union_info.fields, 0..) |field, i| {
                if (active == @field(XTag, x_fields[i].name)) {
                    const value = try unmarshal(field.type, allocator, ro, @field(x, x_fields[i].name));
                    return @unionInit(T, field.name, value);
                }
            }
            return error.InvalidSumTag;
        },
        .pointer => |ptr_info| blk: {
            if (ptr_info.size == .slice) {
                if (ptr_info.child != u8) @compileError("unmarshal: only []u8 / []const u8 slices are supported");
                const out = try allocator.alloc(u8, x.len);
                errdefer allocator.free(out);
                _ = try readString(ro, x, out);
                break :blk out;
            }

            if (ptr_info.size != .one) @compileError("unmarshal: only single-item pointers are supported");
            const marshaled_child = try load(typeOfMarshal(ptr_info.child), ro, x);
            const child_value = try unmarshal(ptr_info.child, allocator, ro, marshaled_child);

            const ptr = try allocator.create(ptr_info.child);
            ptr.* = child_value;
            break :blk ptr;
        },
        else => @compileError("unmarshal: unsupported Zig type"),
    };
}

// marshalString takes a slice of bytes and converts it to
// the canonical String type in Mycelium: List[Array[Bit, 8]]
fn marshalString(wo: stores.WO, str: []const u8) !List {
    if (str.len > std.math.maxInt(u32)) return error.StringTooLong;
    const cid = try wo.post(str);
    return .{ .ref = .{ .cid = cid }, .len = @intCast(str.len) };
}

pub fn readString(ro: stores.RO, list: List, buf: []u8) !u32 {
    if (list.len > buf.len) return error.BufferTooSmall;
    const n = try ro.get(list.ref.cid, buf[0..list.len]);
    if (n != list.len) return error.InvalidStringLength;
    return n;
}

// assertType raises a compile error if is_type(x) == false
pub fn assertType(x: type) type {
    if (!is_type(x)) {
        const msg = std.fmt.comptimePrint("%v cannot be used as mycelium type", x);
        @compileError(msg);
    }
    return x;
}
