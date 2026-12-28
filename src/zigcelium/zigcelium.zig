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
//! `Marshaller` carries options that affect marshalling. A Zig struct/union/
//! enum compiles to a `values.Distinct` whose mark is a myccanon annotation:
//! a TypeInfo (a mycelium `Struct`/`TaggedUnion`) for a struct/union, or an
//! EnumInfo for an enum. The annotation applies recursively to nested
//! struct/union/enum fields, except types listed in `do_not_annotate`, which
//! stay plain wherever they appear. Types listed in `marshalRefOpaque` take
//! still higher precedence: they marshal to `myc.Ref(myc.Opaque)` and must
//! provide their own `myceliumMarshal`/`myceliumUnmarshal` methods. Mycelium
//! value types (including `List`/`Array` elements) and the annotation
//! machinery stay plain.
//!
//! `can_marshal` is the single source of truth for which Zig types are
//! supported; `typeOfMarshal`, `marshal`, and `unmarshal` mirror it.

const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const values = myc;

/// can_marshal returns true if a value of type `x` could be passed to
/// `marshal`.
pub fn can_marshal(x: type) bool {
    switch (@typeInfo(x)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => if (@hasDecl(x, "myceliumMarshal")) return true,
        else => {},
    }
    return switch (@typeInfo(x)) {
        .bool => true,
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

/// hasCustomWire reports whether T declares its own wire type and conversion
/// methods (`myceliumWire`, `myceliumMarshal`, `myceliumUnmarshal`).
pub fn hasCustomWire(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"opaque", .@"enum" => @hasDecl(T, "myceliumWire") and
            @hasDecl(T, "myceliumMarshal") and @hasDecl(T, "myceliumUnmarshal"),
        else => false,
    };
}

/// Marshaller carries options that affect marshalling. All fields default,
/// so the module-level functions are thin wrappers over `Marshaller{}`.
///
/// Methods take a `comptime self` so that the options are known at compile
/// time; this lets them change the returned Zig type (e.g. a struct maps to
/// `values.Distinct` rather than `myc.Product`).
pub const Marshaller = struct {
    /// Structs, tagged unions, and enums are always compiled to a myccanon
    /// Struct/TaggedUnion/Enum (a `values.Distinct`) rather than a plain
    /// Product/Sum/backing integer, recursively into their fields. This is
    /// what lets a spore program address every nested field by name. Mycelium
    /// value types and the annotation machinery
    /// (TypeInfo/FieldInfo/EnumInfo/EnumValue) are never annotated.
    /// do_not_annotate lists specific Zig struct/tagged-union/enum types that
    /// stay plain (Product/Sum/backing integer) despite the annotate-always
    /// default. The exclusion applies wherever the type appears, including as
    /// a nested field or collection element. Use it for wire-format types and
    /// other boundaries whose plain shape a counterpart depends on.
    do_not_annotate: []const type = &.{},

    /// marshalRefOpaque lists Zig types that marshal to `myc.Ref(myc.Opaque)`
    /// instead of being annotated or plain-marshaled. Membership takes
    /// precedence over every other rule. Each listed type must provide
    /// `myceliumMarshal` and `myceliumUnmarshal`; mycelium never syncs an
    /// opaque ref, it only checks that the blob is already in the destination.
    marshalRefOpaque: []const type = &.{},

    /// typeOfMarshal returns the Mycelium type for the Zig type `T`,
    /// honoring this Marshaller's options.
    pub fn typeOfMarshal(comptime self: Marshaller, comptime T: type) type {
        return typeOfMarshalCtx(self, T);
    }

    /// annotates reports whether `T` should be compiled to a Distinct
    /// (Struct/TaggedUnion/Enum) under this Marshaller. Mycelium value types
    /// and the annotation machinery itself (TypeInfo/FieldInfo/EnumInfo/
    /// EnumValue) are never annotated, which terminates mark construction.
    fn annotates(comptime self: Marshaller, comptime T: type) bool {
        if (comptime self.isRefOpaque(T)) return false;
        if (comptime isAnnotationMachinery(T)) return false;
        if (comptime isNamespaceWire(T)) return false;
        if (comptime myc.isValue(T)) return false;
        // An explicit exclusion opts the type back out of the annotate-always
        // default.
        if (comptime self.excluded(T)) return false;
        return switch (@typeInfo(T)) {
            .@"struct" => true,
            .@"union" => |union_info| union_info.tag_type != null,
            .@"enum" => true,
            else => false,
        };
    }

    /// excluded reports whether `T` appears in do_not_annotate.
    fn excluded(comptime self: Marshaller, comptime T: type) bool {
        inline for (self.do_not_annotate) |E| {
            if (T == E) return true;
        }
        return false;
    }

    /// isRefOpaque reports whether `T` marshals to `myc.Ref(myc.Opaque)` under
    /// this Marshaller. Membership is resolved against this Marshaller's list
    /// and the type's own `pub const marshaller` declaration, so a type that
    /// opts itself in stays opaque in every Marshaller, including as a nested
    /// field or collection element.
    fn isRefOpaque(comptime self: Marshaller, comptime T: type) bool {
        inline for (self.marshalRefOpaque) |E| {
            if (T == E) return true;
        }
        inline for (marshallerOf(T).marshalRefOpaque) |E| {
            if (T == E) return true;
        }
        return false;
    }

    /// marshal converts a Zig value `x` of type `T` into the corresponding
    /// Mycelium value, writing any referenced blobs to `s`. Annotated
    /// structs/unions are wrapped in `values.Distinct` so the annotation
    /// survives, recursively through their fields.
    pub fn marshal(comptime self: Marshaller, comptime T: type, io: std.Io, s: stores.WO, x: T) !self.typeOfMarshal(T) {
        return marshalCtx(self, T, io, s, x);
    }

    /// unmarshal converts a Mycelium value of type
    /// `self.typeOfMarshal(T)` back into a Zig value of type `T`.
    /// Heap-allocated results (strings, lists, referenced values) are
    /// allocated from `allocator`.
    pub fn unmarshal(comptime self: Marshaller, comptime T: type, allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, x: self.typeOfMarshal(T)) !T {
        return unmarshalCtx(self, T, allocator, io, ro, x);
    }

    /// makeAnyValue marshals `value` into a Mycelium value and wraps it in an
    /// `AnyValue` with its type descriptor. The descriptor closure is derived
    /// at runtime (see deriveAnyType).
    pub fn makeAnyValue(comptime self: Marshaller, comptime T: type, io: std.Io, s: stores.WO, x: T) !values.AnyValue {
        const MT = comptime self.typeOfMarshal(T);
        const mx = try self.marshal(T, io, s, x);
        const at = try deriveAnyType(MT, io, s);
        const ref = try myc.post(MT, io, s, mx);
        return .{ .ref = .{ .cid = ref.cid }, ._type = at };
    }

    /// unwrapAnyValue verifies that `at` is a value of the Mycelium type
    /// corresponding to `T`, loads it, and unmarshals it into a `T`.
    /// Heap-allocated results are allocated from `alloc`.
    pub fn unwrapAnyValue(comptime self: Marshaller, comptime T: type, io: std.Io, alloc: std.mem.Allocator, s: stores.RO, at: values.AnyValue) !T {
        @setEvalBranchQuota(1_000_000);
        const MT = comptime self.typeOfMarshal(T);
        // Derive the expected descriptor at runtime against the Null store
        // (hash-only, no writes): CIDs are content-addressed, so this matches
        // the descriptor originally posted for the value regardless of store.
        const want = try deriveAnyType(MT, io, stores.Null.wo());
        if (at._type.type2 != want.type2 or at._type.ref.cid != want.ref.cid) {
            return error.TypeMismatch;
        }
        const x: MT = try values.load(MT, io, s, .{ .cid = at.ref.cid });
        return try self.unmarshal(T, alloc, io, s, x);
    }

    /// sync marshals `value` into a temporary store so the value's blob
    /// references are findable alongside those already in `src`, then copies
    /// every referenced blob from either source into `dst`.
    pub fn sync(comptime self: Marshaller, comptime T: type, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, value: T) !void {
        // Opaque refs are not synced by mycelium itself; the type's
        // myceliumSync explicitly writes the ref and everything it
        // references into the destination.
        if (comptime self.isRefOpaque(T)) {
            return value.myceliumSync(io, alloc, src, dst);
        }
        var tmp = stores.Mem.init(alloc);
        defer tmp.deinit();
        const mx = try self.marshal(T, io, tmp.wo(), value);
        const chain = [_]stores.RO{ src, tmp.ro() };
        try myc.sync(self.typeOfMarshal(T), io, alloc, stores.unionRO(&chain[0..]), dst, mx);
    }

    /// makeAnyValueCtx is makeAnyValue with a Ctx: each distinct marshaled
    /// type's descriptor closure is derived (and posted) once per Ctx instead
    /// of once per call.
    pub fn makeAnyValueCtx(comptime self: Marshaller, ctx: *Ctx, comptime T: type, io: std.Io, x: T) !values.AnyValue {
        const MT = comptime self.typeOfMarshal(T);
        const mx = try self.marshal(T, io, ctx.wo, x);
        const at = try ctx.anyTypeOf(MT, io);
        const ref = try myc.post(MT, io, ctx.wo, mx);
        return .{ .ref = .{ .cid = ref.cid }, ._type = at };
    }

    /// unwrapAnyValueCtx is unwrapAnyValue with a Ctx: the expected descriptor
    /// is derived once per Ctx instead of on every call.
    pub fn unwrapAnyValueCtx(comptime self: Marshaller, ctx: *Ctx, comptime T: type, io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, at: values.AnyValue) !T {
        @setEvalBranchQuota(1_000_000);
        const MT = comptime self.typeOfMarshal(T);
        const want = try ctx.anyTypeOf(MT, io);
        if (at._type.type2 != want.type2 or at._type.ref.cid != want.ref.cid) {
            return error.TypeMismatch;
        }
        const x: MT = try values.load(MT, io, ro, .{ .cid = at.ref.cid });
        return try self.unmarshal(T, alloc, io, ro, x);
    }
};

/// typeOfMarshalCtx is the mapping used by `Marshaller.typeOfMarshal`:
/// annotated structs -> Distinct(Struct Product), annotated tagged unions ->
/// Distinct(TaggedUnion Sum), everything else mapped plainly, with every
/// nested type mapped the same way.
fn typeOfMarshalCtx(comptime self: Marshaller, comptime T: type) type {
    @setEvalBranchQuota(1_000_000);
    if (comptime self.isRefOpaque(T)) return myc.Ref(myc.Opaque);
    if (comptime hasCustomWire(T)) return T.myceliumWire;
    if (comptime self.annotates(T)) {
        return values.Distinct(annotatedBase(self, T), Mark(T));
    }
    // Mycelium value types (bool, unsigned ints, void, arrays of values,
    // Ref, List, Sum, Product, ...) are stationary. Signed integers are not
    // supported even though `isValue` accepts them.
    if (comptime myc.isValue(T)) {
        // Fixed arrays are values abstractly, but a `myc.Product` field must
        // be a bit-packed `myc.Array`, not a raw `[N]T`.
        switch (@typeInfo(T)) {
            .array => |arr| return myc.Array(typeOfMarshalCtx(self, arr.child), arr.len),
            else => {},
        }
        if (comptime isSignedInt(T)) {
            @compileError("typeOfMarshal: only unsigned integers are supported");
        }
        return T;
    }

    return switch (@typeInfo(T)) {
        .array => |arr_info| myc.Array(typeOfMarshalCtx(self, arr_info.child), arr_info.len),
        .@"struct" => |struct_info| blk: {
            const field_types = comptime blk2: {
                var ft: [struct_info.field_types.len]type = undefined;
                for (struct_info.field_types, 0..) |field_type, i| {
                    ft[i] = typeOfMarshalCtx(self, field_type);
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
                    ft[i] = typeOfMarshalCtx(self, field_type);
                }
                break :blk2 ft;
            };
            break :blk values.Sum(&field_types);
        },
        .pointer => |ptr_info| switch (ptr_info.size) {
            .slice => values.List(typeOfMarshalCtx(self, ptr_info.child)),
            else => @compileError("typeOfMarshal: only slices are supported"),
        },
        .@"enum" => |enum_info| typeOfMarshalCtx(self, enum_info.tag_type),
        // `?T` maps to a 2-variant sum: tag 0 is None (void), tag 1 is Some (T).
        .optional => |opt_info| values.Sum(&.{ void, typeOfMarshalCtx(self, opt_info.child) }),
        else => @compileError("typeOfMarshal: unsupported Zig type " ++ @typeName(T)),
    };
}

/// annotatedBase is the base Product/Sum/Array of an annotated
/// struct/union/enum, with each field mapped recursively, so nested
/// structs/unions/enums are annotated too. An enum's base is its backing
/// integer type (an Array[Bit, n]).
fn annotatedBase(comptime self: Marshaller, comptime T: type) type {
    return switch (@typeInfo(T)) {
        .@"struct" => |struct_info| blk: {
            const field_types = comptime blk2: {
                var ft: [struct_info.field_types.len]type = undefined;
                for (struct_info.field_types, 0..) |field_type, i| {
                    ft[i] = typeOfMarshalCtx(self, field_type);
                }
                break :blk2 ft;
            };
            break :blk myc.Product(&field_types);
        },
        .@"union" => |union_info| blk: {
            if (union_info.tag_type == null) @compileError("annotatedBase: only tagged unions are supported");
            const field_types = comptime blk2: {
                var ft: [union_info.field_types.len]type = undefined;
                for (union_info.field_types, 0..) |field_type, i| {
                    ft[i] = typeOfMarshalCtx(self, field_type);
                }
                break :blk2 ft;
            };
            break :blk values.Sum(&field_types);
        },
        .@"enum" => |enum_info| enumTag(enum_info.tag_type),
        else => @compileError("annotatedBase: " ++ @typeName(T) ++ " is not a struct, union, or enum"),
    };
}

/// enumTag validates that an enum's backing integer is within the width the
/// Enum annotation supports, and returns it. The base of an Enum Distinct is
/// this backing integer type, i.e. mycelium's `Array[Bit, n]`.
pub fn enumTag(comptime Tag: type) type {
    if (@bitSizeOf(Tag) > myccanon.enum_max_width) {
        @compileError("enum backing type wider than " ++ std.fmt.comptimePrint("{d}", .{myccanon.enum_max_width}) ++ " bits is unsupported");
    }
    return Tag;
}

/// marshalCtx marshals `T`, wrapping every annotated struct/union in a
/// `values.Distinct`.
fn marshalCtx(comptime self: Marshaller, comptime T: type, io: std.Io, s: stores.WO, x: T) !typeOfMarshalCtx(self, T) {
    @setEvalBranchQuota(1_000_000);
    if (comptime self.isRefOpaque(T)) return try x.myceliumMarshal(io, s);
    if (comptime hasCustomWire(T)) return try x.myceliumMarshal(io, s);
    if (comptime self.annotates(T)) {
        return .{ .inner = try marshalBase(self, T, io, s, x) };
    }
    if (comptime myc.isValue(T)) {
        switch (@typeInfo(T)) {
            .array => |arr| return blk: {
                const M = typeOfMarshalCtx(self, T);
                var slots: [arr.len]typeOfMarshalCtx(self, arr.child) = undefined;
                for (0..arr.len) |i| slots[i] = try marshalCtx(self, arr.child, io, s, x[i]);
                break :blk M.init(slots);
            },
            else => {},
        }
        return x;
    }

    return switch (@typeInfo(T)) {
        .array => |arr_info| blk: {
            const M = typeOfMarshalCtx(self, T);
            var slots: [arr_info.len]typeOfMarshalCtx(self, arr_info.child) = undefined;
            for (0..arr_info.len) |i| {
                slots[i] = try marshalCtx(self, arr_info.child, io, s, x[i]);
            }
            break :blk M.init(slots);
        },
        .@"struct" => |struct_info| blk: {
            var out: typeOfMarshalCtx(self, T) = std.mem.zeroes(typeOfMarshalCtx(self, T));
            inline for (struct_info.field_names, struct_info.field_types, 0..) |field_name, field_type, i| {
                const fname = comptime std.fmt.comptimePrint("{d}", .{i});
                @field(out.data, fname) = try marshalCtx(self, field_type, io, s, @field(x, field_name));
            }
            break :blk out;
        },
        .@"union" => |union_info| blk: {
            if (union_info.tag_type == null) @compileError("marshal: only tagged unions are supported");
            const Marshaled = typeOfMarshalCtx(self, T);
            const Tag = union_info.tag_type.?;
            const active = std.meta.activeTag(x);
            inline for (union_info.field_names, union_info.field_types, 0..) |field_name, field_type, i| {
                if (active == @field(Tag, field_name)) {
                    const marshaled_value = try marshalCtx(self, field_type, io, s, @field(x, field_name));
                    break :blk Marshaled.init(Marshaled.fields[i], @intCast(i), marshaled_value);
                }
            }
            unreachable;
        },
        .pointer => |ptr_info| blk: {
            if (ptr_info.size != .slice) @compileError("marshal: only slices are supported");
            if (ptr_info.child == u8) break :blk try marshalString(io, s, x);
            break :blk try marshalListCtx(self, ptr_info.child, io, s, x);
        },
        .@"enum" => |enum_info| try marshalCtx(self, enum_info.tag_type, io, s, @backingInt(x)),
        .optional => |opt_info| blk: {
            const M = typeOfMarshalCtx(self, T);
            if (x == null) break :blk M.init(void, 0, {});
            const m = try marshalCtx(self, opt_info.child, io, s, x.?);
            break :blk M.init(typeOfMarshalCtx(self, opt_info.child), 1, m);
        },
        else => @compileError("marshal: unsupported Zig type " ++ @typeName(T)),
    };
}

/// marshalBase marshals the fields of an annotated struct/union into its base
/// Product/Sum, annotating nested structs/unions.
fn marshalBase(comptime self: Marshaller, comptime T: type, io: std.Io, s: stores.WO, x: T) !annotatedBase(self, T) {
    switch (@typeInfo(T)) {
        .@"struct" => |struct_info| {
            var out: annotatedBase(self, T) = std.mem.zeroes(annotatedBase(self, T));
            inline for (struct_info.field_names, struct_info.field_types, 0..) |field_name, field_type, i| {
                const fname = comptime std.fmt.comptimePrint("{d}", .{i});
                @field(out.data, fname) = try marshalCtx(self, field_type, io, s, @field(x, field_name));
            }
            return out;
        },
        .@"union" => |union_info| {
            const Marshaled = annotatedBase(self, T);
            const Tag = union_info.tag_type.?;
            const active = std.meta.activeTag(x);
            inline for (union_info.field_names, union_info.field_types, 0..) |field_name, field_type, i| {
                if (active == @field(Tag, field_name)) {
                    const marshaled_value = try marshalCtx(self, field_type, io, s, @field(x, field_name));
                    return Marshaled.init(Marshaled.fields[i], @intCast(i), marshaled_value);
                }
            }
            unreachable;
        },
        .@"enum" => return @backingInt(x),
        else => @compileError("marshalBase: " ++ @typeName(T) ++ " is not a struct, union, or enum"),
    }
}

/// unmarshalCtx reverses `marshalCtx`.
fn unmarshalCtx(comptime self: Marshaller, comptime T: type, allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, x: typeOfMarshalCtx(self, T)) !T {
    @setEvalBranchQuota(1_000_000);
    if (comptime self.isRefOpaque(T)) return try T.myceliumUnmarshal(io, allocator, ro, x);
    if (comptime hasCustomWire(T)) return try T.myceliumUnmarshal(io, allocator, ro, x);
    if (comptime self.annotates(T)) {
        return unmarshalBase(self, T, allocator, io, ro, x.inner);
    }
    if (comptime myc.isValue(T)) {
        switch (@typeInfo(T)) {
            .array => |arr| return blk: {
                const Child = arr.child;
                const MT = typeOfMarshalCtx(self, Child);
                const Raw = @Int(.unsigned, @bitSizeOf(MT));
                var out: T = undefined;
                inline for (0..arr.len) |i| {
                    const bits: Raw = @truncate(x.slots >> @intCast(i * @bitSizeOf(MT)));
                    out[i] = try unmarshalCtx(self, Child, allocator, io, ro, @bitCast(bits));
                }
                break :blk out;
            },
            else => {},
        }
        return x;
    }

    return switch (@typeInfo(T)) {
        .array => |arr_info| blk: {
            const Child = arr_info.child;
            const MT = typeOfMarshalCtx(self, Child);
            const Raw = @Int(.unsigned, @bitSizeOf(MT));
            var out: T = undefined;
            inline for (0..arr_info.len) |i| {
                const bits: Raw = @truncate(x.slots >> @intCast(i * @bitSizeOf(MT)));
                out[i] = try unmarshalCtx(self, Child, allocator, io, ro, @bitCast(bits));
            }
            break :blk out;
        },
        .@"struct" => |struct_info| blk: {
            var out: T = undefined;
            inline for (struct_info.field_names, struct_info.field_types, 0..) |field_name, field_type, i| {
                const fname = comptime std.fmt.comptimePrint("{d}", .{i});
                @field(out, field_name) = try unmarshalCtx(self, field_type, allocator, io, ro, @field(x.data, fname));
            }
            break :blk out;
        },
        .@"union" => |union_info| {
            if (union_info.tag_type == null) @compileError("unmarshal: only tagged unions are supported");
            const Marshaled = typeOfMarshalCtx(self, T);
            const fields = Marshaled.fields;
            const tag_i = x.tag;
            inline for (union_info.field_names, union_info.field_types, 0..) |field_name, field_type, i| {
                if (tag_i == i) {
                    if (comptime @bitSizeOf(fields[i]) == 0) {
                        return @unionInit(T, field_name, {});
                    }
                    const Raw = @Int(.unsigned, @bitSizeOf(fields[i]));
                    const payload: fields[i] = @bitCast(@as(Raw, @truncate(x.data)));
                    const value = try unmarshalCtx(self, field_type, allocator, io, ro, payload);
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
            const MT = comptime typeOfMarshalCtx(self, Child);
            const bits = @bitSizeOf(MT);
            const blob_len = (x.len * bits + 7) / 8;
            const blob = try allocator.alloc(u8, blob_len);
            defer allocator.free(blob);
            const n = try ro.get(io, x.ref.cid, blob);
            if (n != blob_len) return error.InvalidLoadSize;
            const out = try allocator.alloc(Child, x.len);
            errdefer allocator.free(out);
            for (0..x.len) |i| {
                out[i] = try unmarshalCtx(self, Child, allocator, io, ro, sliceElem(MT, blob, i));
            }
            break :blk out;
        },
        .@"enum" => |enum_info| blk: {
            const i = try unmarshalCtx(self, enum_info.tag_type, allocator, io, ro, x);
            break :blk @fromBackingInt(@intCast(i));
        },
        .optional => |opt_info| blk: {
            if (x.tag == 0) break :blk null;
            const Payload = typeOfMarshalCtx(self, opt_info.child);
            const Raw = @Int(.unsigned, @bitSizeOf(Payload));
            const payload: Payload = @bitCast(@as(Raw, @truncate(x.data)));
            break :blk try unmarshalCtx(self, opt_info.child, allocator, io, ro, payload);
        },
        else => @compileError("unmarshal: unsupported Zig type " ++ @typeName(T)),
    };
}

/// unmarshalBase reverses `marshalBase`.
fn unmarshalBase(comptime self: Marshaller, comptime T: type, allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, x: annotatedBase(self, T)) !T {
    switch (@typeInfo(T)) {
        .@"struct" => |struct_info| {
            var out: T = undefined;
            inline for (struct_info.field_names, struct_info.field_types, 0..) |field_name, field_type, i| {
                const fname = comptime std.fmt.comptimePrint("{d}", .{i});
                @field(out, field_name) = try unmarshalCtx(self, field_type, allocator, io, ro, @field(x.data, fname));
            }
            return out;
        },
        .@"union" => |union_info| {
            const Marshaled = annotatedBase(self, T);
            const fields = Marshaled.fields;
            const tag_i = x.tag;
            inline for (union_info.field_names, union_info.field_types, 0..) |field_name, field_type, i| {
                if (tag_i == i) {
                    if (comptime @bitSizeOf(fields[i]) == 0) {
                        return @unionInit(T, field_name, {});
                    }
                    const Raw = @Int(.unsigned, @bitSizeOf(fields[i]));
                    const payload: fields[i] = @bitCast(@as(Raw, @truncate(x.data)));
                    const value = try unmarshalCtx(self, field_type, allocator, io, ro, payload);
                    return @unionInit(T, field_name, value);
                }
            }
            return error.InvalidSumTag;
        },
        .@"enum" => return @as(T, @fromBackingInt(x)),
        else => @compileError("unmarshalBase: " ++ @typeName(T) ++ " is not a struct, union, or enum"),
    }
}

/// sliceElem extracts the `i`th element from a bit-packed list blob: `bits`
/// bits starting at `i * bits`, LSB-first, matching values.List(T).init.
/// sliceElem extracts the `i`th element from a bit-packed list blob. Elements
/// are packed with no padding, so element `i` starts at bit `i * bits`. The
/// extraction shifts whole bytes; only an unaligned or sub-byte element needs
/// the general path, and even that is O(bytes) rather than O(bits).
fn sliceElem(comptime MT: type, blob: []const u8, i: usize) MT {
    const bits = @bitSizeOf(MT);
    const n_bytes = (bits + 7) / 8;
    var elem: MT = undefined;
    const eb: *[n_bytes]u8 = @ptrCast(&elem);
    const beg = i * bits;
    const byte_off = beg / 8;
    const bit_off: u3 = @intCast(beg % 8);
    if (bit_off == 0) {
        @memcpy(eb, blob[byte_off..][0..n_bytes]);
    } else {
        const shift_up: u3 = @intCast(8 - @as(u4, bit_off));
        var j: usize = 0;
        while (j < n_bytes) : (j += 1) {
            const lo: u8 = if (byte_off + j < blob.len) blob[byte_off + j] else 0;
            const hi: u8 = if (byte_off + j + 1 < blob.len) blob[byte_off + j + 1] else 0;
            eb[j] = (lo >> bit_off) | (hi << shift_up);
        }
    }
    if (bits % 8 != 0) {
        eb[n_bytes - 1] &= (@as(u8, 1) << @intCast(bits % 8)) - 1;
    }
    return elem;
}

/// marshalString writes a byte slice to the store and returns the
/// canonical Mycelium `String` (a `List` of bytes) referring to it.
fn marshalString(io: std.Io, wo: stores.WO, str: []const u8) !values.String {
    if (str.len > std.math.maxInt(u32)) return error.StringTooLong;
    return myc.String.init(io, wo, str);
}

/// marshalListCtx marshals each element of `xs` via `marshalCtx` and
/// builds the list with mycelium's own `List(T).init`, so the blob layout
/// (elements bit-packed back-to-back) is the canonical mycelium layout
/// rather than a zigcelium-specific one.
fn marshalListCtx(comptime self: Marshaller, comptime T: type, io: std.Io, wo: stores.WO, xs: []const T) !values.List(typeOfMarshalCtx(self, T)) {
    const MT = comptime typeOfMarshalCtx(self, T);
    if (xs.len > std.math.maxInt(u32)) return error.ListTooLong;
    const ms = try std.heap.smp_allocator.alloc(MT, xs.len);
    defer std.heap.smp_allocator.free(ms);
    for (xs, 0..) |x, i| {
        ms[i] = try marshalCtx(self, T, io, wo, x);
    }
    // Zero-copy when the marshaled element's native layout already is the
    // packed wire layout; otherwise repack into a temporary buffer.
    if (comptime @bitSizeOf(MT) % 8 == 0 and @sizeOf(MT) * 8 == @bitSizeOf(MT) and
        @import("builtin").cpu.arch.endian() == .little)
    {
        return try values.List(MT).init(io, wo, ms);
    }
    return try values.List(MT).initPacked(io, std.heap.smp_allocator, wo, ms);
}

// ---------------------------------------------------------------------------
// Runtime type-descriptor derivation
//
// mycelium's descriptor derivation evaluates the full descriptor closure
// (recursive Blake3 hashes). `deriveAnyType` mirrors mycelium's
// `anyTypeOf`/`typeOf` structurally — deriving and posting descriptors
// through the public mycelium API at runtime — and never evaluates a
// `values.zig` `mtype` decl for the container kinds (Sum/Product/Array/
// Ref/List/Proc), which are the expensive ones. Descriptors are
// content-addressed, so runtime-derived descriptors are byte-identical
// (same CIDs) to comptime-derived ones.

/// deriveAnyType computes the mycelium AnyType descriptor for the *marshaled*
/// type `T` (i.e. `typeOfMarshal(X)` for a Zig type `X`), posting the full
/// descriptor closure to `wo`.
pub fn deriveAnyType(comptime T: type, io: std.Io, wo: stores.WO) anyerror!myc.AnyType {
    // An annotated struct/union/enum is a values.Distinct: derive its
    // descriptor structurally (base type + TypeInfo/EnumInfo mark) so nested
    // annotations are honored. An Enum's base is an N-bit integer, which
    // derives to Array[Bit, n] including n == 1.
    if (comptime isDistinct(T)) {
        const base = @field(T, "base_elem");
        const base_at = try deriveAnyType(base, io, wo);
        const mark = try T.mark(io, wo);
        return myc.AnyType.initDyn(io, wo, .{ .distinct = .{ .base = base_at, .mark = mark } });
    }
    switch (@typeInfo(T)) {
        .bool => return myc.AnyType.init(myc.BitType, io, wo, myc.BitType{}),
        .int => |i| {
            // Every unsigned integer (including u1) is Array[Bit, n]: a
            // width-n bit string. The leaf Bit is a lone bit (bool).
            const bit_at = try myc.AnyType.init(myc.BitType, io, wo, myc.BitType{});
            return myc.AnyType.init(myc.ArrayType, io, wo, .{
                .elem = bit_at,
                .len = @intCast(i.bits),
            });
        },
        .void => {
            // Route through dyn.Type.post so the empty-product descriptor
            // salts the same way the spore compile's void typing does
            // (values.post's storeKey would key this ref-less type with 0).
            return myc.AnyType.initDyn(io, wo, .{ .product = &.{} });
        },
        .array => |a| {
            const elem_at = try deriveAnyType(a.child, io, wo);
            return myc.AnyType.init(myc.ArrayType, io, wo, .{
                .elem = elem_at,
                .len = @intCast(a.len),
            });
        },
        .pointer => |p| {
            const elem_at = try deriveAnyType(p.child, io, wo);
            const Desc = if (p.size == .slice) myc.ListType else myc.RefType;
            return myc.AnyType.init(Desc, io, wo, .{ .elem = elem_at });
        },
        .@"opaque" => return .{ .ref = .{ .cid = try wo.post(io, 0, &.{}) }, .type2 = myc.Type2.Opaque },
        .@"struct", .@"union" => {
            if (comptime myc.isValue(T)) return deriveValueType(T, io, wo);
            @compileError("deriveAnyType: unsupported type " ++ @typeName(T) ++ "; pass the marshaled type, e.g. typeOfMarshal(T)");
        },
        else => @compileError("deriveAnyType: unsupported type " ++ @typeName(T)),
    }
}

/// deriveValueType derives the descriptor of a mycelium value type (a type
/// constructed by mycelium's Array/Ref/Sum/Product/List/Proc/... builders)
/// from its structure, dispatching on the shape each builder produces. It
/// never evaluates the type's `mtype` decl (which recursively computes
/// comptime descriptor CIDs); unrecognized shapes fall back to the type's
/// `mtype`, which is cheap for leaf kinds and always correct.
fn deriveValueType(comptime T: type, io: std.Io, wo: stores.WO) anyerror!myc.AnyType {
    // values.Tree wraps a recursive node type; its node descriptor contains
    // Self sentinels for recursive edges.
    if (comptime @hasDecl(T, "is_tree") and @hasField(T, "node")) {
        const node_at = try deriveAnyType(@FieldType(T, "node"), io, wo);
        return myc.AnyType.initDyn(io, wo, .{ .tree = .{ .node = node_at } });
    }
    // values.Sum: `fields` decl plus `data`/`tag` fields.
    if (comptime @hasDecl(T, "fields") and @hasField(T, "tag")) {
        const fields = comptime @field(T, "fields");
        return deriveSumProduct(myc.SumType(fields.len), fields, io, wo);
    }
    // values.Product: `fields` decl plus a `data` field.
    if (comptime @hasDecl(T, "fields")) {
        const fields = comptime @field(T, "fields");
        return deriveSumProduct(myc.ProductType(fields.len), fields, io, wo);
    }
    // values.Array: `elem` decl plus a `slots` field (and a `len` decl).
    if (comptime @hasDecl(T, "elem") and @hasField(T, "slots")) {
        const elem_at = try deriveAnyType(@field(T, "elem"), io, wo);
        return myc.AnyType.init(myc.ArrayType, io, wo, .{
            .elem = elem_at,
            .len = @field(T, "len"),
        });
    }
    // values.List: `elem` decl plus `ref`/`len` fields.
    if (comptime @hasDecl(T, "elem") and @hasField(T, "ref")) {
        const elem_at = try deriveAnyType(@field(T, "elem"), io, wo);
        return myc.AnyType.init(myc.ListType, io, wo, .{ .elem = elem_at });
    }
    // values.Ref: `elem` decl plus a `cid` field.
    if (comptime @hasDecl(T, "elem") and @hasField(T, "cid")) {
        const elem_at = try deriveAnyType(@field(T, "elem"), io, wo);
        return myc.AnyType.init(myc.RefType, io, wo, .{ .elem = elem_at });
    }
    // values.Proc: `in`/`out` decls plus a `prog` field. The in/out types may
    // be annotated Zig types, which are mapped through the default marshaller
    // (mycelium value types pass through unchanged) before deriving.
    if (comptime @hasDecl(T, "in") and @hasDecl(T, "out")) {
        const Default: Marshaller = .{};
        const In = comptime Default.typeOfMarshal(@field(T, "in"));
        const Out = comptime Default.typeOfMarshal(@field(T, "out"));
        const in_at = try deriveAnyType(In, io, wo);
        const out_at = try deriveAnyType(Out, io, wo);
        return myc.AnyType.init(myc.ProcType, io, wo, .{ .in = in_at, .out = out_at });
    }
    // values.Port: `motor`/`sensor` decls plus a `token` field. The motor and
    // sensor types may be annotated Zig types (e.g. JobReq/JobResp), so map
    // them through the default marshaller (mycelium value types pass through
    // unchanged) before deriving, mirroring the Proc branch above.
    if (comptime @hasDecl(T, "motor") and @hasDecl(T, "sensor") and @hasField(T, "token")) {
        const Default: Marshaller = .{};
        const Motor = comptime Default.typeOfMarshal(@field(T, "motor"));
        const Sensor = comptime Default.typeOfMarshal(@field(T, "sensor"));
        const motor_at = try deriveAnyType(Motor, io, wo);
        const sensor_at = try deriveAnyType(Sensor, io, wo);
        return myc.AnyType.init(myc.PortType, io, wo, .{ .motor = motor_at, .sensor = sensor_at });
    }
    // Leaf kinds (AnyValue, AnyType, AnyProg, Prog, Port, ...): their mtype
    // (method or constant) gives the canonical dyn.Type, which we post via
    // initDyn. Call syncMType when it exists so the descriptor closure is
    // posted to `wo` (Run and Lazy also reach this fallback).
    if (comptime !@hasDecl(T, "mtype")) return error.UnknownType;
    const dt: myc.DynType = if (comptime @hasDecl(T, "syncMType"))
        try T.syncMType(io, wo)
    else if (@typeInfo(@TypeOf(T.mtype)) == .@"fn")
        try T.mtype()
    else
        @as(myc.dyn.Type, T.mtype);
    return myc.AnyType.initDyn(io, wo, dt);
}

/// deriveSumProduct posts a Sum(n)/Product(n) descriptor whose fields are the
/// runtime-derived descriptors of `fields`, byte-identical to mycelium's
/// comptime packAnyTypes packing.
fn deriveSumProduct(comptime Desc: type, comptime fields: []const type, io: std.Io, wo: stores.WO) anyerror!myc.AnyType {
    const n = fields.len;
    var children: [n]myc.AnyType = undefined;
    inline for (fields, 0..) |f, i| {
        children[i] = try deriveAnyType(f, io, wo);
    }
    // Post through the dyn path so the payload's salt matches dyn.Type.post
    // (the Type(n) descriptor types hold children in packed slots, which
    // storeKey cannot see refs through).
    const dt: myc.DynType = if (Desc == myc.SumType(n))
        .{ .sum = children[0..] }
    else
        .{ .product = children[0..] };
    return myc.AnyType.initDyn(io, wo, dt);
}

// ---------------------------------------------------------------------------
// Annotated Structs and TaggedUnions
//
// A myccanon Struct/TaggedUnion is a mycelium Distinct whose base is a
// Product/Sum AnyType and whose mark is a TypeInfo AnyValue. `Mark(T)`
// supplies that mark at runtime for a Zig struct/union; `values.Distinct`
// uses it in its mtype. The canonical TypeInfo/Struct definitions and the
// Struct/TaggedUnion recognizers live in myccanon.

/// isAnnotationMachinery reports whether `T` is part of building the mark
/// itself. Such types are never annotated, which terminates recursion.
fn isAnnotationMachinery(comptime T: type) bool {
    if (T == myccanon.TypeInfo or T == myccanon.FieldInfo) return true;
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"opaque" => @hasDecl(T, "is_enum_machinery"),
        else => false,
    };
}

/// isNamespaceWire reports whether `T` is a namespace boundary type: the
/// myccanon.NS entry. Namespaces are wire values, so every marshaller keeps
/// them plain: NS marshals as `(#List (#Product String AnyValue))`, the shape
/// the spore stdlib's core:ns declares, and annotating entries as Structs
/// would give a namespace a descriptor `ns.NS` does not name. NS itself is a
/// mycelium `List` value, so `myc.isValue` already keeps it plain; its entry
/// type is the one that needs the explicit exclusion.
fn isNamespaceWire(comptime T: type) bool {
    return T == myccanon.NSEntry;
}

/// typeInfoFor builds the myccanon TypeInfo for a Zig struct/union from its
/// field names, in declaration order.
fn typeInfoFor(comptime T: type) myccanon.TypeInfo {
    const fields = comptime typeInfoFields(T);
    return .{ .fields = fields };
}

/// enumInfoFor builds the myccanon EnumInfo for a Zig enum from its variant
/// names and values, in declaration order.
fn enumInfoFor(comptime T: type) myccanon.EnumInfo(enumTag(@typeInfo(T).@"enum".tag_type)) {
    const e = @typeInfo(T).@"enum";
    const Base = enumTag(e.tag_type);
    const array: [e.field_names.len]myccanon.EnumValue(Base) = comptime blk: {
        var a: [e.field_names.len]myccanon.EnumValue(Base) = undefined;
        for (e.field_names, e.field_values, 0..) |name, value, i| {
            a[i] = .{ .name = name, .value = @intCast(value) };
        }
        break :blk a;
    };
    return .{ .values = array[0..] };
}

fn typeInfoFields(comptime T: type) []const myccanon.FieldInfo {
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            const array: [s.field_names.len]myccanon.FieldInfo = comptime blk: {
                var a: [s.field_names.len]myccanon.FieldInfo = undefined;
                for (s.field_names, 0..) |name, i| a[i] = .{ .name = name, .index = @intCast(i) };
                break :blk a;
            };
            return array[0..];
        },
        .@"union" => |u| {
            const array: [u.field_names.len]myccanon.FieldInfo = comptime blk: {
                var a: [u.field_names.len]myccanon.FieldInfo = undefined;
                for (u.field_names, 0..) |name, i| a[i] = .{ .name = name, .index = @intCast(i) };
                break :blk a;
            };
            return array[0..];
        },
        else => @compileError("typeInfoFor: " ++ @typeName(T) ++ " is not a struct or union"),
    }
}

