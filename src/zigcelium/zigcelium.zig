//! zigcelium maps Zig types/values to Mycelium types/values.
//!
//! Types that are already Mycelium values (`myc.isValue`, i.e. unsigned
//! integers, `void`, arrays of values, and the value types defined in
//! `mycelium`) are stationary: they marshal to themselves.
//!
//! The remaining mappings are:
//!   - structs          -> Product
//!   - tagged unions    -> Sum
//!   - slices           -> List (a `[]const u8` marshals to `String`)
//!   - enums            -> their backing integer
//!   - arrays of non-value children -> element-wise arrays
//!
//! `can_marshal` is the single source of truth for which Zig types are
//! supported; `typeOfMarshal`, `marshal`, and `unmarshal` mirror it.

const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");
const values = myc;

/// can_marshal returns true if a value of type `x` could be passed to
/// `marshal`.
pub fn can_marshal(x: type) bool {
    return switch (@typeInfo(x)) {
        .void => true,
        .int => |int_info| int_info.signedness == .unsigned,
        .array => |arr_info| can_marshal(arr_info.child),
        .@"struct" => |struct_info| blk: {
            inline for (struct_info.field_names, struct_info.field_types) |_, field_type| {
                if (!can_marshal(field_type)) break :blk false;
            }
            break :blk true;
        },
        .@"union" => |union_info| blk: {
            if (union_info.tag_type == null) break :blk false;
            inline for (union_info.field_names, union_info.field_types) |_, field_type| {
                if (!can_marshal(field_type)) break :blk false;
            }
            break :blk true;
        },
        .pointer => |ptr_info| blk: {
            if (ptr_info.size != .slice) break :blk false;
            break :blk can_marshal(ptr_info.child);
        },
        .@"enum" => |enum_info| can_marshal(enum_info.tag_type),
        // Optionals marshal to a 2-variant sum: None (void) and Some (child).
        .optional => |opt_info| can_marshal(opt_info.child),
        else => false,
    };
}

/// typeOfMarshal returns the Mycelium type for the Zig type `x`.
/// It mirrors `can_marshal`; calling it on an unsupported type is a
/// compile error.
pub fn typeOfMarshal(x: type) type {
    @setEvalBranchQuota(1_000_000);
    // Mycelium value types (unsigned ints, void, arrays of values, Ref,
    // List, Sum, Product, ...) are stationary. Signed integers are not
    // supported even though `isValue` accepts them.
    if (comptime myc.isValue(x)) {
        if (comptime isSignedInt(x)) {
            @compileError("typeOfMarshal: only unsigned integers are supported");
        }
        return x;
    }

    return switch (@typeInfo(x)) {
        .array => |arr_info| [arr_info.len]typeOfMarshal(arr_info.child),
        .@"struct" => |struct_info| blk: {
            const field_types = comptime blk2: {
                var ft: [struct_info.field_types.len]type = undefined;
                for (struct_info.field_types, 0..) |field_type, i| {
                    ft[i] = typeOfMarshal(field_type);
                }
                break :blk2 ft;
            };
            break :blk myc.Product(&field_types);
        },
        .@"union" => |union_info| blk: {
            if (union_info.tag_type == null) @compileError("typeOfMarshal: only tagged unions are supported");
            const field_types = comptime blk2: {
                var ft: [union_info.field_types.len]type = undefined;
                for (union_info.field_types, 0..) |field_type, i| {
                    ft[i] = typeOfMarshal(field_type);
                }
                break :blk2 ft;
            };
            break :blk values.Sum(&field_types);
        },
        .pointer => |ptr_info| switch (ptr_info.size) {
            .slice => values.List(typeOfMarshal(ptr_info.child)),
            else => @compileError("typeOfMarshal: only slices are supported"),
        },
        .@"enum" => |enum_info| typeOfMarshal(enum_info.tag_type),
        // `?T` maps to a 2-variant sum: tag 0 is None (void), tag 1 is Some (T).
        .optional => |opt_info| values.Sum(&.{ void, typeOfMarshal(opt_info.child) }),
        else => @compileError("typeOfMarshal: unsupported Zig type " ++ @typeName(x)),
    };
}

