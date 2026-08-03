const std = @import("std");
const vm = @import("vm.zig");
const myc = @import("../../mycelium.zig");
const stores = @import("../../stores.zig");

test "vm eval table" {
    const Case = struct {
        name: []const u8,
        testFn: *const fn () anyerror!void,
    };

    const cases = [_]Case{
        .{ .name = "literal", .testFn = testLiteral },
        .{ .name = "eval", .testFn = testEval },
        .{ .name = "eval_eval", .testFn = testEvalEval },
        .{ .name = "load", .testFn = testLoad },
        .{ .name = "post", .testFn = testPost },
        .{ .name = "apply", .testFn = testApply },
        .{ .name = "craft", .testFn = testCraft },
        .{ .name = "interact", .testFn = testInteract },
    };

    for (cases) |case| {
        case.testFn() catch |err| {
            std.debug.print("case '{s}' failed: {}\n", .{ case.name, err });
            return err;
        };
    }
}

fn testLiteral() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().asRO();

    const data = [_]u8{42};
    const cid = try mem.rw().post(&data);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = .{ .cid = cid } }, .ref = .{ .cid = cid } };
    const result = try vm_state.eval(ro, .{ .literal = av });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}

fn testEval() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().asRO();

    const data = [_]u8{42};
    const cid = try mem.rw().post(&data);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = .{ .cid = cid } }, .ref = .{ .cid = cid } };
    const result = try vm_state.eval(ro, .{ .eval = &.{ .literal = av } });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}

fn testEvalEval() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().asRO();

    const data = [_]u8{42};
    const cid = try mem.rw().post(&data);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = .{ .cid = cid } }, .ref = .{ .cid = cid } };
    const inner: vm.Expr = .{ .eval = &.{ .literal = av } };
    const result = try vm_state.eval(ro, .{ .eval = &inner });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}

fn testLoad() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().asRO();

    const data = [_]u8{ 0xEF, 0xBE, 0xAD, 0xDE };
    const cid = try mem.rw().post(&data);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const result = try vm_state.eval(ro, .{ .load = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = .{ .cid = cid } }, .cid = cid } });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}

fn testPost() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().asRO();

    const data = [_]u8{42};
    const cid = try mem.rw().post(&data);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = .{ .cid = cid } }, .ref = .{ .cid = cid } };
    var literal_expr: vm.Expr = .{ .literal = av };
    const result = try vm_state.eval(ro, .{ .post = &literal_expr });
    try std.testing.expectEqual(myc.TypeCode.Ref, result._type.type2.code);
}

fn testApply() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().asRO();

    const data = [_]u8{42};
    const lit_cid = try mem.rw().post(&data);

    const proc_output_type: myc.AnyType = .{ .type2 = .{ .code = .Lazy, .data = 42 }, .ref = .{ .cid = 0 } };
    const proc_ref = try myc.post(myc.AnyType, mem.rw().asWO(), proc_output_type);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = .{ .cid = lit_cid } }, .ref = .{ .cid = lit_cid } };
    var literal_expr: vm.Expr = .{ .literal = av };
    const result = try vm_state.eval(ro, .{ .apply = .{ .proc = .{ .ref = proc_ref, .len = @sizeOf(myc.AnyType) }, .in = &literal_expr } });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}

fn testCraft() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().asRO();

    const data = [_]u8{42};
    const lit_cid = try mem.rw().post(&data);

    const lazy_any_type: myc.AnyType = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = .{ .cid = 0 } };
    const type_ref = try myc.post(myc.AnyType, mem.rw().asWO(), lazy_any_type);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = .{ .cid = lit_cid } }, .ref = .{ .cid = lit_cid } };
    var literal_expr: vm.Expr = .{ .literal = av };
    const result = try vm_state.eval(ro, .{
        .craft = .{
            .ty = &.{ .load = .{ ._type = .{ .type2 = .{ .code = .AnyType, .data = 0 }, .ref = type_ref }, .cid = type_ref.cid } },
            .data = &literal_expr,
        },
    });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}

fn testInteract() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().asRO();

    const data = [_]u8{42};
    const cid = try mem.rw().post(&data);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = .{ .cid = cid } }, .ref = .{ .cid = cid } };
    var port_expr: vm.Expr = .{ .literal = av };
    var req_expr: vm.Expr = .{ .literal = av };
    const result = try vm_state.eval(ro, .{ .interact = .{ .port = &port_expr, .req = &req_expr } });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}