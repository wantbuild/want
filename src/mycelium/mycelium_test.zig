const std = @import("std");
const mycelium = @import("mycelium.zig");
const values = @import("values.zig");
const stores = @import("stores");

const PackedPair = packed struct {
    a: u8,
    b: u16,
};

const Choice = union(enum(u2)) {
    small: u8,
    large: u16,
};

const StructWithUnion = struct {
    x: Choice,
    y: u32,
    z: u8,
};

test "post/load roundtrip" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    const wo = rw.wo();
    const ro = rw.ro();

    const cases = .{
        .{ .value = @as(u8, 42), .type = u8 },
        .{ .value = @as(u32, 12345), .type = u32 },
        .{ .value = @as(u64, 0xDEADBEEF_CAFEBABE), .type = u64 },
        .{ .value = @as(u256, 0xDEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE), .type = u256 },
    };

    inline for (cases) |case| {
        const ref = try mycelium.post(case.type, std.testing.io, wo, case.value);
        const loaded = try mycelium.load(case.type, std.testing.io, ro, ref);
        try std.testing.expectEqual(case.value, loaded);
    }
}

test "asBytes" {
    const cases = .{
        .{ .value = @as(u8, 0x2A), .bits = 8 },
        .{ .value = @as(u13, 0x1234), .bits = 13 },
        .{ .value = @as(u16, 0xABCD), .bits = 16 },
        .{ .value = @as(u32, 0x01020304), .bits = 32 },
        .{ .value = @as(u64, 0xDEADBEEF_CAFEBABE), .bits = 64 },
        .{ .value = @as(u128, 0xDEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE), .bits = 128 },
        .{ .value = @as(u256, 0xDEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE), .bits = 256 },
        .{ .value = PackedPair{ .a = 0xA1, .b = 0x2233 }, .bits = 24 },
        .{ .value = values.Array(u8, 2).init(.{ 1, 2 }), .bits = 16 },
        .{ .value = values.Array(u16, 2).init(.{ 0x1122, 0x3344 }), .bits = 32 },
        .{ .value = values.Array(u16, 3).init(.{ 1, 2, 3 }), .bits = 48 },
        .{ .value = values.Array(u7, 3).init(.{ 1, 2, 3 }), .bits = 21 },
        .{ .value = values.Ref(values.Opaque){ .cid = 0 }, .bits = 256 },
        .{ .value = values.Sum(&.{ u1, u2, u3, u4 }).init(u1, 0, @as(u1, 1)), .bits = 4 + 2 },
        .{ .value = values.Product(&.{}){ .data = .{} }, .bits = 0 },
        .{ .value = values.Product(&.{u1}){ .data = .{ .@"0" = 1 } }, .bits = 1 },
        .{ .value = values.List(u1024){ .ref = .{ .cid = 0 }, .len = 100 }, .bits = mycelium.LIST_BITS },
        .{ .value = values.List(u1){ .ref = .{ .cid = 0 }, .len = 1 }, .bits = mycelium.LIST_BITS },

        .{ .value = values.AnyProg{ .ref = .{ .cid = 0 }, .len = 0, .has_data = true }, .bits = mycelium.ANY_PROG_BITS },
        .{ .value = values.AnyType{ .ref = .{ .cid = 0 }, .type2 = .{ .code = .ANY_TYPE } }, .bits = mycelium.ANY_TYPE_BITS },
        .{ .value = values.AnyValue{ .ref = .{ .cid = 0 }, ._type = .{ .ref = .{ .cid = 0 }, .type2 = .{ .code = .ANY_VALUE } } }, .bits = mycelium.ANY_VALUE_BITS },
    };

    inline for (cases, 0..) |c, i| {
        var v = c.value;
        const bytes = values.asBytes(@TypeOf(v), &v);
        const expected_len = divCeil(c.bits, 8);
        try std.testing.expectEqual(@bitSizeOf(@TypeOf(v)), c.bits);
        std.testing.expectEqual(@as(usize, expected_len), bytes.len) catch {
            std.debug.print("{} {any} {x}\n", .{ i, v, bytes });
        };
    }
}

