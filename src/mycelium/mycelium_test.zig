const std = @import("std");
const mycelium = @import("mycelium.zig");
const values = @import("values.zig");
const dyn = @import("dyn.zig");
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
        .{ .value = values.AnyType{ .ref = .{ .cid = 0 }, .type2 = mycelium.Type2.AnyType }, .bits = mycelium.ANY_TYPE_BITS },
        .{ .value = values.AnyValue{ .ref = .{ .cid = 0 }, ._type = .{ .ref = .{ .cid = 0 }, .type2 = mycelium.Type2.AnyValue } }, .bits = mycelium.ANY_VALUE_BITS },
        .{ .value = values.AnyLazy{ .prog = .{ .ref = .{ .cid = 0 }, .len = 0, .has_data = false }, .out = .{ .ref = .{ .cid = 0 }, .type2 = mycelium.Type2.AnyType } }, .bits = mycelium.ANY_LAZY_BITS },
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

test "AnyValue.unwrap checks the descriptor and loads the value" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const io = std.testing.io;

    const av = try mycelium.AnyValue.init(u32, io, mem.wo(), @as(u32, 0x5A5A));
    try std.testing.expectEqual(@as(u32, 0x5A5A), try av.unwrap(u32, io, mem.ro()));

    // A different descriptor is rejected rather than reinterpreted.
    try std.testing.expectError(error.AnyValueUnwrapFail, av.unwrap(u64, io, mem.ro()));

    // A Proc value made by the spore compiler records the In-only calling
    // convention in type2.data; that flag is not part of the type.
    const P = mycelium.Proc(u8, u8);
    var proc = try mycelium.AnyValue.init(P, io, mem.wo(), P{ .prog = .{ .ref = .{ .cid = 0x1234 }, .len = 0, .has_data = false } });
    proc._type.type2.data = 1;
    const got = try proc.unwrap(P, io, mem.ro());
    try std.testing.expectEqual(@as(u256, 0x1234), got.prog.ref.cid);
}

test "mtype caches the canonical type and is store-independent" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const io = std.testing.io;

    // A container kind whose descriptor carries child descriptors, posted to
    // a real store by the store-aware path.
    const T = mycelium.Product(&.{ u8, mycelium.Ref(u32) });
    const v: T = .{ .data = .{ .@"0" = 7, .@"1" = .{ .cid = 9 } } };
    const av = try mycelium.AnyValue.init(T, io, mem.wo(), v);

    // mtype() computes against a Null store (hash-only), so the cached type
    // is identical to the descriptor the real store received.
    const mt = try T.mtype();
    const at = try mt.toAnyType(io, stores.Null.wo());
    try std.testing.expectEqual(av._type.ref.cid, at.ref.cid);
    try std.testing.expectEqual(av._type.type2, at.type2);

    // A second call returns the cached type.
    try std.testing.expect(mt.eql(try T.mtype()));
}

test "AnyLazy is a first-class Any family value" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    var dst = stores.Mem.init(allocator);
    defer dst.deinit();
    const io = std.testing.io;

    // The Type2 code is the Any family code with the AnyLazy discriminator.
    try std.testing.expectEqual(mycelium.TypeCode.ANY, mycelium.Type2.AnyLazy.code);
    try std.testing.expectEqual(@as(u24, 8), mycelium.Type2.AnyLazy.data);

    const out = try mycelium.AnyType.init(mycelium.BitType, io, src.wo(), .{});
    const prog = mycelium.AnyProg{ .ref = .{ .cid = try src.wo().post(io, 0, "lazy-bytes") }, .len = 0, .has_data = false };
    const lazy = mycelium.AnyLazy{ .prog = prog, .out = out };

    // It round-trips through the store as a value.
    const ref = try mycelium.post(mycelium.AnyLazy, io, src.wo(), lazy);
    try std.testing.expectEqual(lazy, try mycelium.load(mycelium.AnyLazy, io, src.ro(), ref));

    // The descriptor decodes from the ANY code and sizes 288 + 288 bits.
    const at = try mycelium.AnyType.initDyn(io, src.wo(), .{ .any_lazy = .{} });
    var mt = try mycelium.ManagedType.init(io, allocator, src.ro(), at);
    defer mt.deinit();
    try std.testing.expectEqual(mycelium.ANY_LAZY_BITS, try mycelium.knownSize(io, allocator, src.rw(), mt.x));
    try std.testing.expect(mycelium.isConcrete(io, allocator, src.rw(), mt.x));

    // sync copies the program blob and the output descriptor's dependencies.
    try mycelium.sync(mycelium.AnyLazy, io, allocator, src.ro(), dst.wo(), lazy);
    try expectExists(dst.ro(), prog.ref.cid);
    try expectExists(dst.ro(), out.ref.cid);

    // Managed values materialize the pooled representation.
    const av = try mycelium.AnyValue.init(mycelium.AnyLazy, io, src.wo(), lazy);
    try std.testing.expectEqual(mycelium.Type2.AnyLazy, av._type.type2);
    var mv = try mycelium.ManagedValue.init(io, allocator, src.ro(), av);
    defer mv.deinit();
    try std.testing.expectEqual(lazy, mv.x.payload.any_lazy);
}

test "Type2 ANY data decodes to the Any family types" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const io = std.testing.io;

    const cases = .{
        .{ .at = try mycelium.AnyType.initDyn(io, mem.wo(), .{ .any_value = .{} }), .tag = @as(std.meta.Tag(dyn.Type), .any_value) },
        .{ .at = try mycelium.AnyType.initDyn(io, mem.wo(), .{ .any_type = .{} }), .tag = @as(std.meta.Tag(dyn.Type), .any_type) },
        .{ .at = try mycelium.AnyType.initDyn(io, mem.wo(), .{ .any_prog = .{} }), .tag = @as(std.meta.Tag(dyn.Type), .any_prog) },
        .{ .at = try mycelium.AnyType.initDyn(io, mem.wo(), .{ .any_lazy = .{} }), .tag = @as(std.meta.Tag(dyn.Type), .any_lazy) },
    };
    inline for (cases) |c| {
        var mt = try mycelium.ManagedType.init(io, allocator, mem.ro(), c.at);
        defer mt.deinit();
        try std.testing.expectEqual(c.tag, std.meta.activeTag(mt.x));
    }
    // Unknown discriminators fall back to the max size, like Opaque.
    try std.testing.expectEqual(mycelium.MAX_BITS, (mycelium.Type2{ .code = .ANY, .data = 3 }).sizeOf());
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

