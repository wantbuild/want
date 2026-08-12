const std = @import("std");
const stores = @import("stores");
const types = @import("types.zig");
const isa = @import("isa.zig");

pub const CID = stores.CID;
pub const RO = stores.RO;
pub const RW = stores.RW;
pub const WO = stores.WO;

pub const Type2 = types.Type2;
pub const TypeCode = types.TypeCode;
pub const Type = types.Type;
pub const Bit = types.Bit;
pub const Ref = types.Ref;
pub const List = types.List;
pub const Lazy = types.Lazy;
pub const Proc = types.Proc;
pub const Port = types.Port;
pub const AnyProg = types.AnyProg;
pub const AnyType = types.AnyType;
pub const AnyValue = types.AnyValue;
pub const Program = types.ProgType;
pub const ProgBuilder = isa.ProgBuilder;

// Value is a marker namespace for APIs that require mycelium values.
pub const Value = struct {
    pub fn assert(comptime T: type) void {
        _ = assertType(T);
    }
};

pub fn typeOf(x: anytype) Type {
    const T = @TypeOf(x);
    const opaque_any: AnyType = .{ .ref = .{ .cid = 0 }, .type2 = Type2.Opaque() };
    if (T == Bit) return .{ .Bit = .{} };
    if (T == Ref) return .{ .Ref = .{ .elem = opaque_any } };
    if (T == List) return .{ .List = .{ .elem = opaque_any } };
    if (T == Lazy) return .{ .Lazy = .{ .out = opaque_any } };
    if (T == Proc) return .{ .Proc = .{ .in = opaque_any, .out = opaque_any } };
    if (T == AnyType) return .{ .AnyType = .{} };
    if (T == AnyValue) return .{ .AnyValue = .{} };

    switch (@typeInfo(T)) {
        .pointer => |ptr_info| {
            if (ptr_info.size == .slice and ptr_info.child == u8) {
                return .{ .List = .{ .elem = opaque_any } };
            }
        },
        else => {},
    }

    return .{ .Type2 = comptime type2Of(typeOfMarshal(T)) };
}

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
    return @Struct(.@"packed", null, &field_names, &field_types, &field_attrs);
}

/// sizeOf returns the size of an instance of the Type in bits.
/// the type must be a mycelium type.
pub fn sizeOf(x: Type) u32 {
    switch (x) {
        .Bit => return 1,
        else => unreachable,
    }
}

// post writes a mycelium Value to the store
pub fn post(T: type, io: std.Io, wo: stores.WO, x: T) !Ref {
    const cid = try wo.post(io, std.mem.asBytes(&[_]T{x}));
    return Ref{ .cid = cid };
}

// load retrieves a mycelium Value from the store.
pub fn load(T: type, io: std.Io, ro: stores.RO, ref: Ref) !T {
    var bytes: [@sizeOf(T)]u8 = undefined;
    const n = try ro.get(io, ref.cid, &bytes);
    if (n != @sizeOf(T)) return error.InvalidLoadSize;
    var out: T = undefined;
    @memcpy(std.mem.asBytes(&out), &bytes);
    return out;
}

pub fn makeAnyType(io: std.Io, s: stores.WO, x: Type) !AnyType {
    const ty_ref = switch (x) {
        .Opaque => |v| try post(@TypeOf(v), io, s, v),
        .Bit => |v| try post(@TypeOf(v), io, s, v),
        .Array => |v| try post(@TypeOf(v), io, s, v),
        .Prog => |v| try post(@TypeOf(v), io, s, v),
        .List => |v| try post(@TypeOf(v), io, s, v),
        .Ref => |v| try post(@TypeOf(v), io, s, v),
        .Sum => |v| try post(@TypeOf(v), io, s, v),
        .Product => |v| try post(@TypeOf(v), io, s, v),
        .Lazy => |v| try post(@TypeOf(v), io, s, v),
        .Proc => |v| try post(@TypeOf(v), io, s, v),
        .Port => |v| try post(@TypeOf(v), io, s, v),
        .Distinct => |v| try post(@TypeOf(v), io, s, v),
        .Fractal => |v| try post(@TypeOf(v), io, s, v),
        .AnyProg => |v| try post(@TypeOf(v), io, s, v),
        .AnyType => |v| try post(@TypeOf(v), io, s, v),
        .AnyValue => |v| try post(@TypeOf(v), io, s, v),
        .Type2 => |v| try post(@TypeOf(v), io, s, v),
    };

    const ty_t2 = switch (x) {
        .Opaque => Type2.Opaque(),
        .Bit => Type2.Bit(),
        .Array => Type2.Array(),
        .Prog => Type2.Prog(),
        .List => Type2.List(),
        .Ref => Type2.Ref(),
        .Sum => |v| Type2.Sum(@intCast(v.len)),
        .Product => |v| Type2.Product(@intCast(v.len)),
        .Lazy => Type2.Lazy(),
        .Proc => Type2.Proc(),
        .Port => |v| Type2.Port(v.req.type2.code != .Opaque, v.resp.type2.code != .Opaque, true),
        .Distinct => Type2.DistinctType(),
        .Fractal => Type2.Fractal(0),
        .AnyProg => Type2.AnyProg(),
        .AnyType => Type2.AnyType(),
        .AnyValue => Type2.AnyValue(),
        .Type2 => |v| v,
    };

    return .{
        .ref = ty_ref,
        .type2 = ty_t2,
    };
}

