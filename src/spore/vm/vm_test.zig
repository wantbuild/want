const std = @import("std");
const vm = @import("vm.zig");
const myc = @import("../../mycelium.zig");

const TestStore = struct {
    allocator: std.mem.Allocator,
    map: std.AutoHashMapUnmanaged(myc.Ref, []const u8),

    fn roLoad(ptr: *anyopaque, ref: myc.Ref, buf: []u8) anyerror!void {
        const self: *TestStore = @ptrCast(@alignCast(ptr));
        const data = self.map.get(ref) orelse return error.UnknownRef;
        const len = @min(data.len, buf.len);
        @memcpy(buf[0..len], data[0..len]);
    }

    fn roExists(ptr: *anyopaque, ref: myc.Ref) bool {
        const self: *TestStore = @ptrCast(@alignCast(ptr));
        return self.map.contains(ref);
    }

    fn ro(self: *TestStore) myc.RO {
        return .{
            .ptr = @ptrCast(self),
            .loadFn = roLoad,
            .existsFn = roExists,
        };
    }

    fn put(self: *TestStore, ref: myc.Ref, data: []const u8) !void {
        const owned = try self.allocator.dupe(u8, data);
        try self.map.put(self.allocator, ref, owned);
    }

    fn deinit(self: *TestStore) void {
        var it = self.map.valueIterator();
        while (it.next()) |data| {
            self.allocator.free(data.*);
        }
        self.map.deinit(self.allocator);
    }
};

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
    var store = TestStore{ .allocator = allocator, .map = .{} };
    defer store.deinit();

    const data = [_]u8{42};
    const ref: myc.Ref = .{ .cid = 1 };
    try store.put(ref, data[0..]);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = ref }, .ref = ref };
    const result = try vm_state.eval(store.ro(), .{ .literal = av });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}

fn testEval() !void {
    const allocator = std.testing.allocator;
    var store = TestStore{ .allocator = allocator, .map = .{} };
    defer store.deinit();

    const data = [_]u8{42};
    const ref: myc.Ref = .{ .cid = 1 };
    try store.put(ref, data[0..]);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = ref }, .ref = ref };
    const result = try vm_state.eval(store.ro(), .{ .eval = &.{ .literal = av } });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}

fn testEvalEval() !void {
    const allocator = std.testing.allocator;
    var store = TestStore{ .allocator = allocator, .map = .{} };
    defer store.deinit();

    const data = [_]u8{42};
    const ref: myc.Ref = .{ .cid = 1 };
    try store.put(ref, data[0..]);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = ref }, .ref = ref };
    const inner: vm.Expr = .{ .eval = &.{ .literal = av } };
    const result = try vm_state.eval(store.ro(), .{ .eval = &inner });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}

fn testLoad() !void {
    const allocator = std.testing.allocator;
    var store = TestStore{ .allocator = allocator, .map = .{} };
    defer store.deinit();

    const data = [_]u8{ 0xEF, 0xBE, 0xAD, 0xDE };
    const ref: myc.Ref = .{ .cid = 1 };
    try store.put(ref, data[0..]);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const result = try vm_state.eval(store.ro(), .{ .load = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = ref }, .ref = ref } });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}

fn testPost() !void {
    const allocator = std.testing.allocator;
    var store = TestStore{ .allocator = allocator, .map = .{} };
    defer store.deinit();

    const data = [_]u8{42};
    const ref: myc.Ref = .{ .cid = 1 };
    try store.put(ref, data[0..]);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = ref }, .ref = ref };
    var literal_expr: vm.Expr = .{ .literal = av };
    const result = try vm_state.eval(store.ro(), .{ .post = &literal_expr });
    try std.testing.expectEqual(myc.TypeCode.Ref, result._type.type2.code);
}

fn testApply() !void {
    const allocator = std.testing.allocator;
    var store = TestStore{ .allocator = allocator, .map = .{} };
    defer store.deinit();

    const data = [_]u8{42};
    const lit_ref: myc.Ref = .{ .cid = 1 };
    try store.put(lit_ref, data[0..]);

    const proc_output_type: myc.AnyType = .{ .type2 = .{ .code = .Lazy, .data = 42 }, .ref = .{ .cid = 0 } };
    const proc_ref: myc.Ref = .{ .cid = 2 };
    try store.put(proc_ref, std.mem.asBytes(&proc_output_type));

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = lit_ref }, .ref = lit_ref };
    var literal_expr: vm.Expr = .{ .literal = av };
    const result = try vm_state.eval(store.ro(), .{ .apply = .{ .proc = .{ .ref = proc_ref, .len = @sizeOf(myc.AnyType) }, .in = &literal_expr } });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}

fn testCraft() !void {
    const allocator = std.testing.allocator;
    var store = TestStore{ .allocator = allocator, .map = .{} };
    defer store.deinit();

    const data = [_]u8{42};
    const lit_ref: myc.Ref = .{ .cid = 1 };
    try store.put(lit_ref, data[0..]);

    const lazy_any_type: myc.AnyType = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = .{ .cid = 0 } };
    const type_ref: myc.Ref = .{ .cid = 2 };
    try store.put(type_ref, std.mem.asBytes(&lazy_any_type));

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = lit_ref }, .ref = lit_ref };
    var literal_expr: vm.Expr = .{ .literal = av };
    const result = try vm_state.eval(store.ro(), .{
        .craft = .{
            .ty = &.{ .load = .{ ._type = .{ .type2 = .{ .code = .AnyType, .data = 0 }, .ref = type_ref }, .ref = type_ref } },
            .data = &literal_expr,
        },
    });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}

fn testInteract() !void {
    const allocator = std.testing.allocator;
    var store = TestStore{ .allocator = allocator, .map = .{} };
    defer store.deinit();

    const data = [_]u8{42};
    const ref: myc.Ref = .{ .cid = 1 };
    try store.put(ref, data[0..]);

    var vm_state = vm.VM.init(allocator);
    defer vm_state.deinit();

    const av: myc.AnyValue = .{ ._type = .{ .type2 = .{ .code = .Lazy, .data = 0 }, .ref = ref }, .ref = ref };
    var port_expr: vm.Expr = .{ .literal = av };
    var req_expr: vm.Expr = .{ .literal = av };
    const result = try vm_state.eval(store.ro(), .{ .interact = .{ .port = &port_expr, .req = &req_expr } });
    try std.testing.expectEqual(myc.TypeCode.Lazy, result._type.type2.code);
}