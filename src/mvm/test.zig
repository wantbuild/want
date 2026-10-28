//! This file is for the API tests
//! The VM allows evals and applys as the root computation
//! This file contains table tests with cases for both
//! Tests that check VM internals should be added to vm_test.zig
const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");
const vmmod = @import("root.zig");
const VM = vmmod.VM;
const Translator = @import("Translator.zig");

/// test_store holds every program the cases build. It is content-addressed, so
/// sharing it across tests is safe, and it lives for the whole test run. It
/// cannot use std.testing.allocator: the test runner re-initializes and
/// deinits that per test, so a store spanning tests would outlive its backing
/// allocator. smp_allocator is the process-lifetime global allocator here.
var test_store = stores.Mem.init(std.heap.smp_allocator);

fn ApplyCase(comptime In_: type, comptime Out_: type) type {
    return struct {
        pub const In = In_;
        pub const Out = Out_;

        proc: myc.Proc(In, Out),
        input: In,
        expected: Out,

        /// init builds the program body with cb and posts it to test_store.
        pub fn init(expect: Out, in: In, cb: *const fn (b: *myc.Builder, s: stores.WO) anyerror!void) !@This() {
            var b = myc.Builder.init(std.testing.allocator);
            defer b.deinit();
            try cb(&b, test_store.wo());
            return .{
                .proc = try b.flushProc(In, Out, std.testing.io, test_store.wo()),
                .input = in,
                .expected = expect,
            };
        }
    };
}