test "fingerprint is defined on the AnyValue format" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const io = std.testing.io;
    const wo = mem.wo();

    // The free function places the value in an AnyValue and fingerprints
    // that AnyValue; it must agree with building the AnyValue by hand.
    const by_fn = mycelium.fingerprint(u32, 0xCAFEBABE);
    const by_av = (try mycelium.AnyValue.init(u32, io, wo, @as(u32, 0xCAFEBABE))).fingerprint();
    try std.testing.expectEqual(by_av, by_fn);

    // Equal type and value produce equal fingerprints...
    const a = try mycelium.AnyValue.init(u32, io, wo, @as(u32, 7));
    const b = try mycelium.AnyValue.init(u32, io, wo, @as(u32, 7));
    try std.testing.expectEqual(a.fingerprint(), b.fingerprint());

    // ...and a different value or type produces a different fingerprint.
    const c = try mycelium.AnyValue.init(u32, io, wo, @as(u32, 8));
    try std.testing.expect(a.fingerprint() != c.fingerprint());
    const d = try mycelium.AnyValue.init(u64, io, wo, @as(u64, 7));
    try std.testing.expect(a.fingerprint() != d.fingerprint());
}

fn divCeil(x: u32, q: u32) u32 {
    var ret = x / q;
    if (x % q != 0) {
        ret = ret + 1;
    }
    return ret;
}

test "sync copies a value's dependencies" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    var dst = stores.Mem.init(allocator);
    defer dst.deinit();

    // Post each value's dependency blob(s) to src.
    const elems = [_]u32{ 1, 2, 3 };
    const string = try mycelium.String.init(std.testing.io, src.wo(), "hello");
    const list = try mycelium.List(u32).init(std.testing.io, src.wo(), &elems);
    const ref_pointee = try values.post(u32, std.testing.io, src.wo(), 42);
    const sum_pointee = try values.post(u32, std.testing.io, src.wo(), 7);
    const product_pointee = try values.post(u32, std.testing.io, src.wo(), 99);
    const prog_cid = try src.wo().post(std.testing.io, 0, "prog-bytes");
    const any_type = try mycelium.AnyType.init(mycelium.BitType, std.testing.io, src.wo(), .{});
    const any_value = try mycelium.AnyValue.init(u8, std.testing.io, src.wo(), 42);

    const S = mycelium.Sum(&.{ u32, mycelium.Ref(u32) });
    const P = mycelium.Product(&.{ u8, mycelium.Ref(u32) });

    const cases = .{
        .{ .value = string, .dep = string.ref.cid },
        .{ .value = list, .dep = list.ref.cid },
        .{ .value = mycelium.Ref(u32){ .cid = ref_pointee.cid }, .dep = ref_pointee.cid },
        .{ .value = S.init(mycelium.Ref(u32), 1, mycelium.Ref(u32){ .cid = sum_pointee.cid }), .dep = sum_pointee.cid },
        .{ .value = P{ .data = .{ .@"0" = 1, .@"1" = mycelium.Ref(u32){ .cid = product_pointee.cid } } }, .dep = product_pointee.cid },
        .{ .value = mycelium.AnyProg{ .ref = .{ .cid = prog_cid }, .len = 0, .has_data = false }, .dep = prog_cid },
        .{ .value = any_type, .dep = any_type.ref.cid },
        .{ .value = any_value, .dep = any_value.ref.cid },
    };

    inline for (cases) |c| {
        try mycelium.sync(@TypeOf(c.value), std.testing.io, std.testing.allocator, src.ro(), dst.wo(), c.value);
        try expectExists(dst.ro(), c.dep);
    }
}

