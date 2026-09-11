const std = @import("std");
const checks = @import("checks.zig");
const stores = @import("stores");
const Prog = @import("vm.zig").Prog;
const myc = @import("mycelium");

const Type = checks.Type;

test "analyze infers identity" {
    const allocator = std.testing.allocator;
    const nodes = [_]myc.I{
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .DATA } } },
        .{ .i1 = .{ .op = .IDENTITY, .arg0 = 0 } },
    };
    const prog = Prog{ .data = undefined, .nodes = &nodes };
    const ctx = checks.Context{ .data = .Bit };
    const infos = try checks.analyze(allocator, prog, ctx);
    defer allocator.free(infos);
    try std.testing.expectEqual(Type.Bit, infos[1]._type);
}

test "analyze infers zero and one as Bit" {
    const allocator = std.testing.allocator;
    const nodes = [_]myc.I{
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .ZERO } } },
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .ONE } } },
    };
    const prog = Prog{ .data = undefined, .nodes = &nodes };
    const infos = try checks.analyze(allocator, prog, checks.Context{});
    defer allocator.free(infos);
    try std.testing.expectEqual(Type.Bit, infos[0]._type);
    try std.testing.expectEqual(Type.Bit, infos[1]._type);
}

test "analyze infers I0 literal classes" {
    const allocator = std.testing.allocator;
    const nodes = [_]myc.I{
        // bitarray payload = (1 << 4) | 0b0110: Array[Bit, 4] = 0b0110.
        .{ .i0 = .{ .class = .BITARRAY_LITERAL, .payload = .{ .bitarray = (1 << 4) | 0b0110 } } },
        // size literal: the payload zero-extends to a 32-bit Size.
        .{ .i0 = .{ .class = .SIZE_LITERAL, .payload = .{ .size_literal = 7 } } },
        // SIZE_TYPE: the ArrayType descriptor of a Size, typed Type2[Array].
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .SIZE_TYPE } } },
        // the all-zero bitarray payload encodes Array[Bit, 28] holding 0.
        .{ .i0 = .{ .class = .BITARRAY_LITERAL, .payload = .{ .bitarray = 0 } } },
    };
    const prog = Prog{ .data = undefined, .nodes = &nodes };
    const infos = try checks.analyze(allocator, prog, checks.Context{});
    defer allocator.free(infos);
    const b4: Type = .{ .Array = .{ .elem = &checks.bit_elem, .n = 4 } };
    try std.testing.expectEqual(b4, infos[0]._type);
    const b32: Type = .{ .Array = .{ .elem = &checks.bit_elem, .n = 32 } };
    try std.testing.expectEqual(b32, infos[1]._type);
    try std.testing.expectEqual(Type{ .Type2 = myc.Type2.Array }, infos[2]._type);
    const b28: Type = .{ .Array = .{ .elem = &checks.bit_elem, .n = 28 } };
    try std.testing.expectEqual(b28, infos[3]._type);
}

test "analyze rejects an invalid I0 class or special selector" {
    const allocator = std.testing.allocator;
    const bad_class = [_]myc.I{
        .{ .i0 = .{ .class = @enumFromInt(3), .payload = .{ .special = .DATA } } },
    };
    const prog = Prog{ .data = undefined, .nodes = &bad_class };
    try std.testing.expectError(error.InvalidI0Class, checks.analyze(allocator, prog, checks.Context{}));

    const bad_special = [_]myc.I{
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = @enumFromInt(42) } } },
    };
    const prog2 = Prog{ .data = undefined, .nodes = &bad_special };
    try std.testing.expectError(error.InvalidI0Special, checks.analyze(allocator, prog2, checks.Context{}));
}