/// marshal converts a Zig value `x` of type `T` into the corresponding
/// Mycelium value (type `typeOfMarshal(T)`), writing any referenced blobs
/// to `s`.
pub fn marshal(comptime T: type, io: std.Io, s: stores.WO, x: T) !typeOfMarshal(T) {
    @setEvalBranchQuota(1_000_000);
    if (comptime myc.isValue(T)) return x;

    return switch (@typeInfo(T)) {
        .array => |arr_info| blk: {
            var out: typeOfMarshal(T) = undefined;
            for (0..arr_info.len) |i| {
                out[i] = try marshal(arr_info.child, io, s, x[i]);
            }
            break :blk out;
        },
        .@"struct" => |struct_info| blk: {
            var out: typeOfMarshal(T) = std.mem.zeroes(typeOfMarshal(T));
            inline for (struct_info.field_names, struct_info.field_types, 0..) |field_name, field_type, i| {
                const fname = comptime std.fmt.comptimePrint("{d}", .{i});
                @field(out.data, fname) = try marshal(field_type, io, s, @field(x, field_name));
            }
            break :blk out;
        },
        .@"union" => |union_info| blk: {
            if (union_info.tag_type == null) @compileError("marshal: only tagged unions are supported");
            const Marshaled = typeOfMarshal(T);
            const Tag = union_info.tag_type.?;
            const active = std.meta.activeTag(x);
            inline for (union_info.field_names, union_info.field_types, 0..) |field_name, field_type, i| {
                if (active == @field(Tag, field_name)) {
                    const marshaled_value = try marshal(field_type, io, s, @field(x, field_name));
                    break :blk Marshaled.init(Marshaled.fields[i], @intCast(i), marshaled_value);
                }
            }
            unreachable;
        },
        .pointer => |ptr_info| blk: {
            if (ptr_info.size != .slice) @compileError("marshal: only slices are supported");
            if (ptr_info.child == u8) break :blk try marshalString(io, s, x);
            break :blk try marshalList(ptr_info.child, io, s, x);
        },
        .@"enum" => |enum_info| try marshal(enum_info.tag_type, io, s, @intFromEnum(x)),
        .optional => |opt_info| blk: {
            const M = typeOfMarshal(T);
            if (x == null) break :blk M.init(void, 0, {});
            const m = try marshal(opt_info.child, io, s, x.?);
            break :blk M.init(typeOfMarshal(opt_info.child), 1, m);
        },
        else => @compileError("marshal: unsupported Zig type " ++ @typeName(T)),
    };
}

/// unmarshal converts a Mycelium value `x` of type `typeOfMarshal(T)` back
/// into a Zig value of type `T`. Heap-allocated results (strings, lists,
/// referenced values) are allocated from `allocator`.
pub fn unmarshal(comptime T: type, allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, x: typeOfMarshal(T)) !T {
    @setEvalBranchQuota(1_000_000);
    if (comptime myc.isValue(T)) return x;

    return switch (@typeInfo(T)) {
        .array => |arr_info| blk: {
            var out: T = undefined;
            for (0..arr_info.len) |i| {
                out[i] = try unmarshal(arr_info.child, allocator, io, ro, x[i]);
            }
            break :blk out;
        },
        .@"struct" => |struct_info| blk: {
            var out: T = undefined;
            inline for (struct_info.field_names, struct_info.field_types, 0..) |field_name, field_type, i| {
                const fname = comptime std.fmt.comptimePrint("{d}", .{i});
                @field(out, field_name) = try unmarshal(field_type, allocator, io, ro, @field(x.data, fname));
            }
            break :blk out;
        },
        .@"union" => |union_info| {
            if (union_info.tag_type == null) @compileError("unmarshal: only tagged unions are supported");
            const Marshaled = typeOfMarshal(T);
            const fields = Marshaled.fields;
            const tag_i = x.tag;
            inline for (union_info.field_names, union_info.field_types, 0..) |field_name, field_type, i| {
                if (tag_i == i) {
                    if (comptime @bitSizeOf(fields[i]) == 0) {
                        return @unionInit(T, field_name, {});
                    }
                    const Raw = @Int(.unsigned, @bitSizeOf(fields[i]));
                    const payload: fields[i] = @bitCast(@as(Raw, @truncate(x.data)));
                    const value = try unmarshal(field_type, allocator, io, ro, payload);
                    return @unionInit(T, field_name, value);
                }
            }
            return error.InvalidSumTag;
        },
        .pointer => |ptr_info| blk: {
            if (ptr_info.size != .slice) @compileError("unmarshal: only slices are supported");
            if (ptr_info.child == u8) {
                const out = try allocator.alloc(u8, x.len);
                errdefer allocator.free(out);
                _ = try myc.readString(io, ro, x, out);
                break :blk out;
            }
            const Child = ptr_info.child;
            const MT = comptime typeOfMarshal(Child);
            const bit_size = @bitSizeOf(MT);
            const byte_size = (bit_size + 7) / 8;
            const blob = try allocator.alloc(u8, x.len * byte_size);
            defer allocator.free(blob);
            const n = try ro.get(io, x.ref.cid, blob);
            if (n != x.len * byte_size) return error.InvalidLoadSize;
            const out = try allocator.alloc(Child, x.len);
            errdefer allocator.free(out);
            for (0..x.len) |i| {
                var elem: MT = undefined;
                @memcpy(std.mem.asBytes(&elem)[0..byte_size], blob[i * byte_size ..][0..byte_size]);
                out[i] = try unmarshal(Child, allocator, io, ro, elem);
            }
            break :blk out;
        },
        .@"enum" => |enum_info| blk: {
            const i = try unmarshal(enum_info.tag_type, allocator, io, ro, x);
            break :blk @enumFromInt(i);
        },
        .optional => |opt_info| blk: {
            if (x.tag == 0) break :blk null;
            const Payload = typeOfMarshal(opt_info.child);
            const Raw = @Int(.unsigned, @bitSizeOf(Payload));
            const payload: Payload = @bitCast(@as(Raw, @truncate(x.data)));
            break :blk try unmarshal(opt_info.child, allocator, io, ro, payload);
        },
        else => @compileError("unmarshal: unsupported Zig type " ++ @typeName(T)),
    };
}