test "sync chains from src through dst1 to dst2" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();

    // Post each value's dependency blob(s) to src.
    const elems = [_]u32{ 1, 2, 3 };
    const string = try mycelium.String.init(std.testing.io, src.wo(), "hello");
    const list = try mycelium.List(u32).init(std.testing.io, src.wo(), &elems);
    const ref_pointee = try values.post(u32, std.testing.io, src.wo(), 42);
    const sum_pointee = try values.post(u32, std.testing.io, src.wo(), 7);
    const product_pointee = try values.post(u32, std.testing.io, src.wo(), 99);
    const prog_cid = try src.wo().post(std.testing.io, 0, "prog-bytes");
    const any_type = try mycelium.AnyType.init(mycelium.BitType, std.testing.io, src.wo(), .{});
    const any_value = try mycelium.AnyValue.init(u8, std.testing.io, src.wo(), 42);

    const S = mycelium.Sum(&.{ u32, mycelium.Ref(u32) });
    const P = mycelium.Product(&.{ u8, mycelium.Ref(u32) });

    // A list whose element type is not byte-aligned, mirroring wantfs' wire
    // entries (a key product plus a 289-bit sum = 641 bits per element), so
    // elements straddle byte boundaries and sync must slice them at bit
    // granularity.
    const MKey = mycelium.Product(&.{ mycelium.String, u16, u16, u32 });
    const Info = mycelium.Product(&.{u32});
    const MVal = mycelium.Sum(&.{ Info, mycelium.List(u8) });
    const MEntry = mycelium.Product(&.{ MKey, MVal });
    const extent = mycelium.List(u8){ .ref = .{ .cid = try src.wo().post(std.testing.io, 0, "beta-bytes") }, .len = 10 };
    const entries = [_]MEntry{
        .{ .data = .{
            .@"0" = MKey{ .data = .{ .@"0" = try mycelium.String.init(std.testing.io, src.wo(), "alpha"), .@"1" = 0, .@"2" = 0, .@"3" = 0 } },
            .@"1" = MVal.init(Info, 0, Info{ .data = .{ .@"0" = 0o100644 } }),
        } },
        .{ .data = .{
            .@"0" = MKey{ .data = .{ .@"0" = try mycelium.String.init(std.testing.io, src.wo(), "beta"), .@"1" = 5, .@"2" = 0, .@"3" = 5 } },
            .@"1" = MVal.init(mycelium.List(u8), 1, extent),
        } },
    };
    const entries_list = try values.List(MEntry).init(std.testing.io, src.wo(), &entries);

    // A prog whose data (the AnyValue at the head of the prog blob) carries
    // dependencies, plus the Lazy/Proc wrappers and an AnyValue-wrapped Proc
    // (the shape spore's ApplyTask.main takes), which route through the
    // dynamic .proc payload path.
    const prog_data = try mycelium.AnyValue.init(P, std.testing.io, src.wo(), P{ .data = .{ .@"0" = 1, .@"1" = mycelium.Ref(u32){ .cid = ref_pointee.cid } } });
    const prog = try mycelium.AnyProg.init(std.testing.io, src.wo(), prog_data, &.{});
    const lazy = mycelium.Lazy(u8){ .prog = prog };
    const proc = mycelium.Proc(u8, u8){ .prog = prog };
    const proc_av = try mycelium.AnyValue.init(mycelium.Proc(u8, u8), std.testing.io, src.wo(), proc);

    const cases = .{
        .{ .value = string },
        .{ .value = list },
        .{ .value = mycelium.Ref(u32){ .cid = ref_pointee.cid } },
        .{ .value = S.init(mycelium.Ref(u32), 1, mycelium.Ref(u32){ .cid = sum_pointee.cid }) },
        .{ .value = P{ .data = .{ .@"0" = 1, .@"1" = mycelium.Ref(u32){ .cid = product_pointee.cid } } } },
        .{ .value = mycelium.AnyProg{ .ref = .{ .cid = prog_cid }, .len = 0, .has_data = false } },
        .{ .value = any_type },
        .{ .value = any_value },
        .{ .value = entries_list },
        .{ .value = prog },
        .{ .value = lazy },
        .{ .value = proc },
        .{ .value = proc_av },
    };

    inline for (cases) |c| {
        var dst1 = stores.Mem.init(allocator);
        defer dst1.deinit();
        var dst2 = stores.Mem.init(allocator);
        defer dst2.deinit();

        try mycelium.sync(@TypeOf(c.value), std.testing.io, std.testing.allocator, src.ro(), dst1.wo(), c.value);
        try mycelium.sync(@TypeOf(c.value), std.testing.io, std.testing.allocator, dst1.ro(), dst2.wo(), c.value);
    }
}

fn expectExists(ro: stores.RO, cid: stores.CID) !void {
    var cids = [_]stores.CID{cid};
    try std.testing.expect(try ro.exists(std.testing.io, &cids));
}

test "sync copies a prog's data dependencies" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    var dst = stores.Mem.init(allocator);
    defer dst.deinit();

    // The prog's data (the AnyValue at the head of the prog blob) is a
    // Product carrying a Ref, so syncing the prog must bring over the data
    // blob, the pointee blob, and the type descriptor closure before the
    // prog blob itself.
    const P = mycelium.Product(&.{ u8, mycelium.Ref(u32) });
    const pointee = try values.post(u32, std.testing.io, src.wo(), 42);
    const data = try mycelium.AnyValue.init(P, std.testing.io, src.wo(), P{ .data = .{ .@"0" = 1, .@"1" = mycelium.Ref(u32){ .cid = pointee.cid } } });
    const prog = try mycelium.AnyProg.init(std.testing.io, src.wo(), data, &.{});

    try mycelium.sync(@TypeOf(prog), std.testing.io, std.testing.allocator, src.ro(), dst.wo(), prog);
    try expectExists(dst.ro(), prog.ref.cid);
    try expectExists(dst.ro(), data.ref.cid);
    try expectExists(dst.ro(), data._type.ref.cid);
    try expectExists(dst.ro(), pointee.cid);

    // A second sync is a no-op: the prog blob is already in dst.
    try mycelium.sync(@TypeOf(prog), std.testing.io, std.testing.allocator, src.ro(), dst.wo(), prog);
}