pub fn makeAnyValue(comptime T: ?type, io: std.Io, s: stores.WO, x: anytype) !AnyValue {
    const U = if (T) |U| blk: {
        if (@TypeOf(x) != U) return error.InvalidValueType;
        break :blk U;
    } else blk: {
        const inferred = @TypeOf(x);
        Value.assert(inferred);
        break :blk inferred;
    };

    const mx = try marshal(U, io, s, x);
    const value_ref = try post(typeOfMarshal(U), io, s, mx);
    const ty: Type = if (T == null)
        typeOf(x)
    else
        .{ .Type2 = comptime type2Of(typeOfMarshal(U)) };
    return .{ .ref = value_ref, ._type = try makeAnyType(io, s, ty) };
}

pub fn makeAnyProg(io: std.Io, wo: stores.WO, data: AnyValue, nodes: []const isa.I) !AnyProg {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.heap.page_allocator);

    try buf.appendSlice(std.heap.page_allocator, std.mem.asBytes(&data));
    try buf.appendSlice(std.heap.page_allocator, std.mem.sliceAsBytes(nodes));

    const ref_cid = try wo.post(io, buf.items);

    return AnyProg{
        .ref = .{ .cid = ref_cid },
        .len = @intCast(nodes.len),
    };
}

pub fn unwrapAnyValue(comptime T: type, allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, val: AnyValue) !T {
    const expected_type2 = comptime type2Of(typeOfMarshal(T));
    if (val._type.type2.code != expected_type2.code or val._type.type2.data != expected_type2.data) {
        return error.TypeMismatch;
    }
    const mx = try load(typeOfMarshal(T), io, ro, val.ref);
    return try unmarshal(T, allocator, io, ro, mx);
}

fn type2Of(comptime T: type) Type2 {
    return switch (@typeInfo(T)) {
        .int => Type2.Bit(),
        .array => |arr_info| Type2.Product(@intCast(arr_info.len)),
        .@"struct" => |struct_info| Type2.Product(@intCast(struct_info.fields.len)),
        .@"union" => |union_info| Type2.Sum(@intCast(union_info.fields.len)),
        .pointer => |ptr_info| blk: {
            if (ptr_info.size == .slice and ptr_info.child == u8) break :blk Type2.List();
            break :blk Type2.Ref();
        },
        else => @compileError("type2Of: unsupported Zig type"),
    };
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
pub fn marshal(comptime T: type, io: std.Io, s: stores.WO, x: T) !typeOfMarshal(T) {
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
                out[i] = try marshal(arr_info.child, io, s, x[i]);
            }
            break :blk out;
        },
        .@"struct" => |struct_info| blk: {
            if (typeOfMarshal(T) == T) break :blk x;
            var out: typeOfMarshal(T) = undefined;
            inline for (struct_info.fields) |field| {
                @field(out, field.name) = try marshal(field.type, io, s, @field(x, field.name));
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
                    const marshaled_value = try marshal(field.type, io, s, @field(x, field.name));
                    break :blk @unionInit(Marshaled, marshaled_fields[i].name, marshaled_value);
                }
            }
            unreachable;
        },
        .pointer => |ptr_info| blk: {
            if (ptr_info.size == .slice) {
                if (ptr_info.child != u8) @compileError("marshal: only []u8 / []const u8 slices are supported");
                break :blk try marshalString(io, s, x);
            }
            if (ptr_info.size != .one) @compileError("marshal: only single-item pointers are supported");
            const child_marshaled = try marshal(ptr_info.child, io, s, x.*);
            break :blk try post(typeOfMarshal(ptr_info.child), io, s, child_marshaled);
        },
        else => @compileError("marshal: unsupported Zig type"),
    };
}

