const std = @import("std");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const stores = @import("stores");

pub const Byte = myc.Array(myc.Bit, 8);

/// SmallString represents a string between 0-31 bytes in length. It is a
/// plain Zig type; marshalled unannotated (see MycSmallString) it is a
/// 256-bit Product of the inline bytes, a 5-bit length, and 3 pad bits.
pub const SmallString = packed struct(u256) {
    buf: myc.Array(Byte, 31),
    len: u5,
    _: u3,

    pub fn init(input: []const u8) !SmallString {
        if (input.len > 31) return error.BigString;
        var bytes: [31]Byte = @splat(0);
        @memcpy(bytes[0..input.len], input);
        return .{
            .buf = myc.Array(Byte, 31).init(bytes),
            .len = @intCast(input.len),
            ._ = 0,
        };
    }

    /// str returns the string's bytes. The slice aliases `self`, which must
    /// outlive it.
    pub fn str(self: *const SmallString) []const u8 {
        return std.mem.asBytes(self)[0..self.len];
    }
};

/// MycSmallString is SmallString's plain (unannotated) mycelium form:
/// `(Product (Array Byte 31) B5 B3)`, matching the spore stdlib's
/// build.job.SmallString.
pub const MycSmallString = myc.Product(&.{ myc.Array(Byte, 31), u5, u3 });

/// NSEntry maps a symbol in a namespace to its value. It marshals plain (a
/// Product), never as an annotated Struct: zigcelium's general annotation
/// rule excludes it (see isNamespaceWire), so every NS has the shape the
/// spore stdlib's core:ns declares, `(#List (#Product String AnyValue))`.
pub const NSEntry = struct {
    key: myc.String,
    value: myc.AnyValue,
};
pub const MycNSEntry = zmyc.typeOfMarshal(NSEntry);

/// NS is a namespace: a mapping from String -> AnyValue. Its marshalled form
/// is `(#List (#Product String AnyValue))`, byte-identical to the spore
/// stdlib's ns.NS and to the runtime context namespaces (mvm.NS).
pub const NS = myc.List(MycNSEntry);

pub const NSKey = []const u8;

pub fn nsExists(io: std.Io, s: stores.RO, alloc: std.mem.Allocator, ns: NS, key: NSKey) !bool {
    const val = try nsGet(io, alloc, s, ns, key);
    return val != null;
}

/// nsGet retrieves the value in the namespace under `key`, or null when the
/// key is absent. Entries are sorted by key, so the scan stops at the first
/// key sorting after `key`.
pub fn nsGet(io: std.Io, alloc: std.mem.Allocator, s: stores.RO, ns: NS, key: NSKey) !?myc.AnyValue {
    const entries = try zmyc.unmarshal([]NSEntry, alloc, io, s, ns);
    defer alloc.free(entries);
    for (entries) |e| {
        const k = try zmyc.unmarshal([]u8, alloc, io, s, e.key);
        defer alloc.free(k);
        switch (std.mem.order(u8, k, key)) {
            .lt => {},
            .eq => return e.value,
            .gt => return null,
        }
    }
    return null;
}

/// nsList returns a slice of NSEntry allocated with alloc.
pub fn nsList(io: std.Io, s: stores.RO, alloc: std.mem.Allocator, ns: NS) ![]NSEntry {
    return zmyc.unmarshal([]NSEntry, alloc, io, s, ns);
}

/// makeNS creates an NS from a list of NSEntry
pub fn makeNS(io: std.Io, s: stores.WO, ents: []const NSEntry) !NS {
    return zmyc.marshal([]const NSEntry, io, s, ents);
}

/// FieldInfo describes a field in a Struct or TaggedUnion
pub const FieldInfo = struct {
    /// name is the name of the field.
    name: []const u8,
    /// index is the index into the underyling Product
    index: u32,
};

/// TypeInfo is used to annotate a Product or Sum to create a Struct or TaggedUnion
pub const TypeInfo = struct {
    fields: []const FieldInfo,

    pub fn fieldIndex(self: TypeInfo, fieldName: []const u8) ?myc.Size {
        for (self.fields) |f| {
            if (std.mem.eql(u8, f.name, fieldName)) return f.index;
        }
        return null;
    }

    /// isPadding returns true if the Product field is unmapped.
    /// idx must be an index in the base type.
    pub fn isPadding(self: TypeInfo, idx: myc.Size) bool {
        for (self.fields) |field| {
            if (field.index == idx) return false;
        }
        return true;
    }
};

/// MycTypeInfo is the mycelium type a TypeInfo marshals to. It is the
/// static type carried by every Struct/TaggedUnion mark value, and what
/// recognizers compare a mark's `_type` against.
const MycTypeInfo = zmyc.typeOfMarshal(TypeInfo);

/// computeTypeInfoMark derives the canonical mark AnyType through the exact
/// path annotatedType uses (marshal an empty TypeInfo, then AnyValue.init
/// it), so the cached descriptor is byte-identical — and therefore
/// content-address-equal in any store — to every real mark's `_type`.
fn computeTypeInfoMark(io: std.Io, s: stores.WO) !myc.AnyType {
    const infom = try zmyc.marshal(TypeInfo, io, s, .{ .fields = &.{} });
    const av = try myc.AnyValue.init(MycTypeInfo, io, s, infom);
    return av._type;
}