test "analyze infers apply output from proc type" {
    const allocator = std.testing.allocator;
    var in_ty: Type = .Bit;
    var out_ty: Type = .Bit;
    const proc_ty: Type = .{ .Proc = .{ .in = &in_ty, .out = &out_ty } };

    const nodes = [_]myc.I{
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .SELF } } },
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .INPUT } } },
        .{ .i2 = .{ .op = .APPLY, .arg0 = 1, .arg1 = 0 } },
    };
    const prog = Prog{ .data = undefined, .nodes = &nodes };
    const ctx = checks.Context{ .self = proc_ty, .input = .Bit };
    const infos = try checks.analyze(allocator, prog, ctx);
    defer allocator.free(infos);
    try std.testing.expectEqual(Type.Bit, infos[2]._type);
}

test "analyze accepts apply input matching the proc's in and infers out" {
    const allocator = std.testing.allocator;
    var in_ty: Type = b8ty();
    var out_ty: Type = .Bit;
    const proc_ty: Type = .{ .Proc = .{ .in = &in_ty, .out = &out_ty } };

    // apply(self, input) with the input a B8 matching the proc's declared
    // B8 in: passes and infers the proc's out.
    const nodes = [_]myc.I{
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .SELF } } },
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .INPUT } } },
        .{ .i2 = .{ .op = .APPLY, .arg0 = 1, .arg1 = 0 } },
    };
    const prog = Prog{ .data = undefined, .nodes = &nodes };
    const ctx = checks.Context{ .self = proc_ty, .input = b8ty() };
    const infos = try checks.analyze(allocator, prog, ctx);
    defer allocator.free(infos);
    try std.testing.expectEqual(Type.Bit, infos[2]._type);
}

test "analyze rejects apply input that disagrees with the proc's in" {
    const allocator = std.testing.allocator;
    var in_ty: Type = b8ty();
    var out_ty: Type = .Bit;
    const proc_ty: Type = .{ .Proc = .{ .in = &in_ty, .out = &out_ty } };

    // apply(self, input) with input a B16 but the proc's declared in a B8:
    // a static ApplyInputMismatch.
    const nodes = [_]myc.I{
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .SELF } } },
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .INPUT } } },
        .{ .i2 = .{ .op = .APPLY, .arg0 = 1, .arg1 = 0 } },
    };
    const prog = Prog{ .data = undefined, .nodes = &nodes };
    const ctx = checks.Context{ .self = proc_ty, .input = b16ty() };
    try std.testing.expectError(error.ApplyInputMismatch, checks.analyze(allocator, prog, ctx));
}

fn b8ty() Type {
    return .{ .Array = .{ .elem = &checks.bit_elem, .n = 8 } };
}

fn b16ty() Type {
    return .{ .Array = .{ .elem = &checks.bit_elem, .n = 16 } };
}

test "analyze infers slot element from array type" {
    const allocator = std.testing.allocator;
    var elem: Type = .Bit;
    const arr_ty: Type = .{ .Array = .{ .elem = &elem, .n = 3 } };

    // nodes: [DATA(index), DATA(array), SLOT(array-orig, index)]
    const nodes = [_]myc.I{
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .DATA } } }, // node0: index, type set by ctx.data
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .INPUT } } }, // node1: array
        .{ .i2 = .{ .op = .SLOT, .arg0 = 0, .arg1 = 1 } }, // slot(node1, node0)
    };
    const prog = Prog{ .data = undefined, .nodes = &nodes };
    const ctx = checks.Context{ .data = .Bit, .input = arr_ty };
    const infos = try checks.analyze(allocator, prog, ctx);
    defer allocator.free(infos);
    try std.testing.expectEqual(Type.Bit, infos[2]._type);
}

test "analyze rejects apply on non-proc operand" {
    const allocator = std.testing.allocator;
    const nodes = [_]myc.I{
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .INPUT } } },
        .{ .i0 = .{ .class = .SPECIAL, .payload = .{ .special = .DATA } } },
        .{ .i2 = .{ .op = .APPLY, .arg0 = 1, .arg1 = 0 } },
    };
    const prog = Prog{ .data = undefined, .nodes = &nodes };
    const ctx = checks.Context{ .input = .Bit, .data = .Bit };
    try std.testing.expectError(error.TypeMismatch, checks.analyze(allocator, prog, ctx));
}

