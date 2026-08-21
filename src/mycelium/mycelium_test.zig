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
        .{ .value = [2]u8{ 1, 2 }, .bits = 16 },
        .{ .value = [2]u16{ 0x1122, 0x3344 }, .bits = 32 },
        .{ .value = values.Array(u16, 3).init(.{ 1, 2, 3 }), .bits = 48 },
        .{ .value = values.Array(u7, 3).init(.{ 1, 2, 3 }), .bits = 21 },
        .{ .value = values.Ref(anyopaque){ .cid = 0 }, .bits = 256 },
        .{ .value = values.Sum(&.{ u1, u2, u3, u4 }).init(u1, 0, @as(u1, 1)), .bits = 4 + 2 },
        .{ .value = values.Product(&.{}){.data = .{}}, .bits = 0},
        .{ .value = values.Product(&.{u1}){.data = .{.@"0" = 1}}, .bits = 1},
        .{ .value = values.List(u1024){.ref = .{.cid = 0}, .len = 100}, .bits = mycelium.LIST_BITS},
        .{ .value = values.List(u1){.ref = .{.cid = 0}, .len = 1}, .bits = mycelium.LIST_BITS},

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
    const prog_cid = try src.wo().post(std.testing.io, "prog-bytes");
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
        try mycelium.sync(@TypeOf(c.value), std.testing.io, src.ro(), dst.wo(), c.value);
        try expectExists(dst.ro(), c.dep);
    }
}

fn expectExists(ro: stores.RO, cid: stores.CID) !void {
    var cids = [_]stores.CID{cid};
    try std.testing.expect(try ro.exists(std.testing.io, &cids));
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
    // is copied into the returned HeapValue, or deinit has nothing to free.
    const av = try values.AnyValue.init(u8, std.testing.io, store.wo(), 42);
    var hv = try @import("dyn.zig").HeapValue.init(std.testing.io, allocator, store.ro(), av);
    hv.deinit();
}