pub fn unmarshal(comptime T: type, allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, x: typeOfMarshal(T)) !T {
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
                out[i] = try unmarshal(arr_info.child, allocator, io, ro, x[i]);
            }
            break :blk out;
        },
        .@"struct" => |struct_info| blk: {
            if (typeOfMarshal(T) == T) break :blk x;
            var out: T = undefined;
            inline for (struct_info.fields) |field| {
                @field(out, field.name) = try unmarshal(field.type, allocator, io, ro, @field(x, field.name));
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
                    const value = try unmarshal(field.type, allocator, io, ro, @field(x, x_fields[i].name));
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
                _ = try readString(io, ro, x, out);
                break :blk out;
            }

            if (ptr_info.size != .one) @compileError("unmarshal: only single-item pointers are supported");
            const marshaled_child = try load(typeOfMarshal(ptr_info.child), io, ro, x);
            const child_value = try unmarshal(ptr_info.child, allocator, io, ro, marshaled_child);

            const ptr = try allocator.create(ptr_info.child);
            ptr.* = child_value;
            break :blk ptr;
        },
        else => @compileError("unmarshal: unsupported Zig type"),
    };
}

// marshalString takes a slice of bytes and converts it to
// the canonical String type in Mycelium: List[Array[Bit, 8]]
fn marshalString(io: std.Io, wo: stores.WO, str: []const u8) !List {
    if (str.len > std.math.maxInt(u32)) return error.StringTooLong;
    const cid = try wo.post(io, str);
    return .{ .ref = .{ .cid = cid }, .len = @intCast(str.len) };
}

pub fn readString(io: std.Io, ro: stores.RO, list: List, buf: []u8) !u32 {
    if (list.len > buf.len) return error.BufferTooSmall;
    const n = try ro.get(io, list.ref.cid, buf[0..list.len]);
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

pub fn sync(comptime T: type, io: std.Io, ro: stores.RO, wo: stores.WO, value: T) !void {
    if (T == Ref) {
        var cids = [_]CID{value.cid};
        if (!try wo.exists(io, &cids)) {
            try stores.copy(io, ro, wo, value.cid);
        }
        return;
    }
    if (T == List) {
        var cids = [_]CID{value.ref.cid};
        if (!try wo.exists(io, &cids)) {
            try stores.copy(io, ro, wo, value.ref.cid);
        }
        return;
    }
    if (T == AnyValue) {
        try sync(AnyType, io, ro, wo, value._type);
        var cids = [_]CID{value.ref.cid};
        if (!try wo.exists(io, &cids)) {
            try stores.copy(io, ro, wo, value.ref.cid);
        }
        return;
    }
    if (T == AnyType) {
        var cids = [_]CID{value.ref.cid};
        if (!try wo.exists(io, &cids)) {
            try stores.copy(io, ro, wo, value.ref.cid);
        }
        return;
    }
    if (T == AnyProg) {
        var cids = [_]CID{value.ref.cid};
        if (!try wo.exists(io, &cids)) {
            try stores.copy(io, ro, wo, value.ref.cid);
        }
        return;
    }
    if (T == Lazy) {
        try sync(AnyProg, io, ro, wo, value.prog);
        return;
    }
    if (T == Proc) {
        try sync(AnyProg, io, ro, wo, value.prog);
        return;
    }

    switch (@typeInfo(T)) {
        .pointer => @compileError("sync: regular zig pointers are not allowed, use myc.Ref"),
        .@"struct" => |s| {
            inline for (s.fields) |field| {
                try sync(field.type, io, ro, wo, @field(value, field.name));
            }
        },
        .array => {
            for (value) |elem| {
                try sync(@TypeOf(elem), io, ro, wo, elem);
            }
        },
        .int, .bool, .@"enum", .@"union", .void, .null => {},
        else => @compileError("sync: unsupported type " ++ @typeName(T)),
    }
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("mycelium_test.zig");
}