/// Mark is the mark function used by `values.Distinct` for annotated Zig
/// structs/unions/enums. It rebuilds the TypeInfo/EnumInfo AnyValue at
/// runtime through the canonical myccanon annotation path. Each `T` yields a
/// distinct function, so Distinct types are distinct per type.
pub fn Mark(comptime T: type) *const fn (std.Io, stores.WO) anyerror!myc.AnyValue {
    const S = struct {
        fn mark(io: std.Io, s: stores.WO) anyerror!myc.AnyValue {
            switch (@typeInfo(T)) {
                .@"enum" => {
                    const Base = enumTag(@typeInfo(T).@"enum".tag_type);
                    const info = comptime enumInfoFor(T);
                    const d = try myccanon.annotatedEnumType(Base, io, s, info, undefined);
                    return d.mark;
                },
                else => {
                    const info = comptime typeInfoFor(T);
                    const d = try myccanon.annotatedType(io, s, undefined, info, undefined);
                    return d.mark;
                },
            }
        }
    };
    return &S.mark;
}

/// Ctx caches runtime-derived type descriptors for a single target store.
/// Descriptors are content-addressed, so a cached AnyType is valid anywhere;
/// the `wo` bound at init is where not-yet-cached descriptors are posted.
/// Create one per compilation and pass it to the `*Ctx` entry points.
pub const Ctx = struct {
    alloc: std.mem.Allocator,
    wo: stores.WO,
    cache: std.StringHashMap(myc.AnyType),
    /// lock guards `cache`: callers marshal from many threads (a build's
    /// target futures, a planner's parse tasks), and the first derivation of
    /// each type posts descriptors to the store.
    lock: std.Io.Mutex = .init,

    pub fn init(alloc: std.mem.Allocator, wo: stores.WO) Ctx {
        return .{
            .alloc = alloc,
            .wo = wo,
            .cache = std.StringHashMap(myc.AnyType).init(alloc),
        };
    }

    pub fn deinit(self: *Ctx) void {
        self.cache.deinit();
    }

    /// anyTypeOf derives (or returns the cached) descriptor for the marshaled
    /// type `T`, posting any not-yet-cached descriptors to this Ctx's store.
    pub fn anyTypeOf(self: *Ctx, comptime T: type, io: std.Io) !myc.AnyType {
        const name = @typeName(T);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        if (self.cache.get(name)) |at| return at;
        const at = try deriveAnyType(T, io, self.wo);
        try self.cache.put(name, at);
        return at;
    }
};

