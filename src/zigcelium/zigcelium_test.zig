const std = @import("std");
const stores = @import("stores");
const mycelium = @import("mycelium");
const zigcelium = @import("zigcelium");
const myccanon = @import("myccanon");

const AnnotatedMarshaller: zigcelium.Marshaller = .{};

const PackedPair = packed struct {
    a: u8,
    b: u16,
};

const PlainStruct = struct {
    a: u8,
    b: u16,
    c: u32,
};

const Choice = union(enum(u2)) {
    small: u8,
    large: u16,
    pair: PackedPair,
};

const SingleVariant = union(enum) {
    only: u32,
};

const StringOrInt = union(enum) {
    text: []const u8,
    n: u32,
};

const Untagged = union {
    a: u32,
    b: u32,
};

const MyEnum = enum(u4) {
    a = 0,
    b = 5,
    c = 15,
};

const OneBitEnum = enum { zip, tar };

const StructWithUnion = struct {
    x: Choice,
    y: u32,
};

const StructWithNested = struct {
    s: PlainStruct,
    c: u32,
};

const StructWithString = struct {
    name: []const u8,
    id: u32,
};

const StructWithRef = struct {
    r: mycelium.Ref(u32),
    n: u8,
};

/// OpaqueCounter is a minimal refOpaque type: its wire form is a Ref(Opaque)
/// pointing at a single u32. It exercises marshalRefOpaque end to end.
const OpaqueCounter = struct {
    value: u32,

    pub const marshaller: zigcelium.Marshaller = .{ .marshalRefOpaque = &.{OpaqueCounter} };

    pub fn myceliumMarshal(self: OpaqueCounter, io: std.Io, wo: stores.WO) !mycelium.Ref(mycelium.Opaque) {
        return (try mycelium.post(u32, io, wo, self.value)).castOpaque();
    }

    pub fn myceliumUnmarshal(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, ref: mycelium.Ref(mycelium.Opaque)) !OpaqueCounter {
        _ = alloc;
        return .{ .value = try mycelium.load(u32, io, ro, ref.cast(u32)) };
    }

    pub fn myceliumSync(self: OpaqueCounter, io: std.Io, alloc: std.mem.Allocator, src: stores.RO, dst: stores.WO) !void {
        _ = alloc;
        _ = src;
        _ = try self.myceliumMarshal(io, dst);
    }
};

const WrapOpaque = struct {
    counter: OpaqueCounter,
    n: u8,
};

comptime {
    // Stationary types.
    comptimeExpectSameType(zigcelium.typeOfMarshal(u8), u8);
    comptimeExpectSameType(zigcelium.typeOfMarshal(u13), u13);
    comptimeExpectSameType(zigcelium.typeOfMarshal(u1), u1);
    comptimeExpectSameType(zigcelium.typeOfMarshal(u64), u64);
    comptimeExpectSameType(zigcelium.typeOfMarshal(void), void);
    comptimeExpectSameType(zigcelium.typeOfMarshal([4]u8), mycelium.Array(u8, 4));

    // Slices -> List; byte slices -> String.
    comptimeExpectSameType(zigcelium.typeOfMarshal([]const u8), mycelium.String);
    comptimeExpectSameType(zigcelium.typeOfMarshal([]const u32), mycelium.List(u32));

    // Struct -> Distinct Struct, union -> Distinct TaggedUnion, enum ->
    // Distinct Enum over its backing integer.
    comptimeExpect(zigcelium.typeOfMarshal(PackedPair) != PackedPair);
    comptimeExpect(@bitSizeOf(zigcelium.typeOfMarshal(PackedPair)) == 24);
    comptimeExpect(@bitSizeOf(zigcelium.typeOfMarshal(Choice)) == 26);
    comptimeExpect(@hasDecl(zigcelium.typeOfMarshal(MyEnum), "is_distinct"));
    comptimeExpectSameType(@field(zigcelium.typeOfMarshal(MyEnum), "base_elem"), u4);
}