test "Ref(Opaque) sync checks presence and never copies" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    var dst = stores.Mem.init(allocator);
    defer dst.deinit();

    const bytes = "opaque payload";
    const cid = try src.wo().post(std.testing.io, 0, bytes);
    const ref = values.Ref(values.Opaque){ .cid = cid };

    // Absent from the destination: the typed sync path fails...
    try std.testing.expectError(error.OpaqueNotSynced, mycelium.sync(values.Ref(values.Opaque), std.testing.io, allocator, src.ro(), dst.wo(), ref));
    // ...and nothing was copied.
    var cids = [_]stores.CID{cid};
    try std.testing.expect(!try dst.ro().existsAll(std.testing.io, &cids));

    // Present in the destination: sync succeeds without copying.
    _ = try dst.wo().post(std.testing.io, 0, bytes);
    try mycelium.sync(values.Ref(values.Opaque), std.testing.io, allocator, src.ro(), dst.wo(), ref);

    // The dynamic path (dyn.syncRef, reached through an AnyValue) applies the
    // same rule: fail when absent, never materialize the opaque blob.
    const P = mycelium.Product(&.{values.Ref(values.Opaque)});
    const packed_value = P{ .data = .{ .@"0" = ref } };
    const av = try mycelium.AnyValue.init(P, std.testing.io, src.wo(), packed_value);
    var empty = stores.Mem.init(allocator);
    defer empty.deinit();
    try std.testing.expectError(error.OpaqueNotSynced, mycelium.sync(mycelium.AnyValue, std.testing.io, allocator, src.ro(), empty.wo(), av));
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
    const entries_list = try values.List(MEntry).initPacked(std.testing.io, std.testing.allocator, src.wo(), &entries);

    // A prog whose data (the AnyValue at the head of the prog blob) carries
    // dependencies, plus the Lazy/Proc wrappers and an AnyValue-wrapped Proc
    // (the shape spore's ApplyTask.main takes), which route through the
    // dynamic .proc payload path.
    const prog_data = try mycelium.AnyValue.init(P, std.testing.io, src.wo(), P{ .data = .{ .@"0" = 1, .@"1" = mycelium.Ref(u32){ .cid = ref_pointee.cid } } });
    const prog = try mycelium.AnyProg.init(std.testing.allocator, std.testing.io, src.wo(), prog_data, &.{});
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
    try std.testing.expect(try ro.existsAll(std.testing.io, &cids));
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
    const prog = try mycelium.AnyProg.init(std.testing.allocator, std.testing.io, src.wo(), data, &.{});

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
    const list = try values.List(u13).initPacked(std.testing.io, std.testing.allocator, wo, &elems);

    const A = values.Array(u13, 3);
    const arr: A = .{ .slots = @as(u39, elems[0]) | (@as(u39, elems[1]) << 13) | (@as(u39, elems[2]) << 26) };
    const arr_ref = try values.post(A, std.testing.io, wo, arr);

    try std.testing.expectEqual(arr_ref.cid, list.ref.cid);
    try std.testing.expectEqual(@as(u32, elems.len), list.len);
}

test "List.init posts byte-aligned elements as their concatenated bytes" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const wo = mem.wo();

    // u32 is byte-aligned, so this exercises the direct copy path and must
    // produce the same blob as the Array bit layout.
    const elems = [_]u32{ 0x01020304, 0xAABBCCDD, 0x00FF00FF };
    const list = try values.List(u32).init(std.testing.io, wo, &elems);

    const A = values.Array(u32, 3);
    const arr: A = .{ .slots = @as(u96, elems[0]) | (@as(u96, elems[1]) << 32) | (@as(u96, elems[2]) << 64) };
    const arr_ref = try values.post(A, std.testing.io, wo, arr);

    try std.testing.expectEqual(arr_ref.cid, list.ref.cid);
    try std.testing.expectEqual(@as(u32, elems.len), list.len);
}

test "List.init posts a byte slice as its raw bytes" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const wo = mem.wo();

    // u8 is byte-aligned and gap-free, so init posts the slice itself: the
    // blob is exactly the bytes, keyed with the (ref-free) Run salt of 0.
    const bytes = "hello, mycelium";
    const list = try values.List(u8).init(std.testing.io, wo, bytes);
    const raw = try wo.post(std.testing.io, 0, bytes);
    try std.testing.expectEqual(raw, list.ref.cid);
    try std.testing.expectEqual(@as(u32, bytes.len), list.len);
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
    const prog = try a.alloc(mycelium.I, b.len());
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

/// typeBoxData posts `at` as an AnyType value and returns program data typed
/// AnyType, so a `data()` node is a statically-resolvable type descriptor (the
/// type operand form CAST/PROC/ANY*_UNWRAP require).
fn typeBoxData(rw: stores.RW, at: mycelium.AnyType) !mycelium.AnyValue {
    var boxed = at;
    const cid = try rw.wo().post(std.testing.io, 0, mycelium.asBytes(mycelium.AnyType, &boxed));
    const box_ty = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .any_type = .{} });
    return .{ .ref = .{ .cid = cid }, ._type = box_ty };
}

/// runCastCheck builds and checks `\(x: in_at) out_at { CAST(out_at, x) }`,
/// where the target descriptor rides in the program data.
fn runCastCheck(rw: stores.RW, a: std.mem.Allocator, in_at: mycelium.AnyType, out_at: mycelium.AnyType) !void {
    const ctx: analyze.ProgCtx = .{ .proc = .{ .in = in_at, .out = out_at } };
    const data = try typeBoxData(rw, out_at);

    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = mycelium.Builder.init(fba.allocator());
    defer b.deinit();
    const ty = try b.data();
    const v = try b.input();
    _ = try b.cast(ty, v);

    const prog = try decodeProg(a, &b);
    const infos = try a.alloc(analyze.NodeInfo, prog.len);
    try analyze.analyze(std.testing.io, a, rw, ctx, data, prog, infos);
    try analyze.check(std.testing.io, a, rw, ctx, data, prog, infos);
}

