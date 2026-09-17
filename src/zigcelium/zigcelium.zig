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
//! `Marshaller` carries options that affect marshalling. Types listed in
//! `annotated_types` are compiled to a `values.Distinct` whose mark is a
//! myccanon TypeInfo (a mycelium `Struct`/`TaggedUnion`) instead of a plain
//! Product/Sum. Annotation applies to the *top-level* type passed to
//! `marshal`/`unmarshal`; fields keep their plain mappings, because a myccanon
//! Struct's base Product is exactly the plain Product of its field types. The
//! default `Marshaller{}` (empty list) reproduces the mappings above exactly.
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

/// Marshaller carries options that affect marshalling. All fields default,
/// so the module-level functions are thin wrappers over `Marshaller{}`.
///
/// Methods take a `comptime self` so that the options are known at compile
/// time; this lets them change the returned Zig type (e.g. a struct maps to
/// `values.Distinct` rather than `myc.Product`).
pub const Marshaller = struct {
    /// annotated_types lists the top-level Zig types that compile to a
    /// myccanon Struct/TaggedUnion (a `values.Distinct`) rather than a plain
    /// Product/Sum. Entries must be struct or tagged-union types; anything
    /// else is a compile error. Fields of a listed type keep their plain
    /// mappings.
    annotated_types: []const type = &.{},

    /// typeOfMarshal returns the Mycelium type for the Zig type `T`,
    /// honoring this Marshaller's options.
    pub fn typeOfMarshal(comptime self: Marshaller, comptime T: type) type {
        if (comptime self.annotates(T)) {
            return values.Distinct(typeOfMarshalPlain(T), Mark(T));
        }
        return typeOfMarshalPlain(T);
    }

    /// annotates reports whether `T` should be compiled to a Distinct
    /// (Struct/TaggedUnion) under this Marshaller. Mycelium value types and
    /// the annotation machinery itself (TypeInfo/FieldInfo) are never
    /// annotated, which terminates mark construction.
    fn annotates(comptime self: Marshaller, comptime T: type) bool {
        if (comptime isAnnotationMachinery(T)) return false;
        if (comptime myc.isValue(T)) return false;
        inline for (self.annotated_types) |A| {
            if (T == A) switch (@typeInfo(T)) {
                .@"struct" => return true,
                .@"union" => |union_info| {
                    if (union_info.tag_type != null) return true;
                    @compileError("annotated_types: " ++ @typeName(T) ++ " is an untagged union");
                },
                else => @compileError("annotated_types: " ++ @typeName(T) ++ " is not a struct or tagged union"),
            };
        }
        return false;
    }

    /// marshal converts a Zig value `x` of type `T` into the corresponding
    /// Mycelium value, writing any referenced blobs to `s`. If `T` is listed
    /// in `annotated_types`, it is wrapped in `values.Distinct` so the
    /// annotation survives.
    pub fn marshal(comptime self: Marshaller, comptime T: type, io: std.Io, s: stores.WO, x: T) !self.typeOfMarshal(T) {
        if (comptime self.annotates(T)) {
            const base = try marshalPlain(T, io, s, x);
            return .{ .inner = base };
        }
        return marshalPlain(T, io, s, x);
    }

    /// unmarshal converts a Mycelium value of type
    /// `self.typeOfMarshal(T)` back into a Zig value of type `T`.
    /// Heap-allocated results (strings, lists, referenced values) are
    /// allocated from `allocator`.
    pub fn unmarshal(comptime self: Marshaller, comptime T: type, allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, x: self.typeOfMarshal(T)) !T {
        if (comptime self.annotates(T)) {
            return unmarshalPlain(T, allocator, io, ro, x.inner);
        }
        return unmarshalPlain(T, allocator, io, ro, x);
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
};

/// typeOfMarshalPlain is the un-annotated mapping: structs -> Product,
/// tagged unions -> Sum, and every nested type mapped the same way.
fn typeOfMarshalPlain(comptime T: type) type {
    @setEvalBranchQuota(1_000_000);
    // Mycelium value types (unsigned ints, void, arrays of values, Ref,
    // List, Sum, Product, ...) are stationary. Signed integers are not
    // supported even though `isValue` accepts them.
    if (comptime myc.isValue(T)) {
        if (comptime isSignedInt(T)) {
            @compileError("typeOfMarshal: only unsigned integers are supported");
        }
        return T;
    }

    return switch (@typeInfo(T)) {
        .array => |arr_info| [arr_info.len]typeOfMarshalPlain(arr_info.child),
        .@"struct" => |struct_info| blk: {
            const field_types = comptime blk2: {
                var ft: [struct_info.field_types.len]type = undefined;
                for (struct_info.field_types, 0..) |field_type, i| {
                    ft[i] = typeOfMarshalPlain(field_type);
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
                    ft[i] = typeOfMarshalPlain(field_type);
                }
                break :blk2 ft;
            };
            break :blk values.Sum(&field_types);
        },
        .pointer => |ptr_info| switch (ptr_info.size) {
            .slice => values.List(typeOfMarshalPlain(ptr_info.child)),
            else => @compileError("typeOfMarshal: only slices are supported"),
        },
        .@"enum" => |enum_info| typeOfMarshalPlain(enum_info.tag_type),
        // `?T` maps to a 2-variant sum: tag 0 is None (void), tag 1 is Some (T).
        .optional => |opt_info| values.Sum(&.{ void, typeOfMarshalPlain(opt_info.child) }),
        else => @compileError("typeOfMarshal: unsupported Zig type " ++ @typeName(T)),
    };
}

/// marshalPlain marshals `T` without annotating any struct/union.
fn marshalPlain(comptime T: type, io: std.Io, s: stores.WO, x: T) !typeOfMarshalPlain(T) {
    @setEvalBranchQuota(1_000_000);
    if (comptime myc.isValue(T)) return x;

    return switch (@typeInfo(T)) {
        .array => |arr_info| blk: {
            var out: typeOfMarshalPlain(T) = undefined;
            for (0..arr_info.len) |i| {
                out[i] = try marshalPlain(arr_info.child, io, s, x[i]);
            }
            break :blk out;
        },
        .@"struct" => |struct_info| blk: {
            var out: typeOfMarshalPlain(T) = std.mem.zeroes(typeOfMarshalPlain(T));
            inline for (struct_info.field_names, struct_info.field_types, 0..) |field_name, field_type, i| {
                const fname = comptime std.fmt.comptimePrint("{d}", .{i});
                @field(out.data, fname) = try marshalPlain(field_type, io, s, @field(x, field_name));
            }
            break :blk out;
        },
        .@"union" => |union_info| blk: {
            if (union_info.tag_type == null) @compileError("marshal: only tagged unions are supported");
            const Marshaled = typeOfMarshalPlain(T);
            const Tag = union_info.tag_type.?;
            const active = std.meta.activeTag(x);
            inline for (union_info.field_names, union_info.field_types, 0..) |field_name, field_type, i| {
                if (active == @field(Tag, field_name)) {
                    const marshaled_value = try marshalPlain(field_type, io, s, @field(x, field_name));
                    break :blk Marshaled.init(Marshaled.fields[i], @intCast(i), marshaled_value);
                }
            }
            unreachable;
        },
        .pointer => |ptr_info| blk: {
            if (ptr_info.size != .slice) @compileError("marshal: only slices are supported");
            if (ptr_info.child == u8) break :blk try marshalString(io, s, x);
            break :blk try marshalListPlain(ptr_info.child, io, s, x);
        },
        .@"enum" => |enum_info| try marshalPlain(enum_info.tag_type, io, s, @backingInt(x)),
        .optional => |opt_info| blk: {
            const M = typeOfMarshalPlain(T);
            if (x == null) break :blk M.init(void, 0, {});
            const m = try marshalPlain(opt_info.child, io, s, x.?);
            break :blk M.init(typeOfMarshalPlain(opt_info.child), 1, m);
        },
        else => @compileError("marshal: unsupported Zig type " ++ @typeName(T)),
    };
}

/// unmarshalPlain reverses `marshalPlain`.
fn unmarshalPlain(comptime T: type, allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, x: typeOfMarshalPlain(T)) !T {
    @setEvalBranchQuota(1_000_000);
    if (comptime myc.isValue(T)) return x;

    return switch (@typeInfo(T)) {
        .array => |arr_info| blk: {
            var out: T = undefined;
            for (0..arr_info.len) |i| {
                out[i] = try unmarshalPlain(arr_info.child, allocator, io, ro, x[i]);
            }
            break :blk out;
        },
        .@"struct" => |struct_info| blk: {
            var out: T = undefined;
            inline for (struct_info.field_names, struct_info.field_types, 0..) |field_name, field_type, i| {
                const fname = comptime std.fmt.comptimePrint("{d}", .{i});
                @field(out, field_name) = try unmarshalPlain(field_type, allocator, io, ro, @field(x.data, fname));
            }
            break :blk out;
        },
        .@"union" => |union_info| {
            if (union_info.tag_type == null) @compileError("unmarshal: only tagged unions are supported");
            const Marshaled = typeOfMarshalPlain(T);
            const fields = Marshaled.fields;
            const tag_i = x.tag;
            inline for (union_info.field_names, union_info.field_types, 0..) |field_name, field_type, i| {
                if (tag_i == i) {
                    if (comptime @bitSizeOf(fields[i]) == 0) {
                        return @unionInit(T, field_name, {});
                    }
                    const Raw = @Int(.unsigned, @bitSizeOf(fields[i]));
                    const payload: fields[i] = @bitCast(@as(Raw, @truncate(x.data)));
                    const value = try unmarshalPlain(field_type, allocator, io, ro, payload);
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
            const MT = comptime typeOfMarshalPlain(Child);
            const bits = @bitSizeOf(MT);
            const blob_len = (x.len * bits + 7) / 8;
            const blob = try allocator.alloc(u8, blob_len);
            defer allocator.free(blob);
            const n = try ro.get(io, x.ref.cid, blob);
            if (n != blob_len) return error.InvalidLoadSize;
            const out = try allocator.alloc(Child, x.len);
            errdefer allocator.free(out);
            for (0..x.len) |i| {
                out[i] = try unmarshalPlain(Child, allocator, io, ro, sliceElem(MT, blob, i));
            }
            break :blk out;
        },
        .@"enum" => |enum_info| blk: {
            const i = try unmarshalPlain(enum_info.tag_type, allocator, io, ro, x);
            break :blk @fromBackingInt(@intCast(i));
        },
        .optional => |opt_info| blk: {
            if (x.tag == 0) break :blk null;
            const Payload = typeOfMarshalPlain(opt_info.child);
            const Raw = @Int(.unsigned, @bitSizeOf(Payload));
            const payload: Payload = @bitCast(@as(Raw, @truncate(x.data)));
            break :blk try unmarshalPlain(opt_info.child, allocator, io, ro, payload);
        },
        else => @compileError("unmarshal: unsupported Zig type " ++ @typeName(T)),
    };
}

/// sliceElem extracts the `i`th element from a bit-packed list blob: `bits`
/// bits starting at `i * bits`, LSB-first, matching values.List(T).init.
fn sliceElem(comptime MT: type, blob: []const u8, i: usize) MT {
    const bits = @bitSizeOf(MT);
    const n_bytes = (bits + 7) / 8;
    var elem: MT = undefined;
    const eb: *[n_bytes]u8 = @ptrCast(&elem);
    @memset(eb, 0);
    for (0..bits) |j| {
        const g = i * bits + j;
        if ((blob[g / 8] >> @intCast(g % 8)) & 1 == 1) {
            eb[j / 8] |= @as(u8, 1) << @intCast(j % 8);
        }
    }
    return elem;
}

/// marshalString writes a byte slice to the store and returns the
/// canonical Mycelium `String` (a `List` of bytes) referring to it.
fn marshalString(io: std.Io, wo: stores.WO, str: []const u8) !values.String {
    if (str.len > std.math.maxInt(u32)) return error.StringTooLong;
    const cid = try wo.post(io, str);
    return .{ .ref = .{ .cid = cid }, .len = @intCast(str.len) };
}

/// marshalListPlain marshals each element of `xs` via `marshalPlain` and
/// builds the list with mycelium's own `List(T).init`, so the blob layout
/// (elements bit-packed back-to-back) is the canonical mycelium layout
/// rather than a zigcelium-specific one.
fn marshalListPlain(comptime T: type, io: std.Io, wo: stores.WO, xs: []const T) !values.List(typeOfMarshalPlain(T)) {
    const MT = comptime typeOfMarshalPlain(T);
    if (xs.len > std.math.maxInt(u32)) return error.ListTooLong;
    const ms = try std.heap.page_allocator.alloc(MT, xs.len);
    defer std.heap.page_allocator.free(ms);
    for (xs, 0..) |x, i| {
        ms[i] = try marshalPlain(T, io, wo, x);
    }
    return try values.List(MT).init(io, wo, ms);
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
    // An annotated struct/union is a values.Distinct: its mtype builds the
    // Distinct descriptor (base type + TypeInfo mark) at runtime.
    if (comptime isDistinct(T)) {
        return myc.AnyType.initDyn(io, wo, try T.mtype(io, wo));
    }
    switch (@typeInfo(T)) {
        .int => |i| {
            if (i.bits == 1) {
                return myc.AnyType.init(myc.BitType, io, wo, .{});
            }
            const bit_at = try deriveAnyType(u1, io, wo);
            return myc.AnyType.init(myc.ArrayType, io, wo, .{
                .elem = bit_at,
                .len = @intCast(i.bits),
            });
        },
        .void => {
            const P0 = myc.ProductType(0);
            const v: P0 = .{ .fields = myc.Array(myc.AnyType, 0).init([0]myc.AnyType{}) };
            return myc.AnyType.init(P0, io, wo, v);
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
        .@"opaque" => return .{ .ref = .{ .cid = try wo.post(io, &.{}) }, .type2 = myc.Type2.Opaque },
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
    // values.Proc: `in`/`out` decls plus a `prog` field.
    if (comptime @hasDecl(T, "in") and @hasDecl(T, "out")) {
        const in_at = try deriveAnyType(@field(T, "in"), io, wo);
        const out_at = try deriveAnyType(@field(T, "out"), io, wo);
        return myc.AnyType.init(myc.ProcType, io, wo, .{ .in = in_at, .out = out_at });
    }
    // Leaf kinds (AnyValue, AnyType, AnyProg, Prog, Port, ...): their mtype
    // (method or constant) gives the canonical dyn.Type, which we post via
    // initDyn.
    if (comptime !@hasDecl(T, "mtype")) return error.UnknownType;
    const dt: myc.DynType = if (comptime @typeInfo(@TypeOf(T.mtype)) == .@"fn")
        try T.mtype(io, wo)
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
    const v: Desc = .{ .fields = myc.Array(myc.AnyType, n).init(children) };
    return myc.AnyType.init(Desc, io, wo, v);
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
    return T == myccanon.TypeInfo or T == myccanon.FieldInfo;
}

/// typeInfoFor builds the myccanon TypeInfo for a Zig struct/union from its
/// field names, in declaration order.
fn typeInfoFor(comptime T: type) myccanon.TypeInfo {
    const fields = comptime typeInfoFields(T);
    return .{ .fields = fields };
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
/// structs/unions. It rebuilds the TypeInfo AnyValue at runtime through the
/// canonical myccanon annotation path. Each `T` yields a distinct function,
/// so Distinct types are distinct per struct.
pub fn Mark(comptime T: type) *const fn (std.Io, stores.WO) anyerror!myc.AnyValue {
    const S = struct {
        fn mark(io: std.Io, s: stores.WO) anyerror!myc.AnyValue {
            const info = comptime typeInfoFor(T);
            const d = try myccanon.annotatedType(io, s, undefined, info, undefined);
            return d.mark;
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