fn comptimeExpect(ok: bool) void {
    if (!ok) @compileError("comptime expectation failed");
}

fn comptimeExpectSameType(comptime a: type, comptime b: type) void {
    if (a != b) @compileError("expected types to match");
}

fn roundtrip(comptime T: type, value: T) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();

    const marshaled = try zigcelium.marshal(T, std.testing.io, rw.wo(), value);
    const unmarshaled = try zigcelium.unmarshal(T, allocator, std.testing.io, rw.ro(), marshaled);
    try std.testing.expectEqualDeep(value, unmarshaled);
}

test "can_marshal accepts supported types" {
    try std.testing.expect(zigcelium.can_marshal(void));
    try std.testing.expect(zigcelium.can_marshal(bool));
    try std.testing.expect(zigcelium.can_marshal(u1));
    try std.testing.expect(zigcelium.can_marshal(u13));
    try std.testing.expect(zigcelium.can_marshal(u64));
    try std.testing.expect(zigcelium.can_marshal([4]u8));
    try std.testing.expect(zigcelium.can_marshal(PackedPair));
    try std.testing.expect(zigcelium.can_marshal(PlainStruct));
    try std.testing.expect(zigcelium.can_marshal(Choice));
    try std.testing.expect(zigcelium.can_marshal([]const u8));
    try std.testing.expect(zigcelium.can_marshal([]const u32));
    try std.testing.expect(zigcelium.can_marshal(MyEnum));
    try std.testing.expect(zigcelium.can_marshal(StringOrInt));
    try std.testing.expect(zigcelium.can_marshal(?u8));
    try std.testing.expect(zigcelium.can_marshal(?[]const u8));
}

test "can_marshal rejects unsupported types" {
    try std.testing.expect(!zigcelium.can_marshal(i32));
    try std.testing.expect(!zigcelium.can_marshal(f32));
    try std.testing.expect(!zigcelium.can_marshal(*u8));
    try std.testing.expect(!zigcelium.can_marshal(?*u8));
    try std.testing.expect(!zigcelium.can_marshal([*]u8));
    try std.testing.expect(!zigcelium.can_marshal([2]f32));
    try std.testing.expect(!zigcelium.can_marshal(Untagged));
    try std.testing.expect(!zigcelium.can_marshal(@Vector(2, u8)));
}

test "integer roundtrip" {
    try roundtrip(u1, 0);
    try roundtrip(u1, 1);
    try roundtrip(u2, 3);
    try roundtrip(u7, 127);
    try roundtrip(u8, 0);
    try roundtrip(u8, 0xFF);
    try roundtrip(u13, 0x1234);
    try roundtrip(u16, 0);
    try roundtrip(u16, 0xABCD);
    try roundtrip(u32, 0x01020304);
    try roundtrip(u64, 0xDEADBEEF_CAFEBABE);
    try roundtrip(u128, 0x0123456789ABCDEF_0123456789ABCDEF);
    try roundtrip(u256, 0x0123456789ABCDEF_0123456789ABCDEF_0123456789ABCDEF_0123456789ABCDEF);
}

test "array roundtrip" {
    try roundtrip([4]u8, .{ 1, 2, 3, 4 });
    try roundtrip([2]u16, .{ 0x1122, 0x3344 });
    try roundtrip([2][2]u8, .{ .{ 10, 20 }, .{ 30, 40 } });
    try roundtrip([4]u8, .{ 0, 0, 0, 0 });
}

test "struct roundtrip" {
    try roundtrip(PackedPair, .{ .a = 0xA1, .b = 0x2233 });
    try roundtrip(PlainStruct, .{ .a = 1, .b = 2, .c = 3 });
    try roundtrip(StructWithUnion, .{ .x = .{ .large = 0xBEEF }, .y = 0xCAFE });
    try roundtrip(StructWithString, .{ .name = "widget", .id = 42 });
}

