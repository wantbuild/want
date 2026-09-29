const std = @import("std");
const accels = @import("accelerators.zig");
const vm = @import("vm_typechecker.zig");
const myc = @import("mycelium");
const stores = @import("stores");

fn applyAccel(comptime T: type, acc: accels.Accel, a: T, b: T, expected: T) !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.ro();

    var v = vm.VM.init(allocator, std.testing.io, ro);
    defer v.deinit();

    const proc: myc.Proc(anyopaque, anyopaque) = .{ .prog = acc.prog };
    const P = myc.Product(&.{ T, T });
    const p: P = .{ .data = .{ .@"0" = a, .@"1" = b } };
    const args = try myc.AnyValue.init(P, std.testing.io, mem.wo(), p);
    const res = try v.apply(ro, proc, args);

    const want = try myc.AnyValue.init(T, std.testing.io, mem.wo(), expected);
    try std.testing.expectEqual(want._type.ref.cid, res._type.ref.cid);
    try std.testing.expectEqual(want.ref.cid, res.ref.cid);
}

test "xor accelerator" {
    try applyAccel(myc.Bit, try accels.Accels.xor(), false, false, false);
    try applyAccel(myc.Bit, try accels.Accels.xor(), true, false, true);
    try applyAccel(myc.Bit, try accels.Accels.xor(), false, true, true);
    try applyAccel(myc.Bit, try accels.Accels.xor(), true, true, false);
}

test "or accelerator" {
    try applyAccel(myc.Bit, try accels.Accels.orr(), false, false, false);
    try applyAccel(myc.Bit, try accels.Accels.orr(), true, false, true);
    try applyAccel(myc.Bit, try accels.Accels.orr(), false, true, true);
    try applyAccel(myc.Bit, try accels.Accels.orr(), true, true, true);
}

test "and accelerator" {
    try applyAccel(myc.Bit, try accels.Accels.aand(), false, false, false);
    try applyAccel(myc.Bit, try accels.Accels.aand(), true, false, false);
    try applyAccel(myc.Bit, try accels.Accels.aand(), false, true, false);
    try applyAccel(myc.Bit, try accels.Accels.aand(), true, true, true);
}

test "add32 accelerator" {
    try applyAccel(myc.Array(myc.Bit, 32), try accels.Accels.add32(), 0, 0, 0);
    try applyAccel(myc.Array(myc.Bit, 32), try accels.Accels.add32(), 1, 1, 2);
    try applyAccel(myc.Array(myc.Bit, 32), try accels.Accels.add32(), 0xFFFF_FFFF, 1, 0);
    try applyAccel(myc.Array(myc.Bit, 32), try accels.Accels.add32(), 0x8000_0000, 0x8000_0000, 0);
    try applyAccel(myc.Array(myc.Bit, 32), try accels.Accels.add32(), 123456789, 987654321, 1111111110);
}

test "zero and one ops" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.ro();

    var v = vm.VM.init(allocator, std.testing.io, ro);
    defer v.deinit();

    {
        var b = myc.Builder.init(allocator);
        defer b.deinit();
        _ = try b.zero();
        const data = try emptyAv(mem.wo());
        const prog = try b.flush(std.testing.io, mem.wo(), data);
        const proc: myc.Proc(anyopaque, anyopaque) = .{ .prog = prog };
        const args = try emptyAv(mem.wo());
        const res = try v.apply(ro, proc, args);
        const want = try myc.AnyValue.init(myc.Bit, std.testing.io, mem.wo(), @as(myc.Bit, false));
        try std.testing.expectEqual(want.ref.cid, res.ref.cid);
    }
    {
        var b = myc.Builder.init(allocator);
        defer b.deinit();
        _ = try b.one();
        const data = try emptyAv(mem.wo());
        const prog = try b.flush(std.testing.io, mem.wo(), data);
        const proc: myc.Proc(anyopaque, anyopaque) = .{ .prog = prog };
        const args = try emptyAv(mem.wo());
        const res = try v.apply(ro, proc, args);
        const want = try myc.AnyValue.init(myc.Bit, std.testing.io, mem.wo(), @as(myc.Bit, true));
        try std.testing.expectEqual(want.ref.cid, res.ref.cid);
    }
}

// The MUX-table bit-op program must also produce the correct result when
// *interpreted* (not accelerated). We rebuild the same and-program with a
// distinct DATA blob is unnecessary: our native tests use the exact program.
// This exercises that MUX(DATA, Product[Bit,Bit]) selects correctly.
test "bit-op mux logic interprets correctly" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.ro();

    const DataT = myc.Array(myc.Bit, 4);
    const data_av = try myc.AnyValue.init(DataT, std.testing.io, mem.wo(), @as(u4, 0b1000));

    var b = myc.Builder.init(allocator);
    defer b.deinit();
    const in = try b.input();
    const data = try b.data();
    _ = try b.mux(data, in);
    const prog = try b.flush(std.testing.io, mem.wo(), data_av);

    var v = vm.VM.init(allocator, std.testing.io, ro);
    defer v.deinit();
    const proc: myc.Proc(anyopaque, anyopaque) = .{ .prog = prog };
    const P = myc.Product(&.{ myc.Bit, myc.Bit });

    const cases = [_][3]bool{ .{ false, false, false }, .{ true, false, false }, .{ false, true, false }, .{ true, true, true } };
    for (cases) |c| {
        const p: P = .{ .data = .{ .@"0" = c[0], .@"1" = c[1] } };
        const args = try myc.AnyValue.init(P, std.testing.io, mem.wo(), p);
        const res = try v.apply(ro, proc, args);
        const want = try myc.AnyValue.init(myc.Bit, std.testing.io, mem.wo(), c[2]);
        try std.testing.expectEqual(want.ref.cid, res.ref.cid);
    }
}