/// buildProgNodes decodes a builder's emitted slots into a []myc.I owned by
/// `allocator`.
fn buildProgNodes(allocator: std.mem.Allocator, pb: *myc.ProgBuilder) ![]myc.I {
    const nodes = try allocator.alloc(myc.I, pb.n);
    errdefer allocator.free(nodes);
    for (0..pb.n) |k| nodes[k] = myc.ProgBuilder.decode(pb.buf[k]);
    return nodes;
}

/// buildProg decodes a builder's slots into a []myc.I owned by `allocator`.
fn buildProg(allocator: std.mem.Allocator, pb: *myc.ProgBuilder) !Prog {
    return Prog{ .data = undefined, .nodes = try buildProgNodes(allocator, pb) };
}

test "checkProg accepts a matching-size CRAFT" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const ty = try pb.zero(); // type operand: Bit
    const val = try pb.one(); // value operand: Bit
    _ = try pb.craft(ty, val);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    try checks.checkProg(allocator, prog, .{});
}

test "checkProg rejects a mismatched-size CRAFT" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    _ = try pb.data(); // type operand: ctx.data (B16)
    _ = try pb.one(); // value operand: Bit
    _ = try pb.craft(0, 1);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    const b16: Type = .{ .Array = .{ .elem = &checks.bit_elem, .n = 16 } };
    const ctx = checks.Context{ .data = b16 };
    try std.testing.expectError(error.CraftSizeMismatch, checks.checkProg(allocator, prog, ctx));
}

test "analyze rejects FIELD on an AnyValue operand" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const av = try pb.input(); // ctx.input: AnyValue
    const idx = try pb.indexConst(0); // static index 0
    _ = try pb.field(av, idx);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    const ctx = checks.Context{ .input = .AnyValue };
    try std.testing.expectError(error.StaticTypeError, checks.analyze(allocator, prog, ctx));
}

test "analyze rejects SLOT on a non-array operand" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const x = try pb.input(); // ctx.input: Bit
    const idx = try pb.indexConst(0);
    _ = try pb.slot(x, idx);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    const ctx = checks.Context{ .input = .Bit };
    try std.testing.expectError(error.StaticType, checks.analyze(allocator, prog, ctx));
}

test "analyze rejects CONCAT with an opaque operand" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const a = try pb.input(); // ctx.input: Opaque
    const b = try pb.one(); // Bit
    _ = try pb.concat(a, b);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    const ctx = checks.Context{ .input = .Opaque };
    try std.testing.expectError(error.StaticType, checks.analyze(allocator, prog, ctx));
}

test "analyze resolves a static-index FIELD on a DATA product" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const data_node = try pb.data(); // ctx.data: Product[Bit, B8]
    const idx = try pb.indexConst(1);
    const field = try pb.field(data_node, idx);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    const b8: Type = .{ .Array = .{ .elem = &checks.bit_elem, .n = 8 } };
    const fields = [_]Type{ .Bit, b8 };
    const ctx = checks.Context{ .data = Type{ .Product = &fields } };
    const infos = try checks.analyze(allocator, prog, ctx);
    defer allocator.free(infos);
    try std.testing.expectEqual(b8, infos[field]._type);
}

test "analyze recovers a multi-nibble index built by indexConst" {
    // The analyzer's secondary type-graph allocations are owned by the arena
    // (spore passes a per-lambda arena); mirror that here.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Wider constants concatenate 4-bit literals least-significant-first:
    // concat(bitArray(4, 0), bitArray(4, 1)) = 0 | (1 << 4) = 16. The
    // analyzer must sum the little-endian nibbles to recover the value and
    // resolve the DATA field.
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const data_node = try pb.data(); // ctx.data: 17-field product
    const lo = try pb.bitArray(4, 0);
    const hi = try pb.bitArray(4, 1);
    const idx = try pb.concat(lo, hi);
    const field = try pb.field(data_node, idx);
    const prog = try buildProg(allocator, &pb);
    const fields = try allocator.alloc(Type, 17);
    @memset(fields, .Bit);
    fields[16] = .{ .Array = .{ .elem = &checks.bit_elem, .n = 8 } };
    const ctx = checks.Context{ .data = Type{ .Product = fields } };
    const infos = try checks.analyze(allocator, prog, ctx);
    const want: Type = .{ .Array = .{ .elem = &checks.bit_elem, .n = 8 } };
    try std.testing.expectEqual(want, infos[field]._type);
}