test "apply" {
    const Pair = myc.Product(&.{ u8, u16 });
    const Triple = myc.Array(u8, 3);
    const Sum2 = myc.Sum(&.{ u8, u16 });
    const WidePair = myc.Product(&.{ u32, u64 });
    const RefPair = myc.Product(&.{ myc.Ref(u16), u16 });
    const Sum2Ref = myc.Sum(&.{ myc.Ref(u16), u16 });

    var ref_pair = std.mem.zeroes(RefPair);
    ref_pair.data.@"0" = try myc.Ref(u16).init(std.testing.io, test_store.wo(), 0xBEEF);

    const L = myc.List(u8);
    const l0 = try L.init(std.testing.io, test_store.wo(), &.{ 0xAA, 0xBB, 0xCC });
    const l1 = try L.init(std.testing.io, test_store.wo(), &.{ 0xDD, 0xEE });
    const lr0 = try myc.Ref(L).init(std.testing.io, test_store.wo(), l0);
    const appended = try L.init(std.testing.io, test_store.wo(), &.{ 0xAA, 0xBB, 0xCC, 0xDD });
    const lr_appended = try myc.Ref(L).init(std.testing.io, test_store.wo(), appended);
    const Apt = myc.Array(L, 2);
    const list_cells: [2]myc.List(myc.Opaque) = .{
        .{ .ref = l0.ref.cast(myc.Run(myc.Opaque)), .len = l0.len },
        .{ .ref = l1.ref.cast(myc.Run(myc.Opaque)), .len = l1.len },
    };
    const list_pair: Apt = .{ .slots = @bitCast(list_cells) };
    const concat = try L.init(std.testing.io, test_store.wo(), &.{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE });
    const lr_concat = try myc.Ref(L).init(std.testing.io, test_store.wo(), concat);

    const L9 = myc.List(u9);
    const l9 = try L9.initPacked(std.testing.io, std.testing.allocator, test_store.wo(), &.{ 0x155, 0x0AA });
    const lr9 = try myc.Ref(L9).init(std.testing.io, test_store.wo(), l9);
    const l9_appended = try L9.initPacked(std.testing.io, std.testing.allocator, test_store.wo(), &.{ 0x155, 0x0AA, 0x1FF });

    // Expected map output when every element (u8) maps to a one-element List.
    const singles = [_]L{
        try L.init(std.testing.io, test_store.wo(), &.{1}),
        try L.init(std.testing.io, test_store.wo(), &.{2}),
    };
    const single_cells: [2]myc.List(myc.Opaque) = .{
        .{ .ref = singles[0].ref.cast(myc.Run(myc.Opaque)), .len = singles[0].len },
        .{ .ref = singles[1].ref.cast(myc.Run(myc.Opaque)), .len = singles[1].len },
    };
    const list_map: Apt = .{ .slots = @bitCast(single_cells) };
    // An AnyLazy value: the erased form of a Lazy, exercising the ANYLAZY pool.
    const lazy_prog = try buildLazy(u8, buildByte);
    const lazy_out = (try myc.Lazy(u8).syncMType(std.testing.io, test_store.wo())).lazy.out;
    const lazy_expected = myc.AnyLazy{ .prog = lazy_prog.prog, .out = lazy_out };

    const tcs = .{
        try ApplyCase(u32, bool).init(true, 1, buildOne),
        try ApplyCase(u64, bool).init(true, 1, buildIdentityOne),
        try ApplyCase(u8, u8).init(0xAB, 0, buildByte),
        try ApplyCase(bool, u16).init(0xBEEF, false, buildWord),
        try ApplyCase(u64, u24).init(0xABCDEF, 0, buildWide),
        try ApplyCase(u16, u32).init(0x01234567, 0, buildSize),
        try ApplyCase(u32, bool).init(false, 1, buildZero),
        try ApplyCase(u32, bool).init(true, 1, buildCastOne),
        try ApplyCase(u16, u16).init(0x1234, 0, buildCastWord),
        try ApplyCase(Pair, u16).init(0xABCD, std.mem.zeroes(Pair), buildField),
        try ApplyCase(Triple, u8).init(0xCD, std.mem.zeroes(Triple), buildSlot),
        try ApplyCase(myc.Ref(u16), u16).init(0xBEEF, try myc.Ref(u16).init(std.testing.io, test_store.wo(), 0xBEEF), buildLoadInput),
        try ApplyCase(Sum2, Sum2).init(Sum2.init(u16, 1, 0xBEEF), std.mem.zeroes(Sum2), buildSum),
        try ApplyCase(Sum2, Sum2).init(Sum2.init(u8, 0, 0xAB), std.mem.zeroes(Sum2), buildSumNarrow),
        try ApplyCase(u24, u24).init(0xABCDEF, 0xABCDEF, buildIdentityInput),
        try ApplyCase(myc.Unit, myc.Unit).init(std.mem.zeroes(myc.Unit), std.mem.zeroes(myc.Unit), buildUnit),
        try ApplyCase(WidePair, u64).init(0x0333333302222222, std.mem.zeroes(WidePair), buildWideField),
        try ApplyCase(RefPair, u16).init(0xBEEF, ref_pair, buildRefField),
        try ApplyCase(myc.Ref(u64), u64).init(0x0222222201111111, try myc.Ref(u64).init(std.testing.io, test_store.wo(), 0x0222222201111111), buildLoadWide),
        try ApplyCase(Sum2Ref, Sum2Ref).init(Sum2Ref.init(myc.Ref(u16), 0, try myc.Ref(u16).init(std.testing.io, test_store.wo(), 0xBEEF)), std.mem.zeroes(Sum2Ref), buildSumRef),
        try ApplyCase(myc.Unit, bool).init(true, std.mem.zeroes(myc.Unit), buildApplyData),
        try ApplyCase(myc.AnyValue, u16).init(0xBEEF, try myc.AnyValue.init(u16, std.testing.io, test_store.wo(), 0xBEEF), buildUnwrapInput),
        try ApplyCase(myc.Unit, myc.AnyLazy).init(lazy_expected, std.mem.zeroes(myc.Unit), buildAnyLazyData),
        try ApplyCase(myc.Array(u4, 2), u4).init(0xB, std.mem.zeroes(myc.Array(u4, 2)), buildMuxNibble),
        try ApplyCase(u8, u8).init(0b100, 0, buildSetSlot),
        try ApplyCase(myc.Array(u32, 3), myc.Array(u32, 3)).init(.{ .slots = @as(u96, 0x0DEADBEE) << 32 }, std.mem.zeroes(myc.Array(u32, 3)), buildSetSlotWide),
        try ApplyCase(Pair, Pair).init(.{ .data = .{ .@"0" = 0, .@"1" = 0xCAFE } }, std.mem.zeroes(Pair), buildSetField),
        try ApplyCase(WidePair, WidePair).init(.{ .data = .{ .@"0" = 0, .@"1" = 0x0222222201111111 } }, std.mem.zeroes(WidePair), buildSetFieldWide),
        try ApplyCase(u8, u64).init(@as(u64, 1) << 33, 0, buildSetSlotFresh),
        try ApplyCase(Pair, u24).init(0xCAFEAB, .{ .data = .{ .@"0" = 0xAB, .@"1" = 0xCAFE } }, buildHalves),
        try ApplyCase(Sum2, u16).init(0xBEEF, Sum2.init(u16, 1, 0xBEEF), buildSumField),
        try ApplyCase(myc.Ref(L), u8).init(0xBB, lr0, buildListSlot),
        try ApplyCase(myc.Ref(L), L).init(l0, lr0, buildListIdentity),
        try ApplyCase(myc.Ref(L), myc.Ref(L)).init(lr_appended, lr0, buildListAppend),
        try ApplyCase(Apt, myc.Ref(L)).init(lr_concat, list_pair, buildListConcat),
        try ApplyCase(myc.Ref(L9), u9).init(0x0AA, lr9, buildListSlot),
        try ApplyCase(myc.Ref(L9), L9).init(l9_appended, lr9, buildListAppend9),
        try ApplyCase(myc.Array(u8, 3), myc.Array(u16, 3)).init(
            myc.Array(u16, 3).init(.{ 0x0101, 0x0102, 0x0103 }),
            myc.Array(u8, 3).init(.{ 1, 2, 3 }),
            buildMapArray,
        ),
        try ApplyCase(myc.Array(u4, 2), myc.Array(u8, 2)).init(
            myc.Array(u8, 2).init(.{ 0xFA, 0xFB }),
            myc.Array(u4, 2).init(.{ 0xA, 0xB }),
            buildMapNibbles,
        ),
        try ApplyCase(myc.Array(u8, 2), myc.Array(u64, 2)).init(
            myc.Array(u64, 2).init(.{ 0x3333333322222201, 0x3333333322222202 }),
            myc.Array(u8, 2).init(.{ 1, 2 }),
            buildMapWide,
        ),
        try ApplyCase(Apt, myc.Array(u8, 2)).init(
            myc.Array(u8, 2).init(.{ 0xAA, 0xDD }),
            list_pair,
            buildMapLists,
        ),
        try ApplyCase(myc.Array(u8, 2), Apt).init(
            list_map,
            myc.Array(u8, 2).init(.{ 1, 2 }),
            buildMapToList,
        ),
        try ApplyCase(myc.Array(u8, 2), myc.Array(u16, 2)).init(
            myc.Array(u16, 2).init(.{ 0x0101, 0x0202 }),
            myc.Array(u8, 2).init(.{ 1, 2 }),
            buildNestedMap,
        ),
    };

    var tr = try Translator.init(
        std.testing.io,
        std.testing.allocator,
        test_store.rw(),
    );
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    inline for (tcs) |tc| {
        var machine = VM.init(domain, std.testing.allocator, test_store.rw());
        defer machine.deinit();
        try machine.setApply(@TypeOf(tc).In, @TypeOf(tc).Out, tc.proc, tc.input);
        try machine.run(std.testing.io, .{ .steps = 1000 });
        const actual = try machine.output(@TypeOf(tc).Out);
        try std.testing.expectEqual(tc.expected, actual);
    }
}