test "List.init posts the Array bit layout" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const wo = mem.wo();

    // u13 is not byte-aligned, so this exercises bit-packing.
    const elems = [_]u13{ 0x1FFF, 0x02, 0x1555 };
    const list = try values.List(u13).init(std.testing.io, wo, &elems);

    const A = values.Array(u13, 3);
    const arr: A = .{ .slots = @as(u39, elems[0]) | (@as(u39, elems[1]) << 13) | (@as(u39, elems[2]) << 26) };
    const arr_ref = try values.post(A, std.testing.io, wo, arr);

    try std.testing.expectEqual(arr_ref.cid, list.ref.cid);
    try std.testing.expectEqual(@as(u32, elems.len), list.len);
}

test "HeapValue init/deinit does not leak" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();

    // Covers scalars (array-of-bit), strings (list of bytes), and opaque
    // values. The value blob must be loaded into the arena *before* the arena
    // is copied into the returned ManValue, or deinit has nothing to free.
    const av = try values.AnyValue.init(u8, std.testing.io, store.wo(), 42);
    var hv = try @import("dyn.zig").ManValue.init(std.testing.io, allocator, store.ro(), av);
    hv.deinit();
}

const analyze = @import("analyze.zig");

/// decodeProg extracts the instruction slice a Builder emitted.
fn decodeProg(a: std.mem.Allocator, b: anytype) ![]mycelium.I {
    const prog = try a.alloc(mycelium.I, b.n);
    for (prog, 0..) |*p, k| p.* = try b.at(@intCast(k));
    return prog;
}

/// bitAnyType mints the Bit type descriptor the way analyze does.
fn bitAnyType(rw: stores.RW) !mycelium.AnyType {
    return mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .bit = .{} });
}

/// bitData mints the program-data AnyValue for the analyze data parameter.
fn bitData(rw: stores.RW) !mycelium.AnyValue {
    return mycelium.AnyValue.init(mycelium.BitType, std.testing.io, rw.wo(), .{});
}

