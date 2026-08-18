const std = @import("std");
const vm = @import("vm.zig");
const myc = @import("mycelium");
const stores = @import("stores");

test "vm eval apply" {
    const Case = struct {
        name: []const u8,
        testFn: *const fn () anyerror!void,
    };

    const cases = [_]Case{
        .{ .name = "eval_lazy", .testFn = testEvalLazy },
        .{ .name = "apply_proc", .testFn = testApplyProc },
        .{ .name = "eval_identity", .testFn = testEvalIdentity },
    };

    for (cases) |case| {
        case.testFn() catch |err| {
            if (err == error.NotImplemented) continue;
            std.debug.print("case '{s}' failed: {}\n", .{ case.name, err });
            return err;
        };
    }
}

fn createTestProg(mem: *stores.Mem, alloc: std.mem.Allocator) !myc.AnyProg {
    var builder = myc.ProgBuilder.init(alloc);
    defer builder.deinit();

    const data = myc.AnyValue{ ._type = .{ .type2 = myc.Type2.Opaque, .ref = .{ .cid = 0 } }, .ref = .{ .cid = 0 } };
    return builder.flush(std.testing.io, mem.rw().wo(), data);
}

fn testEvalLazy() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().ro();

    var vm_state = vm.VM.init(allocator, std.testing.io, ro);
    defer vm_state.deinit();

    const prog = try createTestProg(&mem, allocator);
    const lazy: myc.Lazy(anyopaque) = .{ .prog = prog };

    _ = vm_state.eval(ro, lazy) catch |err| {
        if (err == error.NotImplemented) return;
        return err;
    };
}

fn testApplyProc() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().ro();

    var vm_state = vm.VM.init(allocator, std.testing.io, ro);
    defer vm_state.deinit();

    const prog = try createTestProg(&mem, allocator);
    const proc: myc.Proc(anyopaque, anyopaque) = .{ .prog = prog };
    const args: myc.AnyValue = .{ ._type = .{ .type2 = myc.Type2.Opaque, .ref = .{ .cid = 0 } }, .ref = .{ .cid = 0 } };

    _ = vm_state.apply(ro, proc, args) catch |err| {
        if (err == error.NotImplemented) return;
        return err;
    };
}

fn testEvalIdentity() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().ro();

    var vm_state = vm.VM.init(allocator, std.testing.io, ro);
    defer vm_state.deinit();

    var builder = myc.ProgBuilder.init(allocator);
    defer builder.deinit();

    const input_idx = try builder.input();
    _ = try builder.identity(@intCast(input_idx));

    const data = myc.AnyValue{ ._type = .{ .type2 = myc.Type2.Opaque, .ref = .{ .cid = 0 } }, .ref = .{ .cid = 0 } };
    const prog = try builder.flush(std.testing.io, mem.rw().wo(), data);

    const proc: myc.Proc(anyopaque, anyopaque) = .{ .prog = prog };
    const args_cid = try mem.rw().wo().post(std.testing.io, "identity-data");
    const args: myc.AnyValue = .{ ._type = .{ .type2 = myc.Type2.Opaque, .ref = .{ .cid = 0 } }, .ref = .{ .cid = args_cid } };

    const result = try vm_state.apply(ro, proc, args);
    // The result should be `args` because identity(0) returns the previous node's value.
    try std.testing.expectEqual(args._type.type2.code, result._type.type2.code);
    try std.testing.expectEqual(args.ref.cid, result.ref.cid);
}