test "union roundtrip" {
    try roundtrip(Choice, .{ .small = 0x2A });
    try roundtrip(Choice, .{ .large = 0xBEEF });
    try roundtrip(Choice, .{ .pair = .{ .a = 0x44, .b = 0x7788 } });
    try roundtrip(SingleVariant, .{ .only = 0xDEADBEEF });
    try roundtrip(StringOrInt, .{ .text = "hello" });
    try roundtrip(StringOrInt, .{ .n = 7 });
}

test "enum roundtrip" {
    try roundtrip(MyEnum, .a);
    try roundtrip(MyEnum, .b);
    try roundtrip(MyEnum, .c);
}

test "optional roundtrip" {
    try roundtrip(?u8, null);
    try roundtrip(?u8, 0);
    try roundtrip(?u8, 0xFF);
    try roundtrip(?u32, null);
    try roundtrip(?u32, 0x01020304);
    try roundtrip(?[]const u8, null);
    try roundtrip(?[]const u8, "hello");
    try roundtrip(?[]const u8, "");
    try roundtrip(?Choice, null);
    try roundtrip(?Choice, .{ .large = 0xBEEF });
}

test "optional of struct with optional roundtrip" {
    const S = struct {
        id: u8,
        name: ?[]const u8,
    };
    try roundtrip(S, .{ .id = 1, .name = null });
    try roundtrip(S, .{ .id = 2, .name = "x" });
}

test "string roundtrip" {
    try roundtrip([]const u8, "mycelium");
    try roundtrip([]const u8, "");
    try roundtrip([]const u8, "pointer+list");
    try roundtrip([]const u8, "héllo wörld");
}

test "list roundtrip" {
    try roundtrip([]const u32, &.{ 1, 2, 3 });
    try roundtrip([]const u32, &.{});
    try roundtrip([]const u16, &.{ 0x1122, 0x3344, 0x5566 });
    try roundtrip([]const PackedPair, &.{ .{ .a = 0xA1, .b = 0x2233 }, .{ .a = 0x44, .b = 0x7788 } });
    try roundtrip([]const PackedPair, &.{});
    try roundtrip([]const Choice, &.{ .{ .small = 0x2A }, .{ .large = 0xBEEF } });
}

test "nested list roundtrip" {
    try roundtrip([]const []const u8, &.{ "a", "bb", "ccc" });
    try roundtrip([]const []const u8, &.{ "", "x", "longer-string" });
    try roundtrip([]const []const u8, &.{});
}

test "unmarshal rejects invalid sum tag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mem = stores.Mem.init(allocator);
    defer mem.deinit();

    const MT = zigcelium.typeOfMarshal(Choice);
    var bad: MT = std.mem.zeroes(MT);
    bad.inner.tag = 3; // Choice has three variants (tags 0..2).

    try std.testing.expectError(
        error.InvalidSumTag,
        zigcelium.unmarshal(Choice, allocator, std.testing.io, mem.rw().ro(), bad),
    );
}

test "unmarshal rejects invalid load size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();

    const m = try zigcelium.marshal([]const u32, std.testing.io, rw.wo(), &.{1});
    var tampered = m;
    tampered.len = 2; // Blob only contains one element.

    try std.testing.expectError(
        error.InvalidLoadSize,
        zigcelium.unmarshal([]const u32, allocator, std.testing.io, rw.ro(), tampered),
    );
}

test "marshal determinism across construction paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const wo = mem.rw().wo();

    const a: Choice = .{ .large = 0xBEEF };
    const ma = try zigcelium.marshal(Choice, std.testing.io, wo, a);

    var b: Choice = undefined;
    @memset(std.mem.asBytes(&b), 0);
    b = @unionInit(Choice, "large", 0xBEEF);
    const mb = try zigcelium.marshal(Choice, std.testing.io, wo, b);

    try std.testing.expectEqualDeep(ma, mb);
}

test "assertType returns marshalable types unchanged" {
    comptime {
        comptimeExpectSameType(zigcelium.assertType(PackedPair), PackedPair);
        comptimeExpectSameType(zigcelium.assertType([]const u8), []const u8);
    }
}