/// runCastDynCheck is runCastCheck for CAST_DYN.
fn runCastDynCheck(rw: stores.RW, a: std.mem.Allocator, in_at: mycelium.AnyType, out_at: mycelium.AnyType) !void {
    const ctx: analyze.ProgCtx = .{ .proc = .{ .in = in_at, .out = out_at } };
    const data = try typeBoxData(rw, out_at);

    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = mycelium.Builder.init(fba.allocator());
    defer b.deinit();
    const ty = try b.data();
    const v = try b.input();
    _ = try b.castDyn(ty, v);

    const prog = try decodeProg(a, &b);
    const infos = try a.alloc(analyze.NodeInfo, prog.len);
    try analyze.analyze(std.testing.io, a, rw, ctx, data, prog, infos);
    try analyze.check(std.testing.io, a, rw, ctx, data, prog, infos);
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

test "MAP_ENTER/MAP_EXIT track a map context and type the exit array" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const u8_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 8 } });
    const u16_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 16 } });
    const in_arr = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = u8_at, .len = 3 } });
    const out_arr = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = u16_at, .len = 3 } });

    // \(xs: Array[u8, 3]) Array[u16, 3] { MAP_EXIT(x ++ 1) } with x from
    // MAP_ENTER(xs). The concat consumes the element, so it is in the scope.
    var bbuf: [4096]u8 = undefined;
    var bfba = std.heap.FixedBufferAllocator.init(&bbuf);
    var b = mycelium.Builder.init(bfba.allocator());
    defer b.deinit();
    const arr = try b.input(); // 0
    const elem = try b.mapEnter(arr); // 1
    const widened = try b.concat(elem, try b.bitArray(8, 1)); // 2 literal, 3 concat
    _ = try b.mapExit(widened); // 4

    const prog = try decodeProg(a, &b);
    const ctx: analyze.ProgCtx = .{ .proc = .{ .in = in_arr, .out = out_arr } };
    const data = try bitData(rw);
    const infos = try a.alloc(analyze.NodeInfo, prog.len);
    try analyze.analyze(std.testing.io, a, rw, ctx, data, prog, infos);
    try analyze.check(std.testing.io, a, rw, ctx, data, prog, infos);

    // MAP_ENTER's context is itself; the body inherits it; the exit is
    // outside the scope it closes.
    try std.testing.expectEqual(@as(?u32, null), infos[0].map);
    try std.testing.expectEqual(@as(?u32, 1), infos[1].map);
    try std.testing.expectEqual(@as(?u32, null), infos[2].map);
    try std.testing.expectEqual(@as(?u32, 1), infos[3].map);
    try std.testing.expectEqual(@as(?u32, null), infos[4].map);
    const want: mycelium.DynType = .{ .array = .{ .elem = u16_at, .len = 3 } };
    try std.testing.expect(want.eql(infos[4].type_));

    // MAP_ENTER only accepts Arrays.
    const bit_ctx: analyze.ProgCtx = .{ .proc = .{ .in = bit_at, .out = bit_at } };
    const bit_infos = try a.alloc(analyze.NodeInfo, prog.len);
    try std.testing.expectError(
        error.MapNonArray,
        analyze.analyze(std.testing.io, a, rw, bit_ctx, data, prog, bit_infos),
    );

    // A MAP_EXIT whose operand is not in a map scope has no results to
    // aggregate.
    var ebuf: [4096]u8 = undefined;
    var efba = std.heap.FixedBufferAllocator.init(&ebuf);
    var eb = mycelium.Builder.init(efba.allocator());
    defer eb.deinit();
    _ = try eb.mapExit(try eb.bitArray(8, 1));
    const eprog = try decodeProg(a, &eb);
    const ectx: analyze.ProgCtx = .{ .proc = .{ .in = bit_at, .out = bit_at } };
    const einfos = try a.alloc(analyze.NodeInfo, eprog.len);
    try std.testing.expectError(
        error.MapExitWithoutEnter,
        analyze.analyze(std.testing.io, a, rw, ectx, data, eprog, einfos),
    );

    // The result must not be a value computed inside a map scope: the last
    // node's context must be null.
    var rbuf: [4096]u8 = undefined;
    var rfba = std.heap.FixedBufferAllocator.init(&rbuf);
    var rb = mycelium.Builder.init(rfba.allocator());
    defer rb.deinit();
    const rarr = try rb.input();
    const relem = try rb.mapEnter(rarr);
    _ = try rb.identity(relem);
    const rprog = try decodeProg(a, &rb);
    const rctx: analyze.ProgCtx = .{ .proc = .{ .in = in_arr, .out = u8_at } };
    const rinfos = try a.alloc(analyze.NodeInfo, rprog.len);
    try analyze.analyze(std.testing.io, a, rw, rctx, data, rprog, rinfos);
    try std.testing.expectError(
        error.ResultInMap,
        analyze.check(std.testing.io, a, rw, rctx, data, rprog, rinfos),
    );

    // Two scopes over the same value are siblings, so a node cannot consume
    // an element from both.
    var mbuf: [4096]u8 = undefined;
    var mfba = std.heap.FixedBufferAllocator.init(&mbuf);
    var mb = mycelium.Builder.init(mfba.allocator());
    defer mb.deinit();
    const marr = try mb.input();
    const m1 = try mb.mapEnter(marr);
    const m2 = try mb.mapEnter(marr);
    _ = try mb.concat(m1, m2);
    const mprog = try decodeProg(a, &mb);
    const mctx: analyze.ProgCtx = .{ .proc = .{ .in = in_arr, .out = out_arr } };
    const minfos = try a.alloc(analyze.NodeInfo, mprog.len);
    try std.testing.expectError(
        error.MapContextMismatch,
        analyze.analyze(std.testing.io, a, rw, mctx, data, mprog, minfos),
    );

    // An effectful value from outside a scope cannot be recomputed once per
    // element inside it.
    const PortIn = mycelium.Product(&.{mycelium.Port(u8, u8)});
    const port_in: PortIn = .{ .data = .{ .@"0" = .{ .token = 0x1234 } } };
    const port_data = try mycelium.AnyValue.init(PortIn, std.testing.io, rw.wo(), port_in);
    var fbuf: [4096]u8 = undefined;
    var ffba = std.heap.FixedBufferAllocator.init(&fbuf);
    var fb = mycelium.Builder.init(ffba.allocator());
    defer fb.deinit();
    fb.setData(port_data);
    const port = try fb.field(try fb.data(), try fb.sizeConst(0));
    const asked = try fb.ask(port, try fb.bitArray(8, 0x11));
    const farr = try fb.input();
    const felem = try fb.mapEnter(farr);
    _ = try fb.mapExit(try fb.concat(asked, felem));
    const fprog = try decodeProg(a, &fb);
    const fctx: analyze.ProgCtx = .{ .proc = .{ .in = in_arr, .out = out_arr } };
    const finfos = try a.alloc(analyze.NodeInfo, fprog.len);
    try analyze.analyze(std.testing.io, a, rw, fctx, port_data, fprog, finfos);
    try std.testing.expectError(
        error.MapContextEffect,
        analyze.check(std.testing.io, a, rw, fctx, port_data, fprog, finfos),
    );
}