test "analyze + check infers node info (table)" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Expected types, built the same way analyze mints descriptors, so the
    // content-addressed CIDs match and DynType.eql holds.
    const bit_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .bit = .{} });
    const bit: mycelium.DynType = .{ .bit = .{} };
    const ref_bit: mycelium.DynType = .{ .ref = .{ .elem = bit_at } };
    const list_bit: mycelium.DynType = .{ .list = .{ .elem = bit_at } };
    const t2_root: mycelium.DynType = .{ .type2 = mycelium.Type2._Type2 };
    const arr2: mycelium.DynType = .{ .array = .{ .elem = bit_at, .len = 2 } };
    const arr3: mycelium.DynType = .{ .array = .{ .elem = bit_at, .len = 3 } };
    const arr4: mycelium.DynType = .{ .array = .{ .elem = bit_at, .len = 4 } };
    const arr8: mycelium.DynType = .{ .array = .{ .elem = bit_at, .len = 8 } };
    const b32: mycelium.DynType = .{ .array = .{ .elem = bit_at, .len = 32 } };
    // CONCAT of same-element arrays widens the array.
    const arr16: mycelium.DynType = .{ .array = .{ .elem = bit_at, .len = 16 } };

    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = mycelium.Builder.init(fba.allocator());
    defer b.deinit();
    _ = try b.input(); // 0
    _ = try b.identity(0); // 1
    _ = try b.zero(); // 2
    _ = try b.one(); // 3
    _ = try b.eq(0, 3); // 4
    const posted = try b.postRef(0); // 5
    _ = try b.loadRef(posted); // 6
    const arr8a = try b.bitArray(8, 0xFF); // 7
    const arr8b = try b.bitArray(8, 0x0F); // 8
    _ = try b.concat(arr8a, arr8b); // 9: Product[Array[Bit,8], Array[Bit,8]]
    const idx3 = try b.sizeConst(3); // 10
    _ = try b.slot(arr8a, idx3); // 11
    const sel = try b.bitArray(2, 0b01); // 12
    _ = try b.bitArray(2, 0b10); // 13
    const table = try b.bitArray(4, 0b0110); // 14
    _ = try b.mux(table, sel); // 15
    _ = try b.cond(2, 3); // 16
    _ = try b.condNot(2, 3); // 17
    _ = try b.unite(16, 17); // 18
    _ = try b.setSlot(arr8a, idx3, 3); // 19
    const beg = try b.sizeConst(2); // 20
    const end = try b.sizeConst(5); // 21
    _ = try b.section(arr8a, beg, end); // 22
    const listed = try b.arraySlice(arr8a, beg, end); // 23
    _ = try b.listSlice(listed, beg, end); // 24
    _ = try b.root(); // 25
    _ = try b.sizeType(); // 26
    _ = try b.identity(0); // 27: result is the input (Bit), matching ctx.out

    const prog = try decodeProg(a, &b);
    const ctx: analyze.ProgCtx = .{ .proc = .{ .in = bit_at, .out = bit_at } };
    const data = try bitData(rw);

    const infos = try a.alloc(analyze.NodeInfo, prog.len);
    try analyze.analyze(std.testing.io, a, rw, ctx, data, prog, infos);
    try analyze.check(std.testing.io, a, rw, ctx, data, prog, infos);

    // One table row per node, in program order.
    const expected = [_]mycelium.DynType{
        bit, // 0 INPUT
        bit, // 1 IDENTITY
        bit, // 2 ZERO
        bit, // 3 ONE
        bit, // 4 EQ
        ref_bit, // 5 POST
        bit, // 6 LOAD
        arr8, // 7 BITARRAY_LITERAL
        arr8, // 8 BITARRAY_LITERAL
        arr16, // 9 CONCAT
        b32, // 10 SIZE_LITERAL
        bit, // 11 SLOT
        arr2, // 12 BITARRAY_LITERAL
        arr2, // 13 BITARRAY_LITERAL
        arr4, // 14 BITARRAY_LITERAL (the MUX table)
        bit, // 15 MUX
        bit, // 16 COND
        bit, // 17 COND_NOT
        bit, // 18 UNITE
        arr8, // 19 SET_SLOT
        b32, // 20 SIZE_LITERAL
        b32, // 21 SIZE_LITERAL
        arr3, // 22 SECTION
        list_bit, // 23 ARRAY_SLICE
        list_bit, // 24 LIST_SLICE
        t2_root, // 25 ROOT
        b32, // 26 SIZE_TYPE
        bit, // 27 IDENTITY (the result)
    };
    try std.testing.expectEqual(expected.len, infos.len);
    for (expected, infos, 0..) |want, got, k| {
        if (!want.eql(got.type_)) {
            std.debug.print("node {d}: expected {any}, got {any}\n", .{ k, want, got.type_ });
            return error.TestUnexpectedResult;
        }
    }

    // Spot-check the other NodeInfo fields.
    try std.testing.expect(infos[0].known_at == .calltime); // INPUT
    try std.testing.expect(infos[7].known_at == .constant); // literal
    try std.testing.expectEqual(@as(usize, 0), infos[0].effects.len);
    try std.testing.expectEqual(@as(usize, 0), infos[18].conds.len); // unite removed conds
    try std.testing.expectEqual(@as(usize, 1), infos[16].conds.len);
    try std.testing.expectEqual(@as(u32, 2), infos[16].conds[0].getGate());
    try std.testing.expect(!infos[16].conds[0].negated);
    try std.testing.expectEqual(@as(u32, 2), infos[17].conds[0].getGate());
    try std.testing.expect(infos[17].conds[0].negated);
}

/// NegCase is one malformed-program table row: how to build the program,
/// which phase rejects it, the expected error, and the context to run in.
const NegCase = struct {
    name: []const u8,
    build: *const fn (*mycelium.Builder) anyerror!void,
    phase: enum { analyze, check },
    err: anyerror,
    ctx: enum { proc_bit, proc_out_mismatch, lazy },
};

fn buildConditionalResult(b: *mycelium.Builder) anyerror!void {
    const gate = try b.zero();
    const inp = try b.input();
    _ = try b.cond(gate, inp);
}

fn buildDegenerateUnite(b: *mycelium.Builder) anyerror!void {
    const zero = try b.zero();
    const one = try b.one();
    _ = try b.unite(zero, one);
}