/// assertType returns `x` unchanged, or raises a compile error if
/// `can_marshal(x)` is false.
pub fn assertType(x: type) type {
    if (!can_marshal(x)) {
        const msg = std.fmt.comptimePrint("%v cannot be used as mycelium type", x);
        @compileError(msg);
    }
    return x;
}

fn isSignedInt(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int => |int_info| int_info.signedness == .signed,
        else => false,
    };
}

/// isDistinct reports whether `T` is a `values.Distinct` value type.
fn isDistinct(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"opaque" => @hasDecl(T, "is_distinct"),
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Default-option wrappers.

pub fn typeOfMarshal(T: type) type {
    return (Marshaller{}).typeOfMarshal(T);
}

pub fn marshal(comptime T: type, io: std.Io, s: stores.WO, x: T) !typeOfMarshal(T) {
    return (Marshaller{}).marshal(T, io, s, x);
}

pub fn unmarshal(comptime T: type, allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, x: typeOfMarshal(T)) !T {
    return (Marshaller{}).unmarshal(T, allocator, io, ro, x);
}

pub fn makeAnyValue(comptime T: type, io: std.Io, s: stores.WO, x: T) !values.AnyValue {
    return (Marshaller{}).makeAnyValue(T, io, s, x);
}

pub fn unwrapAnyValue(comptime T: type, io: std.Io, alloc: std.mem.Allocator, s: stores.RO, at: values.AnyValue) !T {
    return (Marshaller{}).unwrapAnyValue(T, io, alloc, s, at);
}

pub fn sync(comptime T: type, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO, value: T) !void {
    return (Marshaller{}).sync(T, io, alloc, src, dst, value);
}

pub fn makeAnyValueCtx(ctx: *Ctx, comptime T: type, io: std.Io, x: T) !values.AnyValue {
    return (Marshaller{}).makeAnyValueCtx(ctx, T, io, x);
}

pub fn unwrapAnyValueCtx(ctx: *Ctx, comptime T: type, io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, at: values.AnyValue) !T {
    return (Marshaller{}).unwrapAnyValueCtx(ctx, T, io, alloc, ro, at);
}

/// marshallerOf returns the Marshaller a type opts into via a `pub const
/// marshaller: Marshaller` declaration, or the default (plain) Marshaller
/// when it declares none. Only struct/union/enum/opaque types can carry a
/// decl, so every other type resolves to the default.
pub fn marshallerOf(comptime T: type) Marshaller {
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => if (@hasDecl(T, "marshaller")) {
            return T.marshaller;
        },
        else => {},
    }
    return .{};
}