test "SmallString round-trips its bytes" {
    const s = try myccanon.SmallString.init("want.pick");
    try std.testing.expectEqualStrings("want.pick", s.str());

    const empty = try myccanon.SmallString.init("");
    try std.testing.expectEqualStrings("", empty.str());

    const full = try myccanon.SmallString.init("0123456789012345678901234567890");
    try std.testing.expectEqualStrings("0123456789012345678901234567890", full.str());

    try std.testing.expectError(error.BigString, myccanon.SmallString.init("01234567890123456789012345678901"));
}

test "SmallString marshals to the plain product unannotated" {
    const m: zigcelium.Marshaller = .{ .do_not_annotate = &.{myccanon.SmallString} };
    try std.testing.expect(m.typeOfMarshal(myccanon.SmallString) == myccanon.MycSmallString);

    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();

    const s = try myccanon.SmallString.init("want.pick");
    const mx = try m.marshal(myccanon.SmallString, std.testing.io, mem.wo(), s);
    const back = try m.unmarshal(myccanon.SmallString, std.testing.allocator, std.testing.io, mem.ro(), mx);
    try std.testing.expectEqualStrings("want.pick", back.str());
}

const WantValue = union(enum(u16)) {
    info: struct { mode: u32 },
    extent: struct { ref: mycelium.Ref(mycelium.Opaque), len: u32 },
};

test "union with ref field roundtrip" {
    try roundtrip(WantValue, .{ .info = .{ .mode = 0o100644 } });
    try roundtrip(WantValue, .{ .extent = .{ .ref = .{ .cid = 0x1234 }, .len = 7 } });
}

test "makeAnyValue/unwrapAnyValue roundtrip" {
    try anyValueRoundtrip(u32, 12345);
    try anyValueRoundtrip(u64, 0xDEADBEEF_CAFEBABE);
    try anyValueRoundtrip([4]u8, .{ 1, 2, 3, 4 });
    try anyValueRoundtrip([]const u8, "hello");
    try anyValueRoundtrip(StructWithString, .{ .name = "widget", .id = 42 });
    try anyValueRoundtrip(Choice, .{ .large = 0xBEEF });
    try anyValueRoundtrip(?u8, null);
    try anyValueRoundtrip(?u8, 0xAB);
}

test "unwrapAnyValue rejects type mismatch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mem = stores.Mem.init(allocator);
    defer mem.deinit();

    const av = try zigcelium.makeAnyValue(u32, std.testing.io, mem.wo(), @as(u32, 42));

    try std.testing.expectError(
        error.TypeMismatch,
        zigcelium.unwrapAnyValue(u8, std.testing.io, allocator, mem.ro(), av),
    );
    try std.testing.expectError(
        error.TypeMismatch,
        zigcelium.unwrapAnyValue([]const u8, std.testing.io, allocator, mem.ro(), av),
    );
}

fn anyValueRoundtrip(comptime T: type, value: T) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mem = stores.Mem.init(allocator);
    defer mem.deinit();

    const av = try zigcelium.makeAnyValue(T, std.testing.io, mem.wo(), value);
    const got = try zigcelium.unwrapAnyValue(T, std.testing.io, allocator, mem.ro(), av);
    try std.testing.expectEqualDeep(value, got);
}

test "sync copies a value's dependencies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var src = stores.Mem.init(allocator);
    defer src.deinit();
    var dst = stores.Mem.init(allocator);
    defer dst.deinit();

    // A mycelium Ref whose pointee lives in src.
    const pointee = try mycelium.post(u32, std.testing.io, src.wo(), 42);
    try zigcelium.sync(mycelium.Ref(u32), std.testing.io, std.testing.allocator, src.ro(), dst.wo(), mycelium.Ref(u32){ .cid = pointee.cid });
    try expectExists(dst.ro(), pointee.cid);

    // A struct embedding a Ref; sync marshals the struct and copies the pointee.
    const pointee2 = try mycelium.post(u32, std.testing.io, src.wo(), 7);
    try zigcelium.sync(StructWithRef, std.testing.io, std.testing.allocator, src.ro(), dst.wo(), .{ .r = .{ .cid = pointee2.cid }, .n = 9 });
    try expectExists(dst.ro(), pointee2.cid);
}