fn buildInputOnly(b: *mycelium.Builder) anyerror!void {
    _ = try b.input();
}

fn buildMuxBadShape(b: *mycelium.Builder) anyerror!void {
    const sel = try b.bitArray(2, 0b01);
    const table = try b.bitArray(2, 0b00); // 2 entries, but sel has 2 bits
    _ = try b.mux(table, sel);
}

test "analyze/check reject malformed programs (table)" {
    const cases = [_]NegCase{
        .{ .name = "conditional result", .build = buildConditionalResult, .phase = .check, .err = error.ResultConditional, .ctx = .proc_bit },
        .{ .name = "degenerate unite", .build = buildDegenerateUnite, .phase = .check, .err = error.DegenerateUnite, .ctx = .proc_bit },
        .{ .name = "result type mismatch", .build = buildInputOnly, .phase = .check, .err = error.ResultTypeMismatch, .ctx = .proc_out_mismatch },
        .{ .name = "mux table not 2^n", .build = buildMuxBadShape, .phase = .check, .err = error.MuxTableShape, .ctx = .proc_bit },
        .{ .name = "input in lazy context", .build = buildInputOnly, .phase = .analyze, .err = error.InputInLazyContext, .ctx = .lazy },
    };

    const allocator = std.testing.allocator;
    for (cases) |case| {
        var mem = stores.Mem.init(allocator);
        defer mem.deinit();
        const rw = mem.rw();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const bit_at = try bitAnyType(rw);

        var buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        var b = mycelium.Builder.init(fba.allocator());
        defer b.deinit();
        try case.build(&b);
        const prog = try decodeProg(a, &b);

        const ctx: analyze.ProgCtx = switch (case.ctx) {
            .proc_bit => .{ .proc = .{ .in = bit_at, .out = bit_at } },
            .proc_out_mismatch => blk: {
                const out_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 8 } });
                break :blk .{ .proc = .{ .in = bit_at, .out = out_at } };
            },
            .lazy => .{ .lazy = .{ .out = bit_at } },
        };
        const data = try bitData(rw);
        const infos = try a.alloc(analyze.NodeInfo, prog.len);

        errdefer std.debug.print("case '{s}' failed\n", .{case.name});
        switch (case.phase) {
            .analyze => try std.testing.expectError(case.err, analyze.analyze(std.testing.io, a, rw, ctx, data, prog, infos)),
            .check => {
                try analyze.analyze(std.testing.io, a, rw, ctx, data, prog, infos);
                try std.testing.expectError(case.err, analyze.check(std.testing.io, a, rw, ctx, data, prog, infos));
            },
        }
    }
}