test "eval" {
    const cases = .{
        .{ try buildLazy(bool, buildOne), true },
        .{ try buildLazy(u8, buildByte), 0xAB },
        .{ try buildLazy(u16, buildWord), 0xBEEF },
        .{ try buildLazy(u24, buildWide), 0xABCDEF },
        .{ try buildLazy(u32, buildSize), 0x01234567 },
        .{ try buildLazy(bool, buildCastOne), true },
        .{ try buildLazy(u16, buildSection), 0x4567 },
        .{ try buildLazy(u16, buildSectionBits), 0x3456 },
        .{ try buildLazy(bool, buildSlotBit), true },
        .{ try buildLazy(bool, buildSlotBitZero), false },
        .{ try buildLazy(u16, buildPostLoad), 0xBEEF },
        .{ try buildLazy(myc.Ref(u16), buildPostRefLoad), try myc.Ref(u16).init(std.testing.io, test_store.wo(), 0xBEEF) },
        .{ try buildLazy(u8, buildConcatByte), 0xBA },
        .{ try buildLazy(u64, buildConcatWord), 0x0222222201111111 },
        .{ try buildLazy(u32, buildIndexConst), 0x12345678 },
        .{ try buildLazy(u32, buildSectionWide), 0x22220111 },
        .{ try buildLazy(u32, buildSectionBitsWide), 0x20111111 },
        .{ try buildLazy(u64, buildSectionFull), 0x0222222201111111 },
        .{ try buildLazy(u64, buildPostLoadWide), 0x0222222201111111 },
        .{ try buildLazy(bool, buildSlotWide), true },
        .{ try buildLazy(u27, buildWideLiteral), 0x07FFFFFF },
        .{ try buildLazy(u64, buildDataField), 0x0222222201111111 },
        .{ try buildLazy(bool, buildEqTrue), true },
        .{ try buildLazy(bool, buildEqFalse), false },
        .{ try buildLazy(bool, buildMux), true },
    };

    var tr = try Translator.init(
        std.testing.io,
        std.testing.allocator,
        test_store.rw(),
    );
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    inline for (cases) |c| {
        const Out = @TypeOf(c[0]).elem;
        var machine = VM.init(domain, std.testing.allocator, test_store.rw());
        defer machine.deinit();
        try machine.setEval(Out, c[0]);
        try machine.run(std.testing.io, .{ .steps = 1000 });
        try std.testing.expectEqual(c[1], try machine.output(Out));
    }
}