/// marshalString writes a byte slice to the store and returns the
/// canonical Mycelium `String` (a `List` of bytes) referring to it.
fn marshalString(io: std.Io, wo: stores.WO, str: []const u8) !values.String {
    if (str.len > std.math.maxInt(u32)) return error.StringTooLong;
    const cid = try wo.post(io, str);
    return .{ .ref = .{ .cid = cid }, .len = @intCast(str.len) };
}

/// marshalList marshals each element of `xs` via `marshal` and appends the
/// results to a contiguous byte blob, returning a `List` referring to it.
fn marshalList(comptime T: type, io: std.Io, wo: stores.WO, xs: []const T) !values.List(typeOfMarshal(T)) {
    const MT = comptime typeOfMarshal(T);
    if (xs.len > std.math.maxInt(u32)) return error.ListTooLong;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.heap.page_allocator);
    const bit_size = @bitSizeOf(MT);
    const byte_size = (bit_size + 7) / 8;
    try buf.ensureTotalCapacity(std.heap.page_allocator, xs.len * byte_size);
    for (xs) |x| {
        var m = try marshal(T, io, wo, x);
        buf.appendSliceAssumeCapacity(std.mem.asBytes(&m)[0..byte_size]);
    }
    const cid = try wo.post(io, buf.items);
    return .{ .ref = .{ .cid = cid }, .len = @intCast(xs.len) };
}

/// assertType returns `x` unchanged, or raises a compile error if
/// `can_marshal(x)` is false.
pub fn assertType(x: type) type {
    if (!can_marshal(x)) {
        const msg = std.fmt.comptimePrint("%v cannot be used as mycelium type", x);
        @compileError(msg);
    }
    return x;
}

/// sync marshals `value` into `dst` and then copies every blob it depends
/// on from `src` into `dst`, so that the marshaled value can be posted to
/// `dst` without dangling references.
pub fn sync(comptime T: type, io: std.Io, src: stores.RO, dst: stores.WO, value: T) !void {
    const mx = try marshal(T, io, dst, value);
    try myc.sync(typeOfMarshal(T), io, src, dst, mx);
}

/// makeAnyValue marshals `value` into a Mycelium value and wraps it in an
/// `AnyValue` with its type descriptor.
pub fn makeAnyValue(comptime T: type, io: std.Io, s: stores.WO, x: T) !values.AnyValue {
    const mx = try marshal(T, io, s, x);
    return try myc.AnyValue.init(typeOfMarshal(T), io, s, mx);
}

/// unwrapAnyValue verifies that `at` is a value of the Mycelium type
/// corresponding to `T`, loads it, and unmarshals it into a `T`.
/// Heap-allocated results (strings, lists, referenced values) are allocated
/// from `alloc`.
pub fn unwrapAnyValue(comptime T: type, io: std.Io, alloc: std.mem.Allocator, s: stores.RO, at: values.AnyValue) !T {
    @setEvalBranchQuota(1_000_000);
    const MT = comptime typeOfMarshal(T);
    const want = comptime values.AnyType.comptimeInit(MT);
    if (at._type.type2 != want.type2 or at._type.ref.cid != want.ref.cid) {
        return error.TypeMismatch;
    }
    const x: MT = try values.load(MT, io, s, .{ .cid = at.ref.cid });
    return try unmarshal(T, alloc, io, s, x);
}

fn isSignedInt(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int => |int_info| int_info.signedness == .signed,
        else => false,
    };
}