test "check rejects CAST into an AnyValue target" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The target type operand is a descriptor for the AnyValue erasure.
    // AnyValue cells are assembled by MAKE_ANYVALUE, so a CAST into one is
    // rejected. The source is a same-width bit string, so the size test
    // passes and the target restriction is what rejects the cast.
    const av_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .any_value = .{} });
    const bit_at = try bitAnyType(rw);
    const src_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = mycelium.ANY_VALUE_BITS } });
    const ctx: analyze.ProgCtx = .{ .proc = .{ .in = src_at, .out = av_at } };

    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = mycelium.Builder.init(fba.allocator());
    defer b.deinit();
    const v = try b.input();
    const ty = try b.data();
    _ = try b.cast(ty, v);

    const prog = try decodeProg(a, &b);
    const infos = try a.alloc(analyze.NodeInfo, prog.len);
    const data = try typeBoxData(rw, av_at);
    try analyze.analyze(std.testing.io, a, rw, ctx, data, prog, infos);
    try std.testing.expectError(error.CastAnyValue, analyze.check(std.testing.io, a, rw, ctx, data, prog, infos));
}

test "check rejects CAST into an AnyType target" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The target type operand is a descriptor for the AnyType erasure. AnyType
    // boxes are assembled by MAKE_ANYTYPE, so a CAST into one is rejected. The
    // source is a same-width bit string, so the size test passes.
    const at_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .any_type = .{} });
    const bit_at = try bitAnyType(rw);
    const src_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = mycelium.ANY_TYPE_BITS } });
    const ctx: analyze.ProgCtx = .{ .proc = .{ .in = src_at, .out = at_at } };

    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = mycelium.Builder.init(fba.allocator());
    defer b.deinit();
    const v = try b.input();
    const ty = try b.data();
    _ = try b.cast(ty, v);

    const prog = try decodeProg(a, &b);
    const infos = try a.alloc(analyze.NodeInfo, prog.len);
    const data = try typeBoxData(rw, at_at);
    try analyze.analyze(std.testing.io, a, rw, ctx, data, prog, infos);
    try std.testing.expectError(error.CastAnyType, analyze.check(std.testing.io, a, rw, ctx, data, prog, infos));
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
    b.setData(try bitData(rw));
    const aprog = try b.flush(std.testing.io, rw.wo());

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
    ab.setData(try bitData(rw));
    const aprog = try ab.flush(std.testing.io, rw.wo());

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
    bb.setData(b_data);
    const bprog = try bb.flush(std.testing.io, rw.wo());

    var analyzer = analyze.Lyzer.init(allocator);
    defer analyzer.deinit();

    const ctx_b: analyze.ProgCtx = .{ .proc = .{ .in = bit_at, .out = proc_at } };
    const b_info = try analyzer.analyze(std.testing.io, rw, ctx_b, bprog);
    // B references A, and A was analyzed (and cached) as a side effect.
    try std.testing.expectEqual(@as(usize, 1), b_info.calls_into.len);
    try std.testing.expectEqual(aprog.ref.cid, b_info.calls_into[0]);

    const a_key = analyze.ProgKey{ .prog = aprog.ref.cid, .in = bit_at.ref.cid, .out = bit_at.ref.cid };
    const b_key = analyze.ProgKey{ .prog = bprog.ref.cid, .in = bit_at.ref.cid, .out = proc_at.ref.cid };
    try std.testing.expect(analyzer.cache.contains(a_key));
    try std.testing.expect(analyzer.cache.contains(b_key));
    try std.testing.expect(analyzer.rcs.contains(aprog.ref.cid));

    // Evicting A must also evict B, which calls into it, and leave no edges.
    analyzer.evict(aprog.ref.cid);
    try std.testing.expect(!analyzer.cache.contains(a_key));
    try std.testing.expect(!analyzer.cache.contains(b_key));
    try std.testing.expectEqual(@as(usize, 0), analyzer.rcs.count());
}