test "doEvalAny evaluates a type-erased lazy" {
    const cases = .{
        .{ try buildLazy(bool, buildOne), true },
        .{ try buildLazy(u8, buildByte), 0xAB },
        .{ try buildLazy(u16, buildWord), 0xBEEF },
        .{ try buildLazy(u24, buildWide), 0xABCDEF },
        .{ try buildLazy(u32, buildIndexConst), 0x12345678 },
        .{ try buildLazy(u64, buildConcatWord), 0x0222222201111111 },
        .{ try buildLazy(myc.Ref(u16), buildPostRefLoad), try myc.Ref(u16).init(std.testing.io, test_store.wo(), 0xBEEF) },
    };

    inline for (cases) |c| {
        const Out = @TypeOf(c[0]).elem;
        const out = (try myc.Lazy(Out).syncMType(std.testing.io, test_store.wo())).lazy.out;
        const lazy = myc.AnyLazy{ .prog = c[0].prog, .out = out };
        const got = try vmmod.doEvalAny(std.testing.io, std.testing.allocator, test_store.ro(), test_store.wo(), lazy);
        // The result is boxed under the lazy's output descriptor.
        try std.testing.expectEqual(c[1], try got.unwrap(Out, std.testing.io, test_store.ro()));
    }
}

/// emptyAv mints a well-formed empty data AnyValue: an Opaque-typed cell whose
/// type descriptor and value blob are posted, so no zero CIDs exist.
fn emptyAv(wo: myc.WO) !myc.AnyValue {
    const at = try myc.AnyType.initDyn(std.testing.io, wo, .{ .opaque_ = .{} });
    const cid = try wo.post(std.testing.io, 0, &.{});
    return .{ ._type = at, .ref = .{ .cid = cid } };
}

/// anyTypeOfValue builds the AnyType descriptor of T by posting a zero value.
/// The value bytes are never read; only the descriptor is used.
fn anyTypeOfValue(comptime T: type, wo: stores.WO) !myc.AnyType {
    const v: T = std.mem.zeroes(T);
    return (try myc.AnyValue.init(T, std.testing.io, wo, v))._type;
}

/// typeBoxData posts `at` as an AnyType value and returns program data typed
/// AnyType, so a `data()` node is a statically-resolvable type descriptor (the
/// type operand form CAST/MAKE_SUM/ANY*_UNWRAP require).
fn typeBoxData(wo: stores.WO, at: myc.AnyType) !myc.AnyValue {
    var boxed = at;
    const cid = try wo.post(std.testing.io, 0, myc.asBytes(myc.AnyType, &boxed));
    const box_ty = try myc.AnyType.initDyn(std.testing.io, wo, .{ .any_type = .{} });
    return .{ .ref = .{ .cid = cid }, ._type = box_ty };
}

/// setTypeData stores `at`'s descriptor as the program's data, so a `data()`
/// node in the body resolves to it statically.
fn setTypeData(b: *myc.Builder, wo: stores.WO, comptime T: type) !void {
    b.setData(try typeBoxData(wo, try anyTypeOfValue(T, wo)));
}

/// buildOne is a program body that ignores its input and evaluates to Bit 1.
fn buildOne(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.one();
}

/// buildLazy builds a lazy program with cb and posts it to test_store.
fn buildLazy(comptime Out: type, cb: *const fn (b: *myc.Builder, s: stores.WO) anyerror!void) !myc.Lazy(Out) {
    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    try cb(&b, test_store.wo());
    return b.flushLazy(Out, std.testing.io, test_store.wo());
}

// --- supporting program bodies ---

/// buildZero is a program body that ignores its input and evaluates to Bit 0.
fn buildZero(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.zero();
}

/// buildByte evaluates to Array[Bit, 8] 0xAB.
fn buildByte(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.bitArray(8, 0xAB);
}

/// buildWord evaluates to Array[Bit, 16] 0xBEEF.
fn buildWord(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.bitArray(16, 0xBEEF);
}