test "sync copies a Proc across stores" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    var dst = stores.Mem.init(allocator);
    defer dst.deinit();

    // The prog and its data live in src; syncing the Proc wrapper must bring
    // the prog blob and the data AnyValue's closure over from src.
    const P = mycelium.Product(&.{ u8, mycelium.Ref(u32) });
    const pointee = try mycelium.post(u32, std.testing.io, src.wo(), 42);
    const data = try mycelium.AnyValue.init(P, std.testing.io, src.wo(), P{ .data = .{ .@"0" = 1, .@"1" = mycelium.Ref(u32){ .cid = pointee.cid } } });
    const prog = try mycelium.AnyProg.init(std.testing.allocator, std.testing.io, src.wo(), data, &.{});
    const proc = mycelium.Proc(u8, u8){ .prog = prog };

    try zigcelium.sync(mycelium.Proc(u8, u8), std.testing.io, std.testing.allocator, src.ro(), dst.wo(), proc);
    try expectExists(dst.ro(), prog.ref.cid);
    try expectExists(dst.ro(), data.ref.cid);
    try expectExists(dst.ro(), pointee.cid);
}

fn expectExists(ro: stores.RO, cid: stores.CID) !void {
    var cids = [_]stores.CID{cid};
    try std.testing.expect(try ro.existsAll(std.testing.io, &cids));
}

test "Marshaller marshalRefOpaque maps listed types to Ref(Opaque)" {
    comptime {
        const m: zigcelium.Marshaller = .{ .marshalRefOpaque = &.{OpaqueCounter} };

        // The listed type is an opaque ref, under the explicit Marshaller and
        // under the type's own declared Marshaller.
        comptimeExpectSameType(m.typeOfMarshal(OpaqueCounter), mycelium.Ref(mycelium.Opaque));
        comptimeExpectSameType(zigcelium.typeOfMarshal(OpaqueCounter), mycelium.Ref(mycelium.Opaque));

        // The opt-in applies wherever the type is nested.
        const outer = m.typeOfMarshal(WrapOpaque);
        comptimeExpect(@hasDecl(outer, "is_distinct"));
        comptimeExpectSameType(@field(outer, "base_elem").fields[0], mycelium.Ref(mycelium.Opaque));
        comptimeExpect(!@hasDecl(m.typeOfMarshal(OpaqueCounter), "is_distinct"));
    }
}

test "marshalRefOpaque roundtrips and syncs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var src = stores.Mem.init(allocator);
    defer src.deinit();
    var dst = stores.Mem.init(allocator);
    defer dst.deinit();

    const m: zigcelium.Marshaller = .{ .marshalRefOpaque = &.{OpaqueCounter} };
    const value = OpaqueCounter{ .value = 7 };

    // makeAnyValue/unwrapAnyValue go through myceliumMarshal/myceliumUnmarshal.
    const av = try m.makeAnyValue(OpaqueCounter, std.testing.io, src.wo(), value);
    const got = try m.unwrapAnyValue(OpaqueCounter, std.testing.io, allocator, src.ro(), av);
    try std.testing.expectEqual(@as(u32, 7), got.value);

    // sync routes through the type's myceliumSync, which materializes the blob.
    const ref = try value.myceliumMarshal(std.testing.io, src.wo());
    try m.sync(OpaqueCounter, std.testing.io, allocator, src.ro(), dst.wo(), value);
    try expectExists(dst.ro(), ref.cid);
}