test "sizeOf computes structural bit widths" {
    var bit: Type = .Bit;
    const b8: Type = .{ .Array = .{ .elem = &checks.bit_elem, .n = 8 } };
    const list_ty: Type = .{ .List = .{ .elem = &bit } };
    const proc_ty: Type = .{ .Proc = .{ .in = &bit, .out = &bit } };
    const port_ty: Type = .{ .Port = .{ .req = &bit, .resp = &bit } };

    try std.testing.expectEqual(@as(myc.Size, 1), checks.sizeOf(.Bit).?);
    try std.testing.expectEqual(@as(myc.Size, 32), checks.sizeOf(Type{ .Type2 = myc.Type2._Type2 }).?);
    // A Type2[Array]-typed node's value is a full ArrayType descriptor.
    try std.testing.expectEqual(@as(myc.Size, 320), checks.sizeOf(Type{ .Type2 = myc.Type2.Array }).?);
    try std.testing.expectEqual(@as(myc.Size, 256), checks.sizeOf(port_ty).?);
    try std.testing.expectEqual(@as(myc.Size, 288), checks.sizeOf(list_ty).?);
    try std.testing.expectEqual(@as(myc.Size, 288), checks.sizeOf(proc_ty).?);
    try std.testing.expectEqual(@as(myc.Size, 288), checks.sizeOf(.AnyType).?);
    try std.testing.expectEqual(@as(myc.Size, 544), checks.sizeOf(.AnyValue).?);
    try std.testing.expect(checks.sizeOf(.Opaque) == null);
    try std.testing.expect(checks.sizeOf(.Unknown) == null);

    try std.testing.expectEqual(@as(myc.Size, 8), checks.sizeOf(b8).?);

    const fields = [_]Type{ .Bit, b8 };
    try std.testing.expectEqual(@as(myc.Size, 9), checks.sizeOf(Type{ .Product = &fields }).?);

    const cases = [_]Type{ b8, b8, b8 };
    // max(8,8,8)=8 bits + ceil(log2(3))=2 tag bits.
    try std.testing.expectEqual(@as(myc.Size, 10), checks.sizeOf(Type{ .Sum = &cases }).?);

    // A product containing an opaque field has no static size.
    const bad_fields = [_]Type{ .Bit, .Opaque };
    try std.testing.expect(checks.sizeOf(Type{ .Product = &bad_fields }) == null);
}

test "analyze rejects CONCAT with an AnyValue operand" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const a = try pb.input(); // ctx.input: AnyValue
    const b = try pb.one(); // Bit
    _ = try pb.concat(a, b);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    const ctx = checks.Context{ .input = .AnyValue };
    try std.testing.expectError(error.StaticType, checks.analyze(allocator, prog, ctx));
}

test "analyze types a MAKE_SUM result and resolves its payload sizes" {
    const allocator = std.testing.allocator;
    const b8: Type = .{ .Array = .{ .elem = &checks.bit_elem, .n = 8 } };
    const sum_ty: Type = .{ .Sum = &[_]Type{ b8, b8 } };

    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const ty = try pb.input(); // node0: the Sum type (ctx.input)
    const payload = try pb.data(); // node1: B8 payload (ctx.data)
    const idx = try pb.indexConst(0); // node2: case index 0
    const built = try pb.makeSum(ty, idx, payload); // node3
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    const ctx = checks.Context{ .input = sum_ty, .data = b8 };
    const infos = try checks.analyze(allocator, prog, ctx);
    defer allocator.free(infos);
    try std.testing.expectEqual(sum_ty, infos[built]._type);
}

