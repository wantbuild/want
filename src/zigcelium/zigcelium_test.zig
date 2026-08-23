const std = @import("std");
const stores = @import("stores");
const mycelium = @import("mycelium");
const zigcelium = @import("zigcelium.zig");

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

const StructWithUnion = struct {
    x: Choice,
    y: u32,
};

const StructWithString = struct {
    name: []const u8,
    id: u32,
};

const StructWithRef = struct {
    r: mycelium.Ref(u32),
    n: u8,
};

comptime {
    // Stationary types.
    comptimeExpectSameType(zigcelium.typeOfMarshal(u8), u8);
    comptimeExpectSameType(zigcelium.typeOfMarshal(u13), u13);
    comptimeExpectSameType(zigcelium.typeOfMarshal(u1), u1);
    comptimeExpectSameType(zigcelium.typeOfMarshal(u64), u64);
    comptimeExpectSameType(zigcelium.typeOfMarshal(void), void);
    comptimeExpectSameType(zigcelium.typeOfMarshal([4]u8), [4]u8);

    // Slices -> List; byte slices -> String.
    comptimeExpectSameType(zigcelium.typeOfMarshal([]const u8), mycelium.String);
    comptimeExpectSameType(zigcelium.typeOfMarshal([]const u32), mycelium.List(u32));

    // Struct -> Product, union -> Sum, enum -> backing integer.
    comptimeExpect(zigcelium.typeOfMarshal(PackedPair) != PackedPair);
    comptimeExpect(@bitSizeOf(zigcelium.typeOfMarshal(PackedPair)) == 24);
    comptimeExpect(@bitSizeOf(zigcelium.typeOfMarshal(Choice)) == 26);
    comptimeExpectSameType(zigcelium.typeOfMarshal(MyEnum), u4);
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
    try std.testing.expect(!zigcelium.can_marshal(bool));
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
    bad.tag = 3; // Choice has three variants (tags 0..2).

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

const WantValue = union(enum(u16)) {
    info: struct { mode: u32 },
    extent: struct { ref: mycelium.Ref(anyopaque), len: u32 },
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
    try zigcelium.sync(mycelium.Ref(u32), std.testing.io, src.ro(), dst.wo(), mycelium.Ref(u32){ .cid = pointee.cid });
    try expectExists(dst.ro(), pointee.cid);

    // A struct embedding a Ref; sync marshals the struct and copies the pointee.
    const pointee2 = try mycelium.post(u32, std.testing.io, src.wo(), 7);
    try zigcelium.sync(StructWithRef, std.testing.io, src.ro(), dst.wo(), .{ .r = .{ .cid = pointee2.cid }, .n = 9 });
    try expectExists(dst.ro(), pointee2.cid);
}

fn expectExists(ro: stores.RO, cid: stores.CID) !void {
    var cids = [_]stores.CID{cid};
    try std.testing.expect(try ro.exists(std.testing.io, &cids));
}

// The corpus pins the byte-identity invariant of deriveAnyType: for every
// marshalable kind, the runtime-derived descriptor must be bitwise equal to
// mycelium's comptime comptimeInit descriptor (same CIDs), so values built
// through either path are interchangeable.
test "deriveAnyType is byte-identical to comptime comptimeInit" {
    const io = std.testing.io;
    const wo = stores.Null.wo();

    // The spore compiler's arity machinery builds Proc[Product[Ctx, In], u8]
    // types with up to 32 AnyValue parameters; those descriptor closures are
    // the expensive ones the runtime path exists to avoid.
    const ArityIn = comptime blk: {
        var fields: [32]type = undefined;
        for (&fields) |*f| f.* = mycelium.AnyValue;
        const Fields = fields;
        break :blk mycelium.Product(&Fields);
    };

    inline for (.{
        u1,
        u8,
        u31,
        u256,
        void,
        [3]u16,
        []const u8,
        zigcelium.typeOfMarshal(PlainStruct),
        zigcelium.typeOfMarshal(PackedPair),
        zigcelium.typeOfMarshal(Choice),
        zigcelium.typeOfMarshal(SingleVariant),
        zigcelium.typeOfMarshal(?u8),
        zigcelium.typeOfMarshal(MyEnum),
        zigcelium.typeOfMarshal(StructWithString),
        zigcelium.typeOfMarshal(StructWithRef),
        zigcelium.typeOfMarshal(WantValue),
        mycelium.String,
        mycelium.List(u16),
        mycelium.Ref(u32),
        mycelium.Array(u8, 4),
        mycelium.Sum(&.{ u1, u8 }),
        mycelium.Product(&.{ mycelium.String, mycelium.AnyValue }),
        mycelium.AnyValue,
        mycelium.AnyType,
        mycelium.AnyProg,
        mycelium.Proc(mycelium.Product(&.{ mycelium.String, mycelium.AnyValue }), u8),
        ArityIn,
        mycelium.Proc(ArityIn, u8),
    }) |T| {
        const want = comptime mycelium.AnyType.comptimeInit(T);
        const got = try zigcelium.deriveAnyType(T, io, wo);
        // AnyType is a packed struct whose @sizeOf includes alignment padding
        // (0xAA garbage in runtime values); only the first bitSizeOf/8 bytes
        // are the descriptor.
        const n = @divExact(@bitSizeOf(mycelium.AnyType), 8);
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&want)[0..n], std.mem.asBytes(&got)[0..n]);
    }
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