/// buildWide evaluates to Array[Bit, 24] 0xABCDEF.
fn buildWide(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.bitArray(24, 0xABCDEF);
}

/// buildSize evaluates to a Size (Array[Bit, 32]) holding 0x01234567.
fn buildSize(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.sizeConst(0x01234567);
}

/// buildIdentityOne evaluates to Bit 1 through an IDENTITY alias.
fn buildIdentityOne(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.identity(try b.one());
}

/// buildCastOne casts Bit 1 from the Bit descriptor and a Bit 1 value.
fn buildCastOne(b: *myc.Builder, wo: stores.WO) !void {
    try setTypeData(b, wo, myc.Bit);
    _ = try b.cast(try b.data(), try b.one());
}

/// buildCastWord casts Array[Bit, 16] 0x1234 from its descriptor and value.
fn buildCastWord(b: *myc.Builder, wo: stores.WO) !void {
    try setTypeData(b, wo, u16);
    _ = try b.cast(try b.data(), try b.bitArray(16, 0x1234));
}

/// buildSection evaluates to bits [0, 16) of a Size constant, exercising a
/// byte-aligned PICK_BYTES.
fn buildSection(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.section(try b.sizeConst(0x01234567), try b.sizeConst(0), try b.sizeConst(16));
}

/// buildSectionBits is buildSection with unaligned bounds, exercising the
/// bit-granular PICK_BITS path.
fn buildSectionBits(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.section(try b.sizeConst(0x01234567), try b.sizeConst(4), try b.sizeConst(20));
}

/// buildSlotBit evaluates to bit 3 of a byte constant through SLOT.
fn buildSlotBit(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.slot(try b.bitArray(8, 0xAB), try b.sizeConst(3));
}

/// buildSlotBitZero evaluates to bit 2 of a byte constant through SLOT.
fn buildSlotBitZero(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.slot(try b.bitArray(8, 0xAB), try b.sizeConst(2));
}

/// buildField casts a Product[u8, u16] from a 24-bit constant typed by the
/// product descriptor in DATA, then selects field 1 with a PICK_BYTES.
fn buildField(b: *myc.Builder, wo: stores.WO) !void {
    try setTypeData(b, wo, myc.Product(&.{ u8, u16 }));
    const prod = try b.cast(try b.data(), try b.bitArray(24, 0xABCDEF));
    _ = try b.field(prod, try b.sizeConst(1));
}

/// buildSlot casts an Array[u8, 3] from a 24-bit constant typed by the
/// array descriptor in DATA, then selects slot 1 with a PICK_BYTES.
fn buildSlot(b: *myc.Builder, wo: stores.WO) !void {
    try setTypeData(b, wo, myc.Array(u8, 3));
    const arr = try b.cast(try b.data(), try b.bitArray(24, 0xABCDEF));
    _ = try b.slot(arr, try b.sizeConst(1));
}

/// buildLoadInput reads the procedure's input through LOAD; In is Ref[T].
fn buildLoadInput(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.loadRef(try b.input());
}

/// buildSum builds a Sum[u8, u16] whose case 1 holds 0xBEEF; DATA is the
/// statically-known Sum descriptor.
fn buildSum(b: *myc.Builder, wo: stores.WO) !void {
    try setTypeData(b, wo, myc.Sum(&.{ u8, u16 }));
    _ = try b.makeSum(try b.data(), try b.sizeConst(1), try b.bitArray(16, 0xBEEF));
}

/// buildSumNarrow builds Sum[u8, u16] case 0, whose payload is narrower than
/// the sum's widest field.
fn buildSumNarrow(b: *myc.Builder, wo: stores.WO) !void {
    try setTypeData(b, wo, myc.Sum(&.{ u8, u16 }));
    _ = try b.makeSum(try b.data(), try b.sizeConst(0), try b.bitArray(8, 0xAB));
}

/// buildPostLoad posts a 16-bit constant and loads it back through its Ref.
fn buildPostLoad(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.loadRef(try b.postRef(try b.bitArray(16, 0xBEEF)));
}

/// buildPostRefLoad posts a Ref value (a refs-containing type, so posted under
/// a non-zero store key) and loads it back.
fn buildPostRefLoad(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.loadRef(try b.postRef(try b.postRef(try b.bitArray(16, 0xBEEF))));
}

/// buildConcatByte concatenates two 4-bit literals into one byte.
fn buildConcatByte(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.concat(try b.bitArray(4, 0xA), try b.bitArray(4, 0xB));
}