test "analyze rejects a MAKE_SUM payload size mismatch" {
    const allocator = std.testing.allocator;
    const sum_ty: Type = .{ .Sum = &[_]Type{ .{ .Array = .{ .elem = &checks.bit_elem, .n = 16 } }, .Bit } };

    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const ty = try pb.input(); // Sum (case 0 is B16)
    const payload = try pb.one(); // Bit = 1, but case 0 needs 16 bits
    const idx = try pb.indexConst(0);
    _ = try pb.makeSum(ty, idx, payload);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    const ctx = checks.Context{ .input = sum_ty };
    try std.testing.expectError(error.CraftSizeMismatch, checks.analyze(allocator, prog, ctx));
}

test "analyze resolves ANYVALUE_UNWRAP's static type from the DATA constant" {
    // The analyzer's secondary type-graph allocations are owned by the arena
    // (spore passes a per-lambda arena); mirror that here.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();
    const io = std.testing.io;
    const wo = mem.wo();
    const ro = mem.ro();

    // A (Port Empty Empty) descriptor, packed as the DATA product's field 0.
    const port_mtype = try myc.Port(void, void).mtype(io, wo);
    const port_ty = try myc.AnyType.initDyn(io, wo, port_mtype);
    const tight = comptime (@bitSizeOf(myc.AnyType) + 7) / 8;
    const blob = try std.testing.allocator.alloc(u8, tight);
    defer std.testing.allocator.free(blob);
    @memset(blob, 0);
    @memcpy(blob[0..tight], std.mem.asBytes(&port_ty)[0..tight]);
    const cid = try wo.post(io, blob);
    const data = myc.AnyValue{ ._type = .{ .ref = .{ .cid = 0 }, .type2 = myc.Type2.Product(1) }, .ref = .{ .cid = cid } };

    var pb: myc.ProgBuilder = myc.ProgBuilder.init(std.testing.allocator);
    defer pb.deinit();
    const data_node = try pb.data(); // node0: Product[AnyType] (ctx.data)
    const idx = try pb.indexConst(0); // node1: field index 0
    const ty_node = try pb.field(data_node, idx); // node2: the AnyType constant
    const av = try pb.input(); // node3: ctx.input (AnyValue)
    const unwrapped = try pb.anyValueUnwrap(av, ty_node); // node4 -> Port
    const prog = Prog{ .data = data, .nodes = try buildProgNodes(std.testing.allocator, &pb) };
    defer std.testing.allocator.free(prog.nodes);
    const ctx = checks.Context{ .input = .AnyValue, .data = .{ .Product = &.{checks.Type.AnyType} }, .io = io, .ro = ro };
    const infos = try checks.analyze(allocator, prog, ctx);
    try std.testing.expectEqual(.Port, std.meta.activeTag(infos[unwrapped]._type));
}

test "analyze rejects SECTION with a non-static bound" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const in = try pb.input(); // ctx.input: Array[Bit,3]
    const dt = try pb.data(); // dynamic bound (ctx..data
    const end = try pb.indexConst(2);
    _ = try pb.section(in, dt, end);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    var elem: Type = .Bit;
    const arr_ty: Type = .{ .Array = .{ .elem = &elem, .n = 3 } };
    const ctx = checks.Context{ .input = arr_ty, .data = .Bit };
    try std.testing.expectError(error.StaticType, checks.analyze(allocator, prog, ctx));
}

test "analyze rejects LIST_SECTION with a non-static bound" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const in = try pb.input(); // ctx.input: List[Bit]
    const dt = try pb.data();
    const end = try pb.indexConst(2);
    _ = try pb.listSection(in, dt, end);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    var elem: Type = .Bit;
    const list_ty: Type = .{ .List = .{ .elem = &elem } };
    const ctx = checks.Context{ .input = list_ty, .data = .Bit };
    try std.testing.expectError(error.StaticType, checks.analyze(allocator, prog, ctx));
}