// The MUX-table full-adder must also produce the correct result when
// *interpreted* (not accelerated). We rebuild the same full-adder program
// with a plain (distinct) DATA blob so its AnyProg escapes lookup, and apply
// it, which exercises the interpreter's ripple-carry logic.
test "full-adder mux logic interprets correctly" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.ro();

    const DataT = myc.Product(&.{ myc.Array(myc.Bit, 8), myc.Array(myc.Bit, 8) });
    const data_av = try myc.AnyValue.init(DataT, std.testing.io, mem.wo(), .{ .data = .{
        .@"0" = @as(u8, 0b1001_0110),
        .@"1" = @as(u8, 0b1110_1000),
    } });

    var b = myc.Builder.init(allocator);
    defer b.deinit();
    const in = try b.input();
    const a = try b.identity(try b.field(in, try b.zero()));
    const a2 = try b.identity(try b.field(in, try b.one()));
    var carry = try b.identity(try b.zero());
    var result_node: ?myc.Builder.Node = null;
    var i: usize = 0;
    while (i < 32) : (i += 1) {
        const aN = try b.identity(a);
        const bN = try b.identity(a2);
        const dN = try b.data();
        const zN = try b.zero();
        const oN = try b.one();
        const cN = try b.identity(carry);
        const sumTable = try b.field(dN, zN);
        const carryTable = try b.field(dN, oN);
        const idx = try buildByte(&b, zN, oN, i);
        const ai = try b.slot(aN, idx);
        const bi = try b.slot(bN, idx);
        const sel = try b.concat(try b.concat(ai, bi), cN);
        const sumI = try b.mux(sumTable, sel);
        const carryI = try b.mux(carryTable, sel);
        result_node = if (result_node) |r| try b.concat(r, sumI) else sumI;
        carry = carryI;
    }
    const prog = try b.flush(std.testing.io, mem.wo(), data_av);

    var v = vm.VM.init(allocator, std.testing.io, ro);
    defer v.deinit();
    const proc: myc.Proc(anyopaque, anyopaque) = .{ .prog = prog };
    const B32 = myc.Array(myc.Bit, 32);
    const P = myc.Product(&.{ B32, B32 });

    const cases = [_][3]u32{ .{ 0, 0, 0 }, .{ 1, 1, 2 }, .{ 0xFFFF_FFFF, 1, 0 }, .{ 0x8000_0000, 0x8000_0000, 0 } };
    for (cases) |c| {
        const p: P = .{ .data = .{ .@"0" = c[0], .@"1" = c[1] } };
        const args = try myc.AnyValue.init(P, std.testing.io, mem.wo(), p);
        const res = try v.apply(ro, proc, args);
        const want = try myc.AnyValue.init(B32, std.testing.io, mem.wo(), c[2]);
        try std.testing.expectEqual(want.ref.cid, res.ref.cid);
    }
}

fn buildByte(b: *myc.Builder, z: myc.Builder.Node, o: myc.Builder.Node, v: u64) !myc.Builder.Node {
    var result = if ((v & 1) != 0) o else z;
    var k: u6 = 1;
    while (k < 32) : (k += 1) {
        const bit = if (((v >> k) & 1) != 0) o else z;
        result = try b.concat(result, bit);
    }
    return result;
}

// lookup finds an accel by AnyProg bit equality.
test "lookup by AnyProg" {
    try std.testing.expect(try accels.Accels.lookup((try accels.Accels.xor()).prog) != null);
    try std.testing.expect(try accels.Accels.lookup((try accels.Accels.orr()).prog) != null);
    try std.testing.expect(try accels.Accels.lookup((try accels.Accels.aand()).prog) != null);
    try std.testing.expect(try accels.Accels.lookup(.{ .ref = .{ .cid = 42 }, .len = 0, .has_data = true }) == null);
}

// buildFullAdder against a real store writes the program blob (and its data
// blob) so it can be loaded and interpreted by a VM without the accelerator.
test "buildFullAdder writes the adder program to a real store" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();

    const prog = try accels.buildFullAdder(std.testing.io, mem.wo());

    // The runtime build is byte-identical to the lazy accelerator program,
    // so the VM's accelerator lookup still matches first.
    try std.testing.expectEqual((try accels.Accels.add32()).prog, prog);

    // The program blob (packed AnyValue data + instruction slots) is present
    // in the store, so a non-accelerating VM could load and run the full-adder.
    var cids = [_]stores.CID{prog.ref.cid};
    try std.testing.expect(try mem.ro().exists(std.testing.io, &cids));

    const total_bytes = AV_BYTES + @as(usize, prog.len) * @sizeOf(u32);
    var buf: [4096]u8 = undefined;
    const n = try mem.ro().get(std.testing.io, prog.ref.cid, &buf);
    try std.testing.expectEqual(total_bytes, n);
}

const AV_BYTES = myc.ANY_VALUE_BYTES;

/// emptyAv mints a well-formed empty AnyValue: an Opaque-typed cell whose
/// type descriptor and value blob are posted, so no zero CIDs exist.
fn emptyAv(wo: stores.WO) !myc.AnyValue {
    const at = try myc.AnyType.initDyn(std.testing.io, wo, .{ .opaque_ = .{} });
    const cid = try wo.post(std.testing.io, 0, &.{});
    return .{ ._type = at, .ref = .{ .cid = cid } };
}