test "Run type descriptor round-trips and has no value size" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    var dst = stores.Mem.init(allocator);
    defer dst.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const u32_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 32 } });
    const run_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .run = .{ .elem = u32_at } });

    // The descriptor is tagged as a Run and loads back to a dyn.Type.run.
    try std.testing.expectEqual(mycelium.TypeCode.RUN, run_at.type2.code);
    var mt = try mycelium.ManagedType.init(std.testing.io, a, rw.ro(), run_at);
    defer mt.deinit();
    try std.testing.expect(mt.x == .run);
    try std.testing.expectEqual(u32_at.ref.cid, mt.x.run.elem.ref.cid);

    // Those elem descriptors are for u32 (Array[Bit, 32]).
    try std.testing.expectEqual(mycelium.TypeCode.ARRAY, mt.x.run.elem.type2.code);

    // A Run value has no known size and is not concrete.
    try std.testing.expectError(error.UnknownSize, mycelium.knownSize(std.testing.io, a, rw, mt.x));
    try std.testing.expectError(error.UnknownSize, mt.x.sizeOf(std.testing.io, a, rw.ro()));
    try std.testing.expect(!mycelium.isConcrete(std.testing.io, a, rw, mt.x));

    // The types.Run *descriptor* is a normal value: concrete, with the
    // descriptor's own known size.
    const t2run: mycelium.DynType = .{ .type2 = mycelium.Type2.Run };
    try std.testing.expect(mycelium.isConcrete(std.testing.io, a, rw, t2run));
    try std.testing.expectEqual(mycelium.RUN_TYPE_BITS, try mycelium.knownSize(std.testing.io, a, rw, t2run));

    // Syncing the descriptor copies its blob (and its elem) to dst.
    try run_at.sync(std.testing.io, allocator, rw.ro(), dst.wo());
    try expectExists(dst.ro(), run_at.ref.cid);
    try expectExists(dst.ro(), u32_at.ref.cid);
}

test "values.Run syncs each item" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    var dst = stores.Mem.init(allocator);
    defer dst.deinit();

    const r0 = try values.post(u32, std.testing.io, src.wo(), 7);
    const r1 = try values.post(u32, std.testing.io, src.wo(), 8);
    const items = [_]values.Ref(u32){ r0, r1 };
    const run = values.Run(values.Ref(u32)){ .items = &items };

    try mycelium.sync(values.Run(values.Ref(u32)), std.testing.io, allocator, src.ro(), dst.wo(), run);
    try expectExists(dst.ro(), r0.cid);
    try expectExists(dst.ro(), r1.cid);
}

test "List.loadRun recovers packed elements bit-correctly" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // u13 is not byte-aligned, so this exercises bit unpacking.
    const elems = [_]u13{ 0x1FFF, 0x02, 0x1555 };
    const list = try values.List(u13).initPacked(std.testing.io, std.testing.allocator, rw.wo(), &elems);
    const run = try list.loadRun(std.testing.io, a, rw.ro());
    try std.testing.expectEqual(elems.len, run.items.len);
    for (elems, run.items) |want, got| try std.testing.expectEqual(want, got);

    // An element type carrying Refs must round-trip too.
    const refs = [_]values.Ref(u32){ .{ .cid = 1 }, .{ .cid = 2 } };
    const rlist = try values.List(values.Ref(u32)).init(std.testing.io, rw.wo(), &refs);
    const rrun = try rlist.loadRun(std.testing.io, a, rw.ro());
    for (refs, rrun.items) |want, got| try std.testing.expectEqual(want, got);
}

test "analyzer rejects a value of type Run" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const u32_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 32 } });
    const run_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .run = .{ .elem = u32_at } });
    const ref_run_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = run_at } });

    // `\(x: Ref[Run[u32]]) Run[u32] { x! }`: LOAD on a Ref(Run) yields a Run
    // value, which the analyzer must reject even though the descriptors
    // themselves are passed around freely.
    const ctx: analyze.ProgCtx = .{ .proc = .{ .in = ref_run_at, .out = run_at } };

    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = mycelium.Builder.init(fba.allocator());
    defer b.deinit();
    const inp = try b.input();
    _ = try b.loadRef(inp);

    const prog = try decodeProg(a, &b);
    const infos = try a.alloc(analyze.NodeInfo, prog.len);
    const data = try bitData(rw);
    try analyze.analyze(std.testing.io, a, rw, ctx, data, prog, infos);

    // The LOAD node is typed Run; check reports it as RunValue.
    try std.testing.expect(infos[infos.len - 1].type_ == .run);
    try std.testing.expectError(error.RunValue, analyze.check(std.testing.io, a, rw, ctx, data, prog, infos));

    var fail: analyze.CheckFail = undefined;
    try std.testing.expectError(error.RunValue, analyze.reportCheck(std.testing.io, a, rw, ctx, data, prog, infos, &fail));
    try std.testing.expectEqual(error.RunValue, fail.err);
    try std.testing.expectEqual(@as(u32, @intCast(infos.len - 1)), fail.node);
}

test "POST_RUN types as Ref[Run[T]]" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const run_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .run = .{ .elem = bit_at } });
    const ref_run_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = run_at } });
    const ctx: analyze.ProgCtx = .{ .proc = .{ .in = bit_at, .out = ref_run_at } };

    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = mycelium.Builder.init(fba.allocator());
    defer b.deinit();
    const arr = try b.bitArray(8, 0xFF);
    _ = try b.postRun(arr);

    const prog = try decodeProg(a, &b);
    const infos = try a.alloc(analyze.NodeInfo, prog.len);
    const data = try bitData(rw);
    try analyze.analyze(std.testing.io, a, rw, ctx, data, prog, infos);
    try analyze.check(std.testing.io, a, rw, ctx, data, prog, infos);

    // The result is a Ref whose pointee is the Run descriptor for Bit.
    const got = infos[infos.len - 1].type_;
    try std.testing.expect(got == .ref);
    try std.testing.expectEqual(mycelium.TypeCode.RUN, got.ref.elem.type2.code);
    try std.testing.expectEqual(run_at.ref.cid, got.ref.elem.ref.cid);
}

test "check rejects casting a List from a Ref[Array] backing" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const list_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .list = .{ .elem = bit_at } });

    // The value being cast is typed Product[Ref[Array[Bit, 8]], B32]: a
    // list whose backing ref keeps its Array shape. The target List[Bit]'s
    // Ref points at Run[Bit], so the refs are not cast-compatible.
    const Byte = mycelium.Array(mycelium.Bit, 8);
    const B32 = mycelium.Array(mycelium.Bit, 32);
    const Bad = mycelium.Product(&.{ mycelium.Ref(Byte), B32 });
    const bad_at = (try mycelium.AnyValue.init(Bad, std.testing.io, rw.wo(), Bad{ .data = .{ .@"0" = .{ .cid = 0 }, .@"1" = 0 } }))._type;
    try std.testing.expectError(error.CastRefMismatch, runCastCheck(rw, a, bad_at, list_at));
}