test "analyze infers SECTION result type from static bounds" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const in = try pb.input(); // ctx.input: Array[Bit,3]
    const beg = try pb.indexConst(0);
    const end = try pb.indexConst(2);
    const sec = try pb.section(in, beg, end);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    var elem: Type = .Bit;
    const arr_ty: Type = .{ .Array = .{ .elem = &elem, .n = 3 } };
    const ctx = checks.Context{ .input = arr_ty };
    const infos = try checks.analyze(allocator, prog, ctx);
    defer allocator.free(infos);
    const sec_ty = infos[sec]._type;
    try std.testing.expect(sec_ty == .Array);
    try std.testing.expectEqual(@as(u32, 2), sec_ty.Array.n);
    try std.testing.expectEqual(Type.Bit, sec_ty.Array.elem.*);
}

test "analyze infers LIST_SECTION result type from static bounds" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const in = try pb.input(); // ctx.input: List[Bit]
    const beg = try pb.indexConst(0);
    const end = try pb.indexConst(2);
    const sec = try pb.listSection(in, beg, end);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    var elem: Type = .Bit;
    const list_ty: Type = .{ .List = .{ .elem = &elem } };
    const ctx = checks.Context{ .input = list_ty };
    const infos = try checks.analyze(allocator, prog, ctx);
    defer allocator.free(infos);
    const sec_ty = infos[sec]._type;
    try std.testing.expect(sec_ty == .Array);
    try std.testing.expectEqual(@as(u32, 2), sec_ty.Array.n);
    try std.testing.expectEqual(Type.Bit, sec_ty.Array.elem.*);
}

test "analyze rejects SECTION bounds that exceed the array" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const in = try pb.input(); // ctx.input: Array[Bit,2]
    const beg = try pb.indexConst(1);
    const end = try pb.indexConst(3);
    _ = try pb.section(in, beg, end);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    var elem: Type = .Bit;
    const arr_ty: Type = .{ .Array = .{ .elem = &elem, .n = 2 } };
    const ctx = checks.Context{ .input = arr_ty };
    try std.testing.expectError(error.OutOfRange, checks.analyze(allocator, prog, ctx));
}

test "analyze infers ARRAY_SLICE list type from array operand" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const in = try pb.input(); // ctx.input: Array[Bit,3]
    const beg = try pb.data(); // dynamic bound
    const end = try pb.indexConst(2);
    const sl = try pb.arraySlice(in, beg, end);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    var elem: Type = .Bit;
    const arr_ty: Type = .{ .Array = .{ .elem = &elem, .n = 3 } };
    const ctx = checks.Context{ .input = arr_ty, .data = .Bit };
    const infos = try checks.analyze(allocator, prog, ctx);
    defer allocator.free(infos);
    const sl_ty = infos[sl]._type;
    try std.testing.expect(sl_ty == .List);
    try std.testing.expectEqual(Type.Bit, sl_ty.List.elem.*);
}

test "analyze infers LIST_SLICE list type from list operand" {
    const allocator = std.testing.allocator;
    var pb: myc.ProgBuilder = myc.ProgBuilder.init(allocator);
    defer pb.deinit();
    const in = try pb.input(); // ctx.input: List[Bit]
    const beg = try pb.data();
    const end = try pb.indexConst(2);
    const sl = try pb.listSlice(in, beg, end);
    const prog = try buildProg(allocator, &pb);
    defer allocator.free(prog.nodes);
    var elem: Type = .Bit;
    const list_ty: Type = .{ .List = .{ .elem = &elem } };
    const ctx = checks.Context{ .input = list_ty, .data = .Bit };
    const infos = try checks.analyze(allocator, prog, ctx);
    defer allocator.free(infos);
    try std.testing.expectEqual(list_ty, infos[sl]._type);
}