/// buildConcatWord concatenates two Size constants into a u64.
fn buildConcatWord(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.concat(try b.sizeConst(0x01111111), try b.sizeConst(0x02222222));
}

/// concatPair builds the 64-bit constant 0x0222222201111111 as the
/// concatenation of two Size constants.
fn concatPair(b: *myc.Builder) !u32 {
    return b.concat(try b.sizeConst(0x01111111), try b.sizeConst(0x02222222));
}

/// buildIndexConst evaluates to a constant built as a CONCAT chain of 4-bit
/// literals.
fn buildIndexConst(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.indexConst(0x12345678);
}

/// buildSectionWide selects a byte-aligned span out of a 64-bit value, so the
/// pick's operand is in the misc pool while its result is inline.
fn buildSectionWide(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.section(try concatPair(b), try b.sizeConst(16), try b.sizeConst(48));
}

/// buildSectionBitsWide is buildSectionWide with unaligned bounds.
fn buildSectionBitsWide(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.section(try concatPair(b), try b.sizeConst(4), try b.sizeConst(36));
}

/// buildSectionFull selects all 64 bits, so the pick's result is in the misc
/// pool too.
fn buildSectionFull(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.section(try concatPair(b), try b.sizeConst(0), try b.sizeConst(64));
}

/// buildPostLoadWide posts a 64-bit value (misc-pooled) and loads it back.
fn buildPostLoadWide(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.loadRef(try b.postRef(try concatPair(b)));
}

/// buildIdentityInput returns the procedure input through an IDENTITY alias.
fn buildIdentityInput(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.identity(try b.input());
}

/// buildUnit casts the empty product from a zero-width value and the Unit
/// descriptor in DATA.
fn buildUnit(b: *myc.Builder, wo: stores.WO) !void {
    try setTypeData(b, wo, myc.Unit);
    _ = try b.cast(try b.data(), try b.bitArray(0, 0));
}

/// buildWideField casts Product[u32, u64] from the concatenation of three
/// Size constants and selects field 1: 64 bits, a misc-pooled result.
fn buildWideField(b: *myc.Builder, wo: stores.WO) !void {
    try setTypeData(b, wo, myc.Product(&.{ u32, u64 }));
    const v = try b.concat(try concatPair(b), try b.sizeConst(0x03333333));
    const prod = try b.cast(try b.data(), v);
    _ = try b.field(prod, try b.sizeConst(1));
}

/// buildRefField selects the Ref[u16] field of a Product[Ref[u16], u16], so
/// the pick's result is refs-pooled.
fn buildRefField(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.loadRef(try b.field(try b.input(), try b.sizeConst(0)));
}

/// buildLoadWide loads a 64-bit value through the input Ref; T is wider than a
/// word, so LOAD's result goes to the misc pool.
fn buildLoadWide(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.loadRef(try b.input());
}

/// buildSumRef builds Sum[Ref[u16], u16] case 0 from a posted Ref, so both the
/// payload and the sum are wider than a word.
fn buildSumRef(b: *myc.Builder, wo: stores.WO) !void {
    try setTypeData(b, wo, myc.Sum(&.{ myc.Ref(u16), u16 }));
    _ = try b.makeSum(try b.data(), try b.sizeConst(0), try b.postRef(try b.bitArray(16, 0xBEEF)));
}

/// buildSlotWide selects bit 33 of a 64-bit value: the operand is misc-pooled
/// and the result is a single inline bit.
fn buildSlotWide(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.slot(try concatPair(b), try b.sizeConst(33));
}

/// buildWideLiteral evaluates to a 27-bit literal.
fn buildWideLiteral(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.bitArray(27, 0x07FFFFFF);
}

/// buildDataField evaluates to field 1 of the program's data product (an 80-bit
/// product, so the data value is misc-pooled).
fn buildDataField(b: *myc.Builder, s: stores.WO) !void {
    const P = myc.Product(&.{ u16, u64 });
    const v: P = .{ .data = .{ .@"0" = 0xBEEF, .@"1" = 0x0222222201111111 } };
    b.setData(try myc.AnyValue.init(P, std.testing.io, s, v));
    _ = try b.field(try b.data(), try b.sizeConst(1));
}