var ANYTYPE_TYPEINFO: myc.Once(myc.AnyType, computeTypeInfoMark) = .{};

/// annotatedType produces a DistinctType that representes a struct or tagged union.
/// The base type must be a product or sum
pub fn annotatedType(io: std.Io, s: stores.WO, alloc: std.mem.Allocator, info: TypeInfo, base: myc.AnyType) !myc.DistinctType {
    _ = alloc;
    const infom = try zmyc.marshal(TypeInfo, io, s, info);
    const mark = try myc.AnyValue.init(MycTypeInfo, io, s, infom);
    return .{ .base = base, .mark = mark };
}

/// isStruct reports whether `x` is a Struct: a Distinct whose base is a
/// Product and whose mark carries a TypeInfo.
pub fn isStruct(x: myc.DistinctType) !bool {
    if (x.base.type2.code != .PRODUCT) return false;
    const canon = try ANYTYPE_TYPEINFO.get();
    return x.mark._type == canon;
}

/// isTaggedUnion reports whether `x` is a TaggedUnion: a Distinct whose base
/// is a Sum and whose mark carries a TypeInfo.
pub fn isTaggedUnion(x: myc.DistinctType) !bool {
    if (x.base.type2.code != .SUM) return false;
    const canon = try ANYTYPE_TYPEINFO.get();
    return x.mark._type == canon;
}

/// getTypeInfo unmarshals the TypeInfo carried by a Struct/TaggedUnion
/// Distinct's mark, or error.WrongTypeForTypeInfo when `dt` is not a
/// TypeInfo-annotated mark.
pub fn getTypeInfo(io: std.Io, alloc: std.mem.Allocator, s: stores.RO, dt: myc.DistinctType) !TypeInfo {
    const mark = dt.mark;
    const canon = try ANYTYPE_TYPEINFO.get();
    if (mark._type != canon) return error.WrongTypeForTypeInfo;
    const raw = try myc.load(MycTypeInfo, io, s, .{ .cid = mark.ref.cid });
    return try zmyc.unmarshal(TypeInfo, alloc, io, s, raw);
}

/// freeTypeInfo frees a TypeInfo returned by getTypeInfo. It must be
/// called with the same allocator.
pub fn freeTypeInfo(alloc: std.mem.Allocator, info: TypeInfo) void {
    for (info.fields) |f| alloc.free(f.name);
    alloc.free(info.fields);
}

/// ClosureInfo is the mark of a Closure Distinct. Its `kind` is always the
/// string "closure", which keeps closure marks from colliding with any other
/// structurally-typed mark (struct, tagged union, enum).
pub const ClosureInfo = struct {
    kind: []const u8,
};

const MycClosureInfo = zmyc.typeOfMarshal(ClosureInfo);

/// computeClosureMark derives the canonical closure mark AnyType through the
/// same path annotatedClosureType uses, so recognizers can compare a mark's
/// `_type` against a cached descriptor.
fn computeClosureMark(io: std.Io, s: stores.WO) !myc.AnyType {
    const infom = try zmyc.marshal(ClosureInfo, io, s, .{ .kind = "closure" });
    const av = try myc.AnyValue.init(MycClosureInfo, io, s, infom);
    return av._type;
}

var ANYTYPE_CLOSURE: myc.Once(myc.AnyType, computeClosureMark) = .{};

/// annotatedClosureType produces a DistinctType that represents a closure: a
/// Distinct whose base is `Product[Ctx, Proc[Product[Ctx, In], Out]]` and
/// whose mark carries the `"closure"` kind.
pub fn annotatedClosureType(io: std.Io, s: stores.WO, base: myc.AnyType) !myc.DistinctType {
    const infom = try zmyc.marshal(ClosureInfo, io, s, .{ .kind = "closure" });
    const mark = try myc.AnyValue.init(MycClosureInfo, io, s, infom);
    return .{ .base = base, .mark = mark };
}

/// isClosure reports whether `x` is a Closure: a Distinct whose base is a
/// Product and whose mark carries the closure kind.
pub fn isClosure(x: myc.DistinctType) !bool {
    if (x.base.type2.code != .PRODUCT) return false;
    const canon = try ANYTYPE_CLOSURE.get();
    return x.mark._type == canon;
}

/// enum_max_width is the widest enum base the annotation supports: enum values
/// are stored and returned as u32, so a base wider than 32 bits is not
/// representable.
pub const enum_max_width = 32;

/// EnumBase is the base value type of an n-bit enum: mycelium's
/// `Array[Bit, n]`, an n-bit unsigned integer — including n == 1, which is a
/// one-entry bit string (Zig u1), not the leaf Bit.
pub fn EnumBase(comptime n: comptime_int) type {
    return myc.Array(myc.Bit, n);
}