test "Ctx caches descriptors and makeAnyValueCtx roundtrips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mem = stores.Mem.init(allocator);
    defer mem.deinit();

    var ctx = zigcelium.Ctx.init(allocator, mem.wo());
    defer ctx.deinit();

    const v1 = StructWithString{ .name = "widget", .id = 1 };
    const v2 = StructWithString{ .name = "gadget", .id = 2 };

    const av1 = try zigcelium.makeAnyValueCtx(&ctx, StructWithString, std.testing.io, v1);
    const av2 = try zigcelium.makeAnyValueCtx(&ctx, StructWithString, std.testing.io, v2);

    // Both values share one cached descriptor.
    try std.testing.expectEqual(av1._type.ref.cid, av2._type.ref.cid);
    try std.testing.expectEqual(@as(usize, 1), ctx.cache.count());

    // Values built through Ctx unwrap with the uncached path (CID identity).
    const got1 = try zigcelium.unwrapAnyValue(StructWithString, std.testing.io, allocator, mem.ro(), av1);
    try std.testing.expectEqualDeep(v1, got1);
    const got2 = try zigcelium.unwrapAnyValue(StructWithString, std.testing.io, allocator, mem.ro(), av2);
    try std.testing.expectEqualDeep(v2, got2);

    // The derived descriptor blob is posted to the Ctx's store.
    try expectExists(mem.ro(), av1._type.ref.cid);
}

test "Marshaller do_not_annotate opts listed types out of the annotate-always default" {
    comptime {
        const m: zigcelium.Marshaller = .{ .do_not_annotate = &.{PlainStruct} };

        // The excluded struct stays a plain Product everywhere it appears.
        comptimeExpect(!@hasDecl(m.typeOfMarshal(PlainStruct), "is_distinct"));
        comptimeExpectSameType(m.typeOfMarshal(PlainStruct), mycelium.Product(&.{ u8, u16, u32 }));
        comptimeExpect(!@hasDecl(m.typeOfMarshal([]const PlainStruct).elem, "is_distinct"));
        comptimeExpect(!@hasDecl(@field(m.typeOfMarshal(?PlainStruct), "fields")[1], "is_distinct"));

        // Everything else is still annotated.
        comptimeExpect(@hasDecl(m.typeOfMarshal(Choice), "is_distinct"));
        comptimeExpect(@hasDecl(m.typeOfMarshal(MyEnum), "is_distinct"));
        comptimeExpectSameType(@field(m.typeOfMarshal(MyEnum), "base_elem"), u4);

        // The exclusion applies wherever the type appears, including as a
        // nested field of an annotated struct.
        const outer = m.typeOfMarshal(StructWithNested);
        comptimeExpect(@hasDecl(outer, "is_distinct"));
        const outer_fields = @field(outer, "base_elem").fields;
        comptimeExpect(!@hasDecl(outer_fields[0], "is_distinct"));
        comptimeExpectSameType(outer_fields[0], mycelium.Product(&.{ u8, u16, u32 }));
        comptimeExpectSameType(outer_fields[1], u32);
    }
}

test "Marshaller annotates every nested struct and tagged union by default" {
    comptime {
        const m: zigcelium.Marshaller = .{};

        // The top level and every nested field become Distincts.
        comptimeExpect(@hasDecl(m.typeOfMarshal(PlainStruct), "is_distinct"));
        const swu = m.typeOfMarshal(StructWithUnion);
        const base_fields = @field(swu, "base_elem").fields;
        comptimeExpect(@hasDecl(base_fields[0], "is_distinct"));

        // Collection elements and optional payloads are annotated too.
        comptimeExpect(@hasDecl(m.typeOfMarshal([]const PlainStruct).elem, "is_distinct"));
        comptimeExpect(@hasDecl(@field(m.typeOfMarshal(?PlainStruct), "fields")[1], "is_distinct"));

        // Mycelium value types and scalars are unaffected.
        comptimeExpectSameType(m.typeOfMarshal([]const u8), mycelium.String);
        comptimeExpectSameType(m.typeOfMarshal(u8), u8);

        // The annotation machinery is never annotated.
        comptimeExpect(!@hasDecl(m.typeOfMarshal(myccanon.TypeInfo), "is_distinct"));
        comptimeExpect(!@hasDecl(m.typeOfMarshal(myccanon.FieldInfo), "is_distinct"));

        // Enums are annotated too, over their backing integer base.
        comptimeExpect(@hasDecl(m.typeOfMarshal(MyEnum), "is_distinct"));
        comptimeExpectSameType(@field(m.typeOfMarshal(MyEnum), "base_elem"), u4);
        comptimeExpect(!@hasDecl(m.typeOfMarshal(myccanon.EnumInfo(u4)), "is_distinct"));
        comptimeExpect(!@hasDecl(m.typeOfMarshal(myccanon.EnumValue(u4)), "is_distinct"));
    }
}

