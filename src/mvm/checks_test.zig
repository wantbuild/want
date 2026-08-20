const std = @import("std");
const checks = @import("checks.zig");
const Prog = @import("vm.zig").Prog;
const myc = @import("mycelium");

const Type = checks.Type;

test "analyze infers identity" {
    const allocator = std.testing.allocator;
    const nodes = [_]myc.I{
        .{ .i0 = .{ .op = .DATA } },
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
        .{ .i0 = .{ .op = .ZERO } },
        .{ .i0 = .{ .op = .ONE } },
    };
    const prog = Prog{ .data = undefined, .nodes = &nodes };
    const infos = try checks.analyze(allocator, prog, checks.Context{});
    defer allocator.free(infos);
    try std.testing.expectEqual(Type.Bit, infos[0]._type);
    try std.testing.expectEqual(Type.Bit, infos[1]._type);
}

test "analyze infers apply output from proc type" {
    const allocator = std.testing.allocator;
    var in_ty: Type = .Bit;
    var out_ty: Type = .Bit;
    const proc_ty: Type = .{ .Proc = .{ .in = &in_ty, .out = &out_ty } };

    const nodes = [_]myc.I{
        .{ .i0 = .{ .op = .SELF } },
        .{ .i0 = .{ .op = .INPUT } },
        .{ .i2 = .{ .op = .APPLY, .arg0 = 1, .arg1 = 0 } },
    };
    const prog = Prog{ .data = undefined, .nodes = &nodes };
    const ctx = checks.Context{ .self = proc_ty, .input = .Bit };
    const infos = try checks.analyze(allocator, prog, ctx);
    defer allocator.free(infos);
    try std.testing.expectEqual(Type.Bit, infos[2]._type);
}

test "analyze infers slot element from array type" {
    const allocator = std.testing.allocator;
    var elem: Type = .Bit;
    const arr_ty: Type = .{ .Array = .{ .elem = &elem, .n = 3 } };

    // nodes: [DATA(index), DATA(array), SLOT(array-orig, index)]
    const nodes = [_]myc.I{
        .{ .i0 = .{ .op = .DATA } }, // node0: index, type set by ctx.data
        .{ .i0 = .{ .op = .INPUT } }, // node1: array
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
        .{ .i0 = .{ .op = .INPUT } },
        .{ .i0 = .{ .op = .DATA } },
        .{ .i2 = .{ .op = .APPLY, .arg0 = 1, .arg1 = 0 } },
    };
    const prog = Prog{ .data = undefined, .nodes = &nodes };
    const ctx = checks.Context{ .input = .Bit, .data = .Bit };
    try std.testing.expectError(error.TypeMismatch, checks.analyze(allocator, prog, ctx));
}