/// buildApplyData applies the Proc stored in the program's data to a zero B32:
/// DATA pushes the product, FIELD picks the Proc, MKPROC compiles it, and APPLY
/// runs it.
fn buildApplyData(b: *myc.Builder, s: stores.WO) !void {
    var inner = myc.Builder.init(std.testing.allocator);
    defer inner.deinit();
    _ = try inner.one();
    const inner_proc = try inner.flushProc(u32, bool, std.testing.io, s);

    const P = myc.Product(&.{myc.Proc(u32, bool)});
    const v: P = .{ .data = .{ .@"0" = inner_proc } };
    b.setData(try myc.AnyValue.init(P, std.testing.io, s, v));
    const proc_node = try b.field(try b.data(), try b.sizeConst(0));
    _ = try b.apply(proc_node, try b.sizeConst(0));
}

/// buildAnyLazyData evaluates to the AnyLazy stored in the program's data.
/// The 576-bit value loads out of the data section into the ANYLAZY pool.
fn buildAnyLazyData(b: *myc.Builder, s: stores.WO) !void {
    const lazy = try buildLazy(u8, buildByte);
    const out = (try myc.Lazy(u8).syncMType(std.testing.io, s)).lazy.out;
    b.setData(try myc.AnyValue.init(myc.AnyLazy, std.testing.io, s, .{ .prog = lazy.prog, .out = out }));
    _ = try b.data();
}

/// buildMapArray maps the input Array[u8, 3] to Array[u16, 3], concatenating
/// a constant high byte onto every element in the scope body.
fn buildMapArray(b: *myc.Builder, _: stores.WO) !void {
    const arr = try b.input();
    const elem = try b.mapEnter(arr);
    _ = try b.mapExit(try b.concat(elem, try b.bitArray(8, 0x01)));
}

/// buildMapNibbles maps Array[u4, 2] to Array[u8, 2], exercising unaligned
/// element extraction.
fn buildMapNibbles(b: *myc.Builder, _: stores.WO) !void {
    const arr = try b.input();
    const elem = try b.mapEnter(arr);
    _ = try b.mapExit(try b.concat(elem, try b.bitArray(4, 0xF)));
}

/// buildMapWide maps Array[u8, 2] to Array[u64, 2]: each element is widened
/// past a word, so results accumulate through the misc pool.
fn buildMapWide(b: *myc.Builder, _: stores.WO) !void {
    const arr = try b.input();
    const elem = try b.mapEnter(arr);
    const lo = try b.concat(elem, try b.bitArray(24, 0x222222));
    _ = try b.mapExit(try b.concat(lo, try b.indexConst(0x33333333)));
}

/// buildMapLists maps Array[List[u8], 2] to Array[u8, 2] by selecting element
/// 0 of each list element, exercising List-element extraction (each cell is
/// interned into the list pool before the body runs).
fn buildMapLists(b: *myc.Builder, _: stores.WO) !void {
    const arr = try b.input();
    const elem = try b.mapEnter(arr);
    _ = try b.mapExit(try b.listSlot(elem, try b.sizeConst(0)));
}

/// buildMapToList maps Array[u8, 2] to Array[List[u8], 2] by appending each
/// element to an empty list seed from DATA, so every scope result is a List
/// flushed and packed into the output array.
fn buildMapToList(b: *myc.Builder, s: stores.WO) !void {
    const L = myc.List(u8);
    const empty = try L.init(std.testing.io, s, &.{});
    const P = myc.Product(&.{L});
    const pv: P = .{ .data = .{ .@"0" = empty } };
    b.setData(try myc.AnyValue.init(P, std.testing.io, s, pv));
    const seed = try b.field(try b.data(), try b.sizeConst(0));
    const arr = try b.input();
    const elem = try b.mapEnter(arr);
    _ = try b.mapExit(try b.listAppend(seed, elem));
}

/// buildNestedMap maps Array[u8, 2] to Array[u16, 2] with a nested map in the
/// scope body: each outer element is re-typed as Array[u8, 1] and mapped by
/// an inner scope whose body concatenates the inner element with the outer
/// one. The inner body therefore reads both map depths while it runs.
fn buildNestedMap(b: *myc.Builder, s: stores.WO) !void {
    const arr_at = (try myc.AnyValue.init(myc.Array(u8, 1), std.testing.io, s, myc.Array(u8, 1).init(.{0})))._type;
    const P = myc.Product(&.{myc.AnyType});
    const pv: P = .{ .data = .{ .@"0" = arr_at } };
    b.setData(try myc.AnyValue.init(P, std.testing.io, s, pv));
    const arr_ex = try b.field(try b.data(), try b.sizeConst(0));

    const arr = try b.input();
    const outer = try b.mapEnter(arr);
    const one = try b.cast(arr_ex, outer);
    const inner = try b.mapEnter(one);
    const widened = try b.concat(inner, outer);
    const mapped = try b.mapExit(widened);
    _ = try b.mapExit(try b.slot(mapped, try b.sizeConst(0)));
}