/// EnumValue is one allowed value of an Enum: its name and its base value.
/// `Base` is the enum's true base type (`EnumBase(n)`), so this marshals to
/// `(Product String Array[Bit, n])`.
pub fn EnumValue(comptime Base: type) type {
    return struct {
        /// is_enum_machinery marks this type as part of an Enum mark; zigcelium
        /// never annotates it.
        pub const is_enum_machinery = true;

        name: []const u8,
        value: Base,
    };
}

/// EnumInfo is used to annotate an `Array[Bit, n]` to create an Enum. Its
/// values list each allowed name and base value.
pub fn EnumInfo(comptime Base: type) type {
    return struct {
        pub const is_enum_machinery = true;

        values: []const EnumValue(Base),

        /// valueFor returns the value named `name`, or null when no value
        /// matches.
        pub fn valueFor(self: @This(), name: []const u8) ?Base {
            for (self.values) |v| {
                if (std.mem.eql(u8, v.name, name)) return v.value;
            }
            return null;
        }
    };
}

/// annotatedEnumType produces a DistinctType that represents an enum. `Base`
/// is the enum's true base value type (`EnumBase(n)`) and `base` is its
/// AnyType descriptor.
pub fn annotatedEnumType(comptime Base: type, io: std.Io, s: stores.WO, info: EnumInfo(Base), base: myc.AnyType) !myc.DistinctType {
    const MT = zmyc.typeOfMarshal(EnumInfo(Base));
    const infom = try zmyc.marshal(EnumInfo(Base), io, s, info);
    const mark = try myc.AnyValue.init(MT, io, s, infom);
    return .{ .base = base, .mark = mark };
}

/// enumWidth returns the bit width of a Distinct base that is an Array of
/// Bits (or the leaf Bit), or null when `base` is not enum-shaped.
fn enumWidth(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, base: myc.AnyType) !?u32 {
    if (base.type2.code == .BIT) return 1;
    if (base.type2.code != .ARRAY) return null;
    var ht = try myc.ManagedType.init(io, alloc, ro, base);
    defer ht.deinit();
    return switch (ht.x) {
        .array => |a| @intCast(a.len),
        else => null,
    };
}

/// isEnum reports whether `x` is an Enum: a Distinct whose base is
/// `Array[Bit, n]` and whose mark carries an `EnumInfo(EnumBase(n))`.
pub fn isEnum(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, x: myc.DistinctType) !bool {
    const n = (try enumWidth(io, alloc, ro, x.base)) orelse return false;
    if (n > enum_max_width) return false;
    inline for (0..enum_max_width + 1) |k| {
        if (n == k) {
            const MT = zmyc.typeOfMarshal(EnumInfo(EnumBase(k)));
            const want = try zmyc.deriveAnyType(MT, io, stores.Null.wo());
            return x.mark._type == want;
        }
    }
    return false;
}

/// EnumValueRaw is the normalized form `getEnumInfo` returns: the variant name
/// and its numeric base value.
pub const EnumValueRaw = struct {
    name: []const u8,
    value: u32,
};

/// EnumInfoRaw is the normalized form of an Enum's mark.
pub const EnumInfoRaw = struct {
    width: u32,
    values: []const EnumValueRaw,
};

/// getEnumInfo unmarshals the EnumInfo carried by an Enum Distinct's mark into
/// its normalized form, or error.WrongTypeForEnumInfo when `dt` is not an Enum
/// mark.
pub fn getEnumInfo(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, dt: myc.DistinctType) !EnumInfoRaw {
    const n = (try enumWidth(io, alloc, ro, dt.base)) orelse return error.WrongTypeForEnumInfo;
    if (n > enum_max_width) return error.WrongTypeForEnumInfo;
    inline for (0..enum_max_width + 1) |k| {
        if (n == k) {
            return getEnumInfoN(k, io, alloc, ro, dt);
        }
    }
    return error.WrongTypeForEnumInfo;
}

fn getEnumInfoN(comptime n: comptime_int, io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, dt: myc.DistinctType) !EnumInfoRaw {
    const Base = EnumBase(n);
    const MT = zmyc.typeOfMarshal(EnumInfo(Base));
    const canon = try zmyc.deriveAnyType(MT, io, stores.Null.wo());
    if (dt.mark._type != canon) return error.WrongTypeForEnumInfo;
    const raw = try myc.load(MT, io, ro, .{ .cid = dt.mark.ref.cid });
    const info = try zmyc.unmarshal(EnumInfo(Base), alloc, io, ro, raw);
    defer alloc.free(info.values);
    defer for (info.values) |v| alloc.free(v.name);
    const out = try alloc.alloc(EnumValueRaw, info.values.len);
    errdefer alloc.free(out);
    for (info.values, 0..) |v, i| {
        out[i] = .{ .name = try alloc.dupe(u8, v.name), .value = @intCast(v.value) };
    }
    return .{ .width = n, .values = out };
}

/// freeEnumInfo frees an EnumInfoRaw returned by getEnumInfo. It must be
/// called with the same allocator.
pub fn freeEnumInfo(alloc: std.mem.Allocator, info: EnumInfoRaw) void {
    for (info.values) |v| alloc.free(v.name);
    alloc.free(info.values);
}
