const std = @import("std");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const stores = @import("stores");

pub const NSEntry = zmyc.assertType(struct {
    key: myc.String,
    value: myc.AnyValue,
});

/// NS is a namespace, it is a mapping from String -> AnyValue
pub const NS = myc.List(zmyc.typeOfMarshal(NSEntry));

pub const NSKey = []const u8;

pub fn nsExists(io: std.Io, s: stores.RO, alloc: std.mem.Allocator, ns: NS, key: NSKey) !bool {
    const val = try nsGet(io, s, alloc, ns, key);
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
    return zmyc.marshal([]NSEntry, io, s, ents);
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