test "annotation guard keeps TypeInfo and FieldInfo as plain Products" {
    comptime {
        const m: zigcelium.Marshaller = .{};
        comptimeExpect(!@hasDecl(m.typeOfMarshal(myccanon.TypeInfo), "is_distinct"));
        comptimeExpect(!@hasDecl(m.typeOfMarshal(myccanon.FieldInfo), "is_distinct"));
    }
}

fn annotatedRoundtrip(comptime T: type, value: T) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();

    const marshaled = try AnnotatedMarshaller.marshal(T, std.testing.io, rw.wo(), value);
    const unmarshaled = try AnnotatedMarshaller.unmarshal(T, allocator, std.testing.io, rw.ro(), marshaled);
    try std.testing.expectEqualDeep(value, unmarshaled);
}

test "annotated struct and tagged union roundtrip" {
    try annotatedRoundtrip(PackedPair, .{ .a = 0xA1, .b = 0x2233 });
    try annotatedRoundtrip(PlainStruct, .{ .a = 1, .b = 2, .c = 3 });
    try annotatedRoundtrip(StructWithUnion, .{ .x = .{ .large = 0xBEEF }, .y = 0xCAFE });
    try annotatedRoundtrip(Choice, .{ .small = 0x2A });
    try annotatedRoundtrip(Choice, .{ .pair = .{ .a = 0x44, .b = 0x7788 } });
    try annotatedRoundtrip(StringOrInt, .{ .text = "hello" });
    try annotatedRoundtrip(MyEnum, .a);
    try annotatedRoundtrip(MyEnum, .b);
    try annotatedRoundtrip(MyEnum, .c);
    try annotatedRoundtrip([]const PlainStruct, &.{
        .{ .a = 1, .b = 2, .c = 3 },
        .{ .a = 4, .b = 5, .c = 6 },
    });
    try annotatedRoundtrip(?PlainStruct, null);
    try annotatedRoundtrip(?PlainStruct, .{ .a = 7, .b = 8, .c = 9 });
}