test "check accepts casting a List from a Ref[Run] backing" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const list_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .list = .{ .elem = bit_at } });

    // The value being cast is typed Product[Ref[Run[Bit]], B32]: the
    // canonical list shape, whose Ref matches the List's Ref[Run[Bit]].
    const B32 = mycelium.Array(mycelium.Bit, 32);
    const Good = mycelium.Product(&.{ mycelium.Ref(mycelium.Run(mycelium.Bit)), B32 });
    const good_at = (try mycelium.AnyValue.init(Good, std.testing.io, rw.wo(), Good{ .data = .{ .@"0" = .{ .cid = 0 }, .@"1" = 0 } }))._type;
    try runCastCheck(rw, a, good_at, list_at);
    // The reverse direction is the same cast-compatibility rule.
    try runCastCheck(rw, a, list_at, good_at);
}

test "CAST accepts same-width ref-free retypes" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const b4_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 4 } });
    const b8_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 8 } });
    const fields = [_]mycelium.AnyType{ b4_at, b4_at };
    const prod_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .product = &fields });

    // Array[Bit,8] <-> Product[Array[Bit,4], Array[Bit,4]]: no Refs, so the
    // bits may be repacked arbitrarily at equal width.
    try runCastCheck(rw, a, b8_at, prod_at);
    try runCastCheck(rw, a, prod_at, b8_at);
}

test "CAST accepts re-containerizing a Ref" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const b32_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 32 } });
    const ref_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = b32_at } });
    const arr_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = ref_at, .len = 1 } });
    const fields = [_]mycelium.AnyType{ref_at};
    const prod_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .product = &fields });

    // Array[Ref[u32], 1] <-> Product[Ref[u32]]: the Ref keeps its offset and
    // its element type, so no Ref was recast.
    try runCastCheck(rw, a, arr_at, prod_at);
    try runCastCheck(rw, a, prod_at, arr_at);
}

test "CAST rejects a Ref whose pointee changed" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const b16_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 16 } });
    const b32_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 32 } });
    const ref16_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = b16_at } });
    const ref32_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = b32_at } });

    // Ref[u32] -> Ref[u16]: the pointee's size changed.
    try std.testing.expectError(error.CastRefMismatch, runCastCheck(rw, a, ref32_at, ref16_at));
}

test "CAST treats Opaque as a one-way ref element" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const b32_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 32 } });
    const opaque_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .opaque_ = .{} });
    const ref32_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = b32_at } });
    const ref_opaque_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = opaque_at } });

    // Ref[T] -> Ref[Opaque] is the Opaque exception; Opaque never goes back
    // to a concrete pointee.
    try runCastCheck(rw, a, ref32_at, ref_opaque_at);
    try runCastCheck(rw, a, ref_opaque_at, ref_opaque_at);
    try std.testing.expectError(error.CastRefMismatch, runCastCheck(rw, a, ref_opaque_at, ref32_at));
}

test "CAST decomposes an AnyValue into Ref[Opaque] and AnyType" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const opaque_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .opaque_ = .{} });
    const ref_opaque_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = opaque_at } });
    const any_type_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .any_type = .{} });
    const av_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .any_value = .{} });
    const fields = [_]mycelium.AnyType{ ref_opaque_at, any_type_at };
    const prod_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .product = &fields });

    // AnyValue is Ref[Opaque] ++ AnyType, so its parts can be inspected.
    try runCastCheck(rw, a, av_at, prod_at);
    // A Ref[Bit] where Opaque is required is not accepted: "not from Opaque".
    const bit_at = try bitAnyType(rw);
    const ref_bit_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = bit_at } });
    const bad_fields = [_]mycelium.AnyType{ ref_bit_at, any_type_at };
    const bad_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .product = &bad_fields });
    try std.testing.expectError(error.CastRefMismatch, runCastCheck(rw, a, av_at, bad_at));
}

test "CAST rejects refs that move or vanish" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const b8_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 8 } });
    const b32_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 32 } });
    const ref_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = b32_at } });
    // Product[Ref[u32], u8] is 264 bits: a Ref followed by a byte.
    const fields = [_]mycelium.AnyType{ ref_at, b8_at };
    const src_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .product = &fields });
    // The same two pieces, swapped: the Ref moved from bit 0 to bit 8.
    const swapped_fields = [_]mycelium.AnyType{ b8_at, ref_at };
    const moved_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .product = &swapped_fields });
    try std.testing.expectError(error.CastRefMismatch, runCastCheck(rw, a, src_at, moved_at));

    // The Ref dissolved into plain bits at the same width.
    const bits264_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 264 } });
    try std.testing.expectError(error.CastRefMismatch, runCastCheck(rw, a, src_at, bits264_at));
    // And the reverse: a Ref cannot be conjured out of bits.
    try std.testing.expectError(error.CastRefMismatch, runCastCheck(rw, a, bits264_at, src_at));
}

test "CAST rejects a size mismatch" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const b16_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 16 } });
    try std.testing.expectError(error.CastSizeMismatch, runCastCheck(rw, a, bit_at, b16_at));
}

test "CAST_DYN accepts Ref[Opaque] -> Ref[u32] where CAST rejects it" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const b32_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 32 } });
    const opaque_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .opaque_ = .{} });
    const ref32_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = b32_at } });
    const ref_opaque_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = opaque_at } });

    // Static CAST rejects the concrete pointee behind Opaque; CAST_DYN
    // leaves it to the runtime check.
    try std.testing.expectError(error.CastRefMismatch, runCastCheck(rw, a, ref_opaque_at, ref32_at));
    try runCastDynCheck(rw, a, ref_opaque_at, ref32_at);
}