test "check CRAFT into an AnyValueType target" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The target type node evaluates to the AnyValue erasure: INPUT typed
    // by a Proc{in, out} of AnyValue.
    const av_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .any_value = .{} });
    const ctx: analyze.ProgCtx = .{ .proc = .{ .in = av_at, .out = av_at } };

    // The cell payload type: Product{Ref[Value], Ref[Type], Type2} — both
    // refs name the same type descriptor (Type == typeOf(Value)), and the
    // Type2 field is Type2-typed (Type2 == typeOf(Type)). The field
    // descriptors must be posted so their element descriptors load.
    const elem_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .bit = .{} });
    const other_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .type2 = mycelium.Type2._Type2 });
    const ref_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = elem_at } });
    const ref_other_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = other_at } });
    const t2_field_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .type2 = mycelium.Type2._Type2 });

    // Positive: a consistent cell is accepted.
    {
        const cell_fields = [_]mycelium.AnyType{ ref_at, ref_at, t2_field_at };
        const cell_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .product = &cell_fields });
        var cell_zeros: [68]u8 = @splat(0);
        // REFS-POSSIBLE: these 68 zero bytes are a Product{Ref, Ref, Type2}
        // cell blob; the Ref fields are present (zero-valued), so the 0 salt
        // is not provably correct (the rule would key it by cell_at's cid).
        const cell_data: mycelium.AnyValue = .{ ._type = cell_at, .ref = .{ .cid = try rw.wo().post(std.testing.io, 0, &cell_zeros) } };

        var buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        var b = mycelium.Builder.init(fba.allocator());
        defer b.deinit();
        const in = try b.input();
        const data = try b.data();
        _ = try b.craft(in, data);

        const prog = try decodeProg(a, &b);
        const infos = try a.alloc(analyze.NodeInfo, prog.len);
        try analyze.analyze(std.testing.io, a, rw, ctx, cell_data, prog, infos);
        try analyze.check(std.testing.io, a, rw, ctx, cell_data, prog, infos);
        try std.testing.expect(infos[prog.len - 1].type_ == .any_value);
    }

    // Negative: the middle ref naming a different type descriptor than the
    // value ref (Type != typeOf(Value)) is rejected.
    {
        const cell_fields = [_]mycelium.AnyType{ ref_at, ref_other_at, t2_field_at };
        const cell_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .product = &cell_fields });
        var cell_zeros: [68]u8 = @splat(0);
        // REFS-POSSIBLE: these 68 zero bytes are a Product{Ref, Ref, Type2}
        // cell blob; the Ref fields are present (zero-valued), so the 0 salt
        // is not provably correct (the rule would key it by cell_at's cid).
        const cell_data: mycelium.AnyValue = .{ ._type = cell_at, .ref = .{ .cid = try rw.wo().post(std.testing.io, 0, &cell_zeros) } };

        var buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        var b = mycelium.Builder.init(fba.allocator());
        defer b.deinit();
        const in = try b.input();
        const data = try b.data();
        _ = try b.craft(in, data);

        const prog = try decodeProg(a, &b);
        const infos = try a.alloc(analyze.NodeInfo, prog.len);
        try analyze.analyze(std.testing.io, a, rw, ctx, cell_data, prog, infos);
        try std.testing.expectError(error.CraftPayloadNotAnyValue, analyze.check(std.testing.io, a, rw, ctx, cell_data, prog, infos));
    }

    // Negative: a Bit payload is not a self-describing cell at all.
    {
        var buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        var b = mycelium.Builder.init(fba.allocator());
        defer b.deinit();
        const in = try b.input();
        const zero = try b.zero();
        _ = try b.craft(in, zero);

        const prog = try decodeProg(a, &b);
        const infos = try a.alloc(analyze.NodeInfo, prog.len);
        const bit_data = try bitData(rw);
        try analyze.analyze(std.testing.io, a, rw, ctx, bit_data, prog, infos);
        try std.testing.expectError(error.CraftPayloadNotAnyValue, analyze.check(std.testing.io, a, rw, ctx, bit_data, prog, infos));
    }
}

test "check CRAFT into an AnyType target accepts a descriptor payload" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The target type node evaluates to the AnyType erasure.
    const at_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .any_type = .{} });
    const ctx: analyze.ProgCtx = .{ .proc = .{ .in = at_at, .out = at_at } };

    // The descriptor payload type: Product{AnyType, Type2} — a Ref to the
    // descriptor blob and the Type2 code (288 bits, the AnyType layout).
    // The field descriptors must be posted so they load.
    const elem_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .bit = .{} });
    const ref_field_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = elem_at } });
    const t2_field_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .type2 = mycelium.Type2._Type2 });
    const desc_fields = [_]mycelium.AnyType{ ref_field_at, t2_field_at };
    const desc_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .product = &desc_fields });
    var desc_zeros: [36]u8 = @splat(0);
    // REFS-POSSIBLE: these 36 zero bytes are a Product{Ref, Type2}
    // descriptor-payload blob; the Ref field is present (zero-valued), so
    // the 0 salt is not provably correct.
    const desc_data: mycelium.AnyValue = .{ ._type = desc_at, .ref = .{ .cid = try rw.wo().post(std.testing.io, 0, &desc_zeros) } };

    // Positive: CRAFT(AnyType, descriptor) is accepted.
    {
        var buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        var b = mycelium.Builder.init(fba.allocator());
        defer b.deinit();
        const in = try b.input();
        const data = try b.data();
        _ = try b.craft(in, data);

        const prog = try decodeProg(a, &b);
        const infos = try a.alloc(analyze.NodeInfo, prog.len);
        try analyze.analyze(std.testing.io, a, rw, ctx, desc_data, prog, infos);
        try analyze.check(std.testing.io, a, rw, ctx, desc_data, prog, infos);
        try std.testing.expect(infos[prog.len - 1].type_ == .any_type);
    }

    // Negative: a Bit payload is not a descriptor.
    {
        var buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        var b = mycelium.Builder.init(fba.allocator());
        defer b.deinit();
        const in = try b.input();
        const zero = try b.zero();
        _ = try b.craft(in, zero);

        const prog = try decodeProg(a, &b);
        const infos = try a.alloc(analyze.NodeInfo, prog.len);
        const bit_data = try bitData(rw);
        try analyze.analyze(std.testing.io, a, rw, ctx, bit_data, prog, infos);
        try std.testing.expectError(error.CraftPayloadNotAnyValue, analyze.check(std.testing.io, a, rw, ctx, bit_data, prog, infos));
    }
}