test "annotated makeAnyValue produces myccanon Structs and TaggedUnions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mem = stores.Mem.init(allocator);
    defer mem.deinit();

    const value = PlainStruct{ .a = 1, .b = 2, .c = 3 };
    const av = try AnnotatedMarshaller.makeAnyValue(PlainStruct, std.testing.io, mem.wo(), value);
    try std.testing.expectEqual(mycelium.TypeCode.DISTINCT, av._type.type2.code);

    const d = try mycelium.load(mycelium.DistinctType, std.testing.io, mem.ro(), .{ .cid = av._type.ref.cid });
    try std.testing.expect(try myccanon.isStruct(d));
    try std.testing.expect(!try myccanon.isTaggedUnion(d));

    const info = try myccanon.getTypeInfo(std.testing.io, allocator, mem.ro(), d);
    defer myccanon.freeTypeInfo(allocator, info);
    try std.testing.expectEqual(@as(usize, 3), info.fields.len);
    try std.testing.expectEqualStrings("a", info.fields[0].name);
    try std.testing.expectEqualStrings("b", info.fields[1].name);
    try std.testing.expectEqualStrings("c", info.fields[2].name);

    const got = try AnnotatedMarshaller.unwrapAnyValue(PlainStruct, std.testing.io, allocator, mem.ro(), av);
    try std.testing.expectEqualDeep(value, got);

    const avu = try AnnotatedMarshaller.makeAnyValue(Choice, std.testing.io, mem.wo(), .{ .large = 0xBEEF });
    try std.testing.expectEqual(mycelium.TypeCode.DISTINCT, avu._type.type2.code);
    const du = try mycelium.load(mycelium.DistinctType, std.testing.io, mem.ro(), .{ .cid = avu._type.ref.cid });
    try std.testing.expect(try myccanon.isTaggedUnion(du));
    try std.testing.expect(!try myccanon.isStruct(du));

    const infou = try myccanon.getTypeInfo(std.testing.io, allocator, mem.ro(), du);
    defer myccanon.freeTypeInfo(allocator, infou);
    try std.testing.expectEqual(@as(usize, 3), infou.fields.len);
    try std.testing.expectEqualStrings("small", infou.fields[0].name);
    try std.testing.expectEqualStrings("large", infou.fields[1].name);
    try std.testing.expectEqualStrings("pair", infou.fields[2].name);
}

test "annotated makeAnyValue produces a myccanon Enum with EnumInfo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mem = stores.Mem.init(allocator);
    defer mem.deinit();

    const av = try AnnotatedMarshaller.makeAnyValue(MyEnum, std.testing.io, mem.wo(), .b);
    try std.testing.expectEqual(mycelium.TypeCode.DISTINCT, av._type.type2.code);

    const d = try mycelium.load(mycelium.DistinctType, std.testing.io, mem.ro(), .{ .cid = av._type.ref.cid });
    try std.testing.expect(try myccanon.isEnum(std.testing.io, allocator, mem.ro(), d));
    try std.testing.expect(!try myccanon.isStruct(d));
    try std.testing.expect(!try myccanon.isTaggedUnion(d));

    const info = try myccanon.getEnumInfo(std.testing.io, allocator, mem.ro(), d);
    defer myccanon.freeEnumInfo(allocator, info);
    try std.testing.expectEqual(@as(u32, 4), info.width);
    try std.testing.expectEqual(@as(usize, 3), info.values.len);
    try std.testing.expectEqualStrings("a", info.values[0].name);
    try std.testing.expectEqual(@as(u32, 0), info.values[0].value);
    try std.testing.expectEqualStrings("b", info.values[1].name);
    try std.testing.expectEqual(@as(u32, 5), info.values[1].value);
    try std.testing.expectEqualStrings("c", info.values[2].name);
    try std.testing.expectEqual(@as(u32, 15), info.values[2].value);

    const got = try AnnotatedMarshaller.unwrapAnyValue(MyEnum, std.testing.io, allocator, mem.ro(), av);
    try std.testing.expectEqual(MyEnum.b, got);
}

test "annotated one-bit enum base stays Array[Bit, 1]" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mem = stores.Mem.init(allocator);
    defer mem.deinit();

    const m: zigcelium.Marshaller = .{};
    const av = try m.makeAnyValue(OneBitEnum, std.testing.io, mem.wo(), .tar);
    try std.testing.expectEqual(mycelium.TypeCode.DISTINCT, av._type.type2.code);

    const d = try mycelium.load(mycelium.DistinctType, std.testing.io, mem.ro(), .{ .cid = av._type.ref.cid });
    try std.testing.expect(try myccanon.isEnum(std.testing.io, allocator, mem.ro(), d));
    // The true base is Array[Bit, 1], not the leaf Bit mycelium would derive
    // from the u1 backing integer.
    try std.testing.expectEqual(mycelium.TypeCode.ARRAY, d.base.type2.code);

    const got = try m.unwrapAnyValue(OneBitEnum, std.testing.io, allocator, mem.ro(), av);
    try std.testing.expectEqual(OneBitEnum.tar, got);
}