test "CAST_DYN accepts refs that move, unlike CAST" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const b8_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 8 } });
    const b32_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 32 } });
    const ref_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .ref = .{ .elem = b32_at } });
    const fields = [_]mycelium.AnyType{ ref_at, b8_at };
    const src_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .product = &fields });
    const swapped_fields = [_]mycelium.AnyType{ b8_at, ref_at };
    const moved_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .product = &swapped_fields });

    try std.testing.expectError(error.CastRefMismatch, runCastCheck(rw, a, src_at, moved_at));
    try runCastDynCheck(rw, a, src_at, moved_at);
}

test "CAST_DYN rejects a size mismatch" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bit_at = try bitAnyType(rw);
    const b16_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .array = .{ .elem = bit_at, .len = 16 } });
    try std.testing.expectError(error.CastSizeMismatch, runCastDynCheck(rw, a, bit_at, b16_at));
}

test "CAST_DYN accepts AnyValue and AnyType targets" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const av_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .any_value = .{} });
    const any_type_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .any_type = .{} });

    // Static CAST refuses to forge these self-describing cells...
    try std.testing.expectError(error.CastAnyValue, runCastCheck(rw, a, av_at, av_at));
    try std.testing.expectError(error.CastAnyType, runCastCheck(rw, a, any_type_at, any_type_at));
    // ...CAST_DYN leaves it to the runtime check.
    try runCastDynCheck(rw, a, av_at, av_at);
    try runCastDynCheck(rw, a, any_type_at, any_type_at);
}

test "analyzer rejects a value-exemplar type operand" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A List-typed value used as CAST's type operand is a value exemplar, not
    // a type descriptor; the analyzer must reject it.
    const bit_at = try bitAnyType(rw);
    const list_at = try mycelium.AnyType.initDyn(std.testing.io, rw.wo(), .{ .list = .{ .elem = bit_at } });
    const ctx: analyze.ProgCtx = .{ .proc = .{ .in = list_at, .out = list_at } };

    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var b = mycelium.Builder.init(fba.allocator());
    defer b.deinit();
    const ty = try b.input();
    const v = try b.data();
    _ = try b.cast(ty, v);

    const prog = try decodeProg(a, &b);
    const infos = try a.alloc(analyze.NodeInfo, prog.len);
    const data = try bitData(rw);
    try std.testing.expectError(error.TypeNotStatic, analyze.analyze(std.testing.io, a, rw, ctx, data, prog, infos));
}

test "Sum.field returns each case's payload" {
    const S = mycelium.Sum(&.{ u8, u32, mycelium.List(u8) });
    try std.testing.expectEqual(@as(u8, 7), S.init(u8, 0, 7).field(0));
    try std.testing.expectEqual(@as(u32, 0x12345678), S.init(u32, 1, 0x12345678).field(1));
    const l = S.init(mycelium.List(u8), 2, mycelium.List(u8){ .ref = .{ .cid = 0 }, .len = 3 });
    try std.testing.expectEqual(@as(u32, 3), l.field(2).len);

    // A zero-width case has no payload bits to recover.
    const U = mycelium.Sum(&.{ mycelium.Unit, u32 });
    try std.testing.expectEqual(@as(u32, 9), U.init(u32, 1, 9).field(1));
    _ = U.init(mycelium.Unit, 0, mycelium.Unit{ .data = .{} }).field(0);
}

/// CorruptRO is a read-only store view that flips the first byte of the blob
/// named by `target`, simulating a store that returns bytes that do not hash
/// to the CID they are addressed by.
const CorruptRO = struct {
    inner: stores.RO,
    target: stores.CID,

    fn get(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        const n = try self.inner.get(io, cid, buf);
        if (cid == self.target and buf.len > 0) buf[0] ^= 0xff;
        return n;
    }

    fn exists(ptr: *anyopaque, io: std.Io, cids: []const stores.CID, dst: *stores.BitSet) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        for (cids, 0..) |cid, i| {
            const one = [_]stores.CID{cid};
            dst.setValue(i, try self.inner.existsAll(io, &one));
        }
    }

    fn ro(self: *@This()) stores.RO {
        return .{ .ptr = self, .getFn = get, .hashFn = stores.hash, .existsFn = exists };
    }
};

test "check accepts valid reference closures" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    const io = std.testing.io;

    const pointee = try values.post(u32, io, src.wo(), 42);
    const elems = [_]u32{ 1, 2, 3 };
    const list = try mycelium.List(u32).init(io, src.wo(), &elems);
    const S = mycelium.Sum(&.{ u8, mycelium.Ref(u32) });
    const P = mycelium.Product(&.{ u8, mycelium.Ref(u32) });
    const u32_av = try mycelium.AnyValue.init(u32, io, src.wo(), 0);
    const ref_at = try mycelium.AnyType.init(mycelium.RefType, io, src.wo(), mycelium.RefType{ .elem = u32_av._type });
    const any_value = try mycelium.AnyValue.init(P, io, src.wo(), P{ .data = .{ .@"0" = 1, .@"1" = mycelium.Ref(u32){ .cid = pointee.cid } } });

    const cases = .{
        .{ .value = mycelium.Ref(u32){ .cid = pointee.cid } },
        .{ .value = list },
        .{ .value = S.init(mycelium.Ref(u32), 1, mycelium.Ref(u32){ .cid = pointee.cid }) },
        .{ .value = P{ .data = .{ .@"0" = 1, .@"1" = mycelium.Ref(u32){ .cid = pointee.cid } } } },
        .{ .value = ref_at },
        .{ .value = any_value },
    };
    inline for (cases) |c| {
        try mycelium.check(@TypeOf(c.value), io, allocator, src.ro(), c.value);
    }
}

test "check rejects a tampered pointee blob" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    const io = std.testing.io;

    const pointee = try values.post(u32, io, src.wo(), 42);
    const ref = mycelium.Ref(u32){ .cid = pointee.cid };
    var corrupt = CorruptRO{ .inner = src.ro(), .target = pointee.cid };
    try std.testing.expectError(error.CheckCIDMismatch, mycelium.check(mycelium.Ref(u32), io, allocator, corrupt.ro(), ref));
}