/// buildUnwrapInput unwraps the AnyValue input as its declared u16 (via the
/// u16 descriptor in DATA) and loads the value out of the cell.
fn buildUnwrapInput(b: *myc.Builder, wo: stores.WO) !void {
    try setTypeData(b, wo, u16);
    _ = try b.unwrap(try b.data(), try b.input());
}

/// buildEqTrue compares two equal byte constants.
fn buildEqTrue(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.eq(try b.bitArray(8, 0xAB), try b.bitArray(8, 0xAB));
}

/// buildEqFalse compares two different byte constants.
fn buildEqFalse(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.eq(try b.bitArray(8, 0xAB), try b.bitArray(8, 0xAC));
}

/// buildMux selects bit 1 of an 8-bit table.
fn buildMux(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.mux(try b.bitArray(8, 0b1001_0110), try b.bitArray(3, 1));
}

/// buildMuxNibble picks a 4-bit element out of a two-element table; the
/// table's Array[u4,2] descriptor is carried in DATA.
fn buildMuxNibble(b: *myc.Builder, wo: stores.WO) !void {
    try setTypeData(b, wo, myc.Array(u4, 2));
    const table = try b.cast(try b.data(), try b.bitArray(8, 0xAB));
    _ = try b.mux(table, try b.bitArray(1, 0));
}

/// buildSetSlot sets bit 2 of the input array.
fn buildSetSlot(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.setSlot(try b.input(), try b.sizeConst(2), try b.one());
}

/// buildSetSlotWide replaces element 1 of a 96-bit array.
fn buildSetSlotWide(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.setSlot(try b.input(), try b.sizeConst(1), try b.sizeConst(0x0DEADBEE));
}

/// buildSetField replaces field 1 of a 24-bit product.
fn buildSetField(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.setField(try b.input(), try b.sizeConst(1), try b.bitArray(16, 0xCAFE));
}

/// buildSetFieldWide replaces the 64-bit field of a 96-bit product.
fn buildSetFieldWide(b: *myc.Builder, _: stores.WO) !void {
    const v = try b.concat(try b.sizeConst(0x01111111), try b.sizeConst(0x02222222));
    _ = try b.setField(try b.input(), try b.sizeConst(1), v);
}

/// buildSetSlotFresh replaces an element of a fresh 64-bit array. The array
/// has one consumer, so the translator emits the in-place opcode; this
/// exercises the owned MISC path (the array does not fit in a word).
fn buildSetSlotFresh(b: *myc.Builder, _: stores.WO) !void {
    const arr = try b.concat(try b.sizeConst(0), try b.sizeConst(0));
    _ = try b.setSlot(arr, try b.sizeConst(33), try b.one());
}

/// buildHalves concatenates both input fields, so INPUT is read twice.
fn buildHalves(b: *myc.Builder, _: stores.WO) !void {
    const lo = try b.field(try b.input(), try b.sizeConst(0));
    const hi = try b.field(try b.input(), try b.sizeConst(1));
    _ = try b.concat(lo, hi);
}

/// buildSumField extracts case 1's payload from the input sum.
fn buildSumField(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.field(try b.input(), try b.sizeConst(1));
}

/// buildListSlot loads the Ref[List[u8]] input and selects element 1.
fn buildListSlot(b: *myc.Builder, _: stores.WO) !void {
    const l = try b.loadRef(try b.input());
    _ = try b.listSlot(l, try b.sizeConst(1));
}

/// buildListIdentity returns the loaded list itself, so the VM output path
/// exercises popList.
fn buildListIdentity(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.loadRef(try b.input());
}

/// buildListAppend loads the input list, appends a byte, and posts the
/// resulting list through its Ref.
fn buildListAppend(b: *myc.Builder, _: stores.WO) !void {
    const l = try b.loadRef(try b.input());
    _ = try b.postRef(try b.listAppend(l, try b.bitArray(8, 0xDD)));
}

/// buildListConcat concatenates the two list cells in the input array and
/// posts the resulting list.
fn buildListConcat(b: *myc.Builder, _: stores.WO) !void {
    _ = try b.postRef(try b.listConcat(try b.input()));
}

/// buildListAppend9 appends a 9-bit element, exercising bit-packed items.
fn buildListAppend9(b: *myc.Builder, _: stores.WO) !void {
    const l = try b.loadRef(try b.input());
    _ = try b.listAppend(l, try b.bitArray(9, 0x1FF));
}