test "Analyzer caches program analyses by (program, input)" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();

    const bit_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .bit = .{} });
    const ctx: analyze.ProgCtx = .{ .proc = .{ .in = bit_at, .out = bit_at } };

    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = mycelium.Builder.init(fba.allocator());
    defer b.deinit();
    _ = try b.input();
    _ = try b.identity(0);
    const data = try bitData(rw);
    const aprog = try b.flush(std.testing.io, rw.wo(), data);

    var analyzer = analyze.Lyzer.init(allocator);
    defer analyzer.deinit();

    // A second analysis of the same (program, input) returns the cached entry.
    const first = try analyzer.analyze(std.testing.io, rw, ctx, aprog);
    const second = try analyzer.analyze(std.testing.io, rw, ctx, aprog);
    try std.testing.expect(first == second);
    try std.testing.expectEqual(@as(usize, 2), first.nodes.len);

    var fail: analyze.CheckFail = undefined;
    const checked = try analyzer.checkReport(std.testing.io, rw, ctx, aprog, &fail);
    try std.testing.expect(checked == first);
}

test "Analyzer records calls_into and evicts callers" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();

    const bit_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .bit = .{} });

    // Program A: `\(x: Bit) Bit {x}` — the identity proc.
    var abuf: [4096]u8 = undefined;
    var afba = std.heap.FixedBufferAllocator.init(&abuf);
    var ab = mycelium.Builder.init(afba.allocator());
    defer ab.deinit();
    _ = try ab.input();
    _ = try ab.identity(0);
    const aprog = try ab.flush(std.testing.io, rw.wo(), try bitData(rw));

    // A Proc value carrying A, typed Proc[Bit, Bit].
    const PT = mycelium.Proc(mycelium.Bit, mycelium.Bit);
    const proc_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .proc = .{ .in = bit_at, .out = bit_at } });
    const proc_ref = try mycelium.post(PT, std.testing.io, rw.wo(), PT{ .prog = aprog });

    // Program B's data is Product[Proc[Bit,Bit]] holding that Proc. A
    // one-field product's bits are exactly its field's bits, so the value blob
    // is the Proc blob and the data descriptor is the product of proc_at.
    const fields = [_]mycelium.AnyType{proc_at};
    const prod_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .product = &fields });
    const b_data = mycelium.AnyValue{ .ref = .{ .cid = proc_ref.cid }, ._type = prod_at };

    var bbuf: [4096]u8 = undefined;
    var bfba = std.heap.FixedBufferAllocator.init(&bbuf);
    var bb = mycelium.Builder.init(bfba.allocator());
    defer bb.deinit();
    const d = try bb.data();
    const z = try bb.zero();
    const f = try bb.field(d, z);
    _ = try bb.identity(f);
    const bprog = try bb.flush(std.testing.io, rw.wo(), b_data);

    var analyzer = analyze.Lyzer.init(allocator);
    defer analyzer.deinit();

    const ctx_b: analyze.ProgCtx = .{ .proc = .{ .in = bit_at, .out = proc_at } };
    const b_info = try analyzer.analyze(std.testing.io, rw, ctx_b, bprog);
    // B references A, and A was analyzed (and cached) as a side effect.
    try std.testing.expectEqual(@as(usize, 1), b_info.calls_into.len);
    try std.testing.expectEqual(aprog.ref.cid, b_info.calls_into[0]);

    const a_key = analyze.ProgKey{ .prog = aprog.ref.cid, .in = bit_at.ref.cid };
    const b_key = analyze.ProgKey{ .prog = bprog.ref.cid, .in = bit_at.ref.cid };
    try std.testing.expect(analyzer.cache.contains(a_key));
    try std.testing.expect(analyzer.cache.contains(b_key));
    try std.testing.expect(analyzer.rcs.contains(aprog.ref.cid));

    // Evicting A must also evict B, which calls into it, and leave no edges.
    analyzer.evict(aprog.ref.cid);
    try std.testing.expect(!analyzer.cache.contains(a_key));
    try std.testing.expect(!analyzer.cache.contains(b_key));
    try std.testing.expectEqual(@as(usize, 0), analyzer.rcs.count());
}