test "check rejects a missing pointee" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    const io = std.testing.io;

    const missing = mycelium.Ref(u32){ .cid = stores.hash(0, "not-here") };
    try std.testing.expectError(error.BlobNotFound, mycelium.check(mycelium.Ref(u32), io, allocator, src.ro(), missing));
}

test "check rejects a tampered list run blob" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    const io = std.testing.io;

    const elems = [_]u32{ 1, 2, 3 };
    const list = try mycelium.List(u32).init(io, src.wo(), &elems);
    var corrupt = CorruptRO{ .inner = src.ro(), .target = list.ref.cid };
    try std.testing.expectError(error.CheckCIDMismatch, mycelium.check(mycelium.List(u32), io, allocator, corrupt.ro(), list));
}

test "check rejects an out-of-range sum tag" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    const io = std.testing.io;

    const S = mycelium.Sum(&.{ u8, u8, u8 });
    const v = S.init(u8, 3, 0);
    try std.testing.expectEqual(@as(u2, 3), v.tag);
    try std.testing.expectError(error.InvalidSumTag, mycelium.check(S, io, allocator, src.ro(), v));
}

test "check traverses AnyValue into its pointee" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    const io = std.testing.io;

    const pointee = try values.post(u32, io, src.wo(), 42);
    const P = mycelium.Product(&.{mycelium.Ref(u32)});
    const av = try mycelium.AnyValue.init(P, io, src.wo(), P{ .data = .{ .@"0" = mycelium.Ref(u32){ .cid = pointee.cid } } });
    try mycelium.check(mycelium.AnyValue, io, allocator, src.ro(), av);

    var corrupt = CorruptRO{ .inner = src.ro(), .target = pointee.cid };
    try std.testing.expectError(error.CheckCIDMismatch, mycelium.check(mycelium.AnyValue, io, allocator, corrupt.ro(), av));
}

test "check requires an opaque blob to be present" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    const io = std.testing.io;

    const cid = try src.wo().post(io, 0, "opaque payload");
    const present = values.Ref(values.Opaque){ .cid = cid };
    try mycelium.check(values.Ref(values.Opaque), io, allocator, src.ro(), present);

    const missing = values.Ref(values.Opaque){ .cid = stores.hash(0, "nope") };
    try std.testing.expectError(error.RefMissing, mycelium.check(values.Ref(values.Opaque), io, allocator, src.ro(), missing));
}

fn testSetBit(buf: []u8, off: usize, value: bool) void {
    const mask: u8 = @as(u8, 1) << @intCast(off % 8);
    if (value) buf[off / 8] |= mask else buf[off / 8] &= ~mask;
}

fn testWriteBits(buf: []u8, off: usize, src: []const u8, nbits: usize) void {
    var i: usize = 0;
    while (i < nbits) : (i += 1) {
        const b = (src[i / 8] >> @intCast(i % 8)) & 1;
        testSetBit(buf, off + i, b == 1);
    }
}

test "Tree: descriptor, size, refs, value check/sync/print" {
    const allocator = std.testing.allocator;
    var src = stores.Mem.init(allocator);
    defer src.deinit();
    var dst = stores.Mem.init(allocator);
    defer dst.deinit();
    const io = std.testing.io;
    const rw = src.rw();
    const wo = rw.wo();
    const ro = rw.ro();

    const bit_at = try mycelium.AnyType.initDyn(io, wo, .{ .bit = .{} });
    const self_at = mycelium.Self();
    const ref_at = try mycelium.AnyType.initDyn(io, wo, .{ .ref = .{ .elem = self_at } });
    const pair_fields = [_]mycelium.AnyType{ bit_at, ref_at };
    const pair_at = try mycelium.AnyType.initDyn(io, wo, .{ .product = &pair_fields });
    const unit_at = try mycelium.AnyType.initDyn(io, wo, .{ .product = &.{} });
    const sum_fields = [_]mycelium.AnyType{ unit_at, pair_at };
    const sum_at = try mycelium.AnyType.initDyn(io, wo, .{ .sum = &sum_fields });
    const tree_at = try mycelium.AnyType.initDyn(io, wo, .{ .tree = .{ .node = sum_at } });

    // Descriptor check traverses the Tree node and treats Self as a binder.
    try tree_at.check(io, allocator, ro);

    var mt = try dyn.ManType.init(io, allocator, ro, tree_at);
    defer mt.deinit();
    try std.testing.expect(mt.x == .tree);
    try std.testing.expectEqual(@as(mycelium.Size, 258), try mt.x.sizeOf(io, allocator, ro));
    try std.testing.expect(try mt.x.containsRefs(io, allocator, ro));

    // Inner value: Sum case 0 (Unit), all zero bits.
    const inner_bytes = try allocator.alloc(u8, (258 + 7) / 8);
    defer allocator.free(inner_bytes);
    @memset(inner_bytes, 0);
    const inner_cid = try wo.post(io, tree_at.ref.cid, inner_bytes);
    var inner_ref_cid: [32]u8 = undefined;
    @memcpy(&inner_ref_cid, std.mem.asBytes(&inner_cid));

    // Outer value: Sum case 1 -> Product[Bit, Ref[Self]] with bit=1 and a
    // Ref to the inner value.
    const outer_bytes = try allocator.alloc(u8, (258 + 7) / 8);
    defer allocator.free(outer_bytes);
    @memset(outer_bytes, 0);
    testSetBit(outer_bytes, 0, true); // Bit field
    testWriteBits(outer_bytes, 1, &inner_ref_cid, 256); // Ref field
    testSetBit(outer_bytes, 257, true); // Sum tag = 1
    const outer_cid = try wo.post(io, tree_at.ref.cid, outer_bytes);
    const av = values.AnyValue{ .ref = .{ .cid = outer_cid }, ._type = tree_at };

    try av.check(io, allocator, ro);
    try av.sync(io, allocator, ro, dst.wo());
    try av.check(io, allocator, dst.ro());
}
