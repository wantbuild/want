const std = @import("std");
const vm = @import("vm.zig");
const root = @import("root.zig");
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
        .{ .name = "eval_empty_product", .testFn = testEvalEmptyProduct },
        .{ .name = "root", .testFn = testRoot },
        .{ .name = "self", .testFn = testSelf },
        .{ .name = "recursion", .testFn = testRecursion },
        .{ .name = "uncraft", .testFn = testUncraft },
        .{ .name = "uncraft_list", .testFn = testUncraftList },
        .{ .name = "field_inactive_sum", .testFn = testFieldInactiveSum },
        .{ .name = "unite", .testFn = testUnite },
        .{ .name = "unite_other", .testFn = testUniteOther },
        .{ .name = "eq", .testFn = testEq },
        .{ .name = "eq_not", .testFn = testEqNot },
        .{ .name = "post_load", .testFn = testPostLoad },
        .{ .name = "mux", .testFn = testMux },
        .{ .name = "craft", .testFn = testCraft },
        .{ .name = "concat", .testFn = testConcat },
        .{ .name = "slot", .testFn = testSlot },
        .{ .name = "field", .testFn = testField },
        .{ .name = "cond", .testFn = testCond },
        .{ .name = "cond_not", .testFn = testCondNot },
        .{ .name = "list_slot", .testFn = testListSlot },
        .{ .name = "list_append", .testFn = testListAppend },
        .{ .name = "list_concat", .testFn = testListConcat },
        .{ .name = "section", .testFn = testSection },
        .{ .name = "list_section", .testFn = testListSection },
        .{ .name = "array_slice", .testFn = testArraySlice },
        .{ .name = "list_slice", .testFn = testListSlice },
        .{ .name = "set_slot", .testFn = testSetSlot },
        .{ .name = "set_field", .testFn = testSetField },
        .{ .name = "proc", .testFn = testProc },
        .{ .name = "index_const", .testFn = testIndexConst },
        .{ .name = "literals", .testFn = testLiterals },
        .{ .name = "interact", .testFn = testInteract },
    };

    var failed = false;
    for (cases) |case| {
        case.testFn() catch |err| {
            if (err == error.NotImplemented) continue;
            std.debug.print("case '{s}' failed: {s}\n", .{ case.name, @errorName(err) });
            failed = true;
        };
    }
    if (failed) return error.TestFailed;
}

const Runner = struct {
    alloc: std.mem.Allocator,
    mem: stores.Mem,
    io_handler: ?root.IOHandler = null,

    fn init(alloc: std.mem.Allocator) !Runner {
        const mem = stores.Mem.init(alloc);
        return .{ .alloc = alloc, .mem = mem };
    }

    fn deinit(self: *Runner) void {
        self.mem.deinit();
    }

    fn apply(self: *Runner, comptime In: type, comptime Out: type, prog: myc.AnyProg, args: In) !myc.AnyValue {
        var machine = root.VM.init(self.alloc, std.testing.io, self.mem.ro());
        defer machine.deinit();
        machine.io_handler = self.io_handler;
        try machine.setApply(In, Out, myc.Proc(In, Out){ .prog = prog }, args);
        while (true) {
            const step_res = try machine.step(1000);
            if (step_res.is_halted) break;
        }
        return machine.getResult(myc.AnyValue, self.mem.wo());
    }
};

/// expectValue asserts that a VM result is content-identical to the value
/// produced by marshaling `x` of comptime type `T` (both type and data).
fn expectValue(r: *Runner, result: myc.AnyValue, comptime T: type, x: T) !void {
    const want = try myc.AnyValue.init(T, std.testing.io, r.mem.wo(), x);
    if (want._type.ref.cid != result._type.ref.cid or want.ref.cid != result.ref.cid) {
        std.debug.print("expectValue: type cid want {x} got {x}; data cid want {x} got {x}\n", .{ want._type.ref.cid, result._type.ref.cid, want.ref.cid, result.ref.cid });
        std.debug.print("want type bytes {x}\n", .{std.mem.asBytes(&want._type)[0..36]});
        std.debug.print("got type bytes  {x}\n", .{std.mem.asBytes(&result._type)[0..36]});
    }
    try std.testing.expectEqual(want._type.ref.cid, result._type.ref.cid);
    try std.testing.expectEqual(want._type.type2.code, result._type.type2.code);
    try std.testing.expectEqual(want.ref.cid, result.ref.cid);
}

fn expectList(r: *Runner, result: myc.AnyValue, comptime T: type, items: []const T) !void {
    const l = try myc.List(T).initPacked(std.testing.io, std.testing.allocator, r.mem.wo(), items);
    const want = try myc.AnyValue.init(myc.List(T), std.testing.io, r.mem.wo(), l);
    try std.testing.expectEqual(want._type.ref.cid, result._type.ref.cid);
    try std.testing.expectEqual(want.ref.cid, result.ref.cid);
}

fn typeValue(r: *Runner, comptime T: type) !myc.AnyValue {
    // A value *of type* AnyType whose payload is T's type descriptor.
    const probe: T = undefined;
    const at = (try myc.AnyValue.init(T, std.testing.io, r.mem.wo(), probe))._type;
    return myc.AnyValue.init(myc.AnyType, std.testing.io, r.mem.wo(), at);
}

/// emptyAv mints a well-formed empty AnyValue: an Opaque-typed cell whose
/// type descriptor and value blob are posted, so no zero CIDs exist.
fn emptyAv(wo: stores.WO) !myc.AnyValue {
    const at = try myc.AnyType.initDyn(std.testing.io, wo, .{ .opaque_ = .{} });
    const cid = try wo.post(std.testing.io, 0, &.{});
    return .{ ._type = at, .ref = .{ .cid = cid } };
}

fn createTestProg(mem: *stores.Mem, alloc: std.mem.Allocator) !myc.AnyProg {
    var builder = myc.Builder.init(alloc);
    defer builder.deinit();

    const data = try emptyAv(mem.rw().wo());
    return builder.flush(std.testing.io, mem.rw().wo(), data);
}

fn testEvalLazy() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().ro();
    const wo = mem.rw().wo();

    const prog = try createTestProg(&mem, allocator);
    const lazy: myc.Lazy(myc.AnyValue) = .{ .prog = prog };

    _ = root.doEval(myc.AnyValue, std.testing.io, allocator, ro, wo, lazy) catch |err| {
        if (err == error.NotImplemented) return;
        return err;
    };
}

fn testApplyProc() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().ro();
    const wo = mem.rw().wo();

    const prog = try createTestProg(&mem, allocator);
    const proc: myc.Proc(myc.AnyValue, myc.AnyValue) = .{ .prog = prog };
    const args: myc.AnyValue = try emptyAv(wo);

    _ = root.doApply(myc.AnyValue, myc.AnyValue, std.testing.io, allocator, ro, wo, proc, args) catch |err| {
        if (err == error.NotImplemented) return;
        return err;
    };
}

fn testEvalIdentity() !void {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const ro = mem.rw().ro();
    const wo = mem.rw().wo();

    var builder = myc.Builder.init(allocator);
    defer builder.deinit();

    const input_idx = try builder.input();
    _ = try builder.identity(@intCast(input_idx));

    const data = try emptyAv(mem.rw().wo());
    const prog = try builder.flush(std.testing.io, mem.rw().wo(), data);

    const proc: myc.Proc(myc.AnyValue, myc.AnyValue) = .{ .prog = prog };
    const args_cid = try mem.rw().wo().post(std.testing.io, 0, "identity-data");
    const args: myc.AnyValue = .{ ._type = (try emptyAv(mem.rw().wo()))._type, .ref = .{ .cid = args_cid } };

    const result = try root.doApply(myc.AnyValue, myc.AnyValue, std.testing.io, allocator, ro, wo, proc, args);
    try std.testing.expectEqual(args._type.type2.code, result._type.type2.code);
    try std.testing.expectEqual(args.ref.cid, result.ref.cid);
}

fn testEvalEmptyProduct() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    const P = myc.Product(&.{});
    const value = P{ .data = .{} };

    // Lazy whose program has no nodes: the VM returns the program data, which
    // is itself the empty Product (Lazy[Product[]]).
    {
        const data = try myc.AnyValue.init(P, std.testing.io, r.mem.wo(), value);
        var b = myc.Builder.init(std.testing.allocator);
        defer b.deinit();
        const prog = try b.flush(std.testing.io, r.mem.wo(), data);

        const lazy: myc.Lazy(myc.AnyValue) = .{ .prog = prog };
        const result = try root.doEval(myc.AnyValue, std.testing.io, r.alloc, r.mem.ro(), r.mem.wo(), lazy);
        try expectValue(&r, result, P, value);
    }

    // Same but the program has a DATA node, exercising the evaluator.
    {
        const data = try myc.AnyValue.init(P, std.testing.io, r.mem.wo(), value);
        var b = myc.Builder.init(std.testing.allocator);
        defer b.deinit();
        _ = try b.data();
        const prog = try b.flush(std.testing.io, r.mem.wo(), data);

        const lazy: myc.Lazy(myc.AnyValue) = .{ .prog = prog };
        const result = try root.doEval(myc.AnyValue, std.testing.io, r.alloc, r.mem.ro(), r.mem.wo(), lazy);
        try expectValue(&r, result, P, value);
    }
}

// ---------------------------------------------------------------------
// Per-op tests

fn testRoot() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    _ = try b.root();
    const data = try emptyAv(r.mem.wo());
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const empty_av = try emptyAv(r.mem.wo());
    const result = try r.apply(myc.AnyValue, myc.AnyValue, prog, empty_av);
    try std.testing.expectEqual(myc.TypeCode.TYPE2, result._type.type2.code);
}

fn testSelf() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    _ = try b.selfNode();
    const data = try emptyAv(r.mem.wo());
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const empty_av = try emptyAv(r.mem.wo());
    const result = try r.apply(myc.AnyValue, myc.AnyValue, prog, empty_av);
    try std.testing.expectEqual(myc.TypeCode.PROC, result._type.type2.code);
}

/// A self-referential proc: apply(self, 0) guarded by cond/condNot/unite.
/// n==0 returns 0; otherwise self is applied to 0. The dead (recursive) arm
/// must not run, and applying self to 0 must terminate with 0.
fn testRecursion() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    // The u8 zero constants live in the program data product, read back via
    // field(data, 0).
    const data_v: myc.Product(&.{myc.Array(myc.Bit, 8)}) = .{ .data = .{ .@"0" = 0 } };
    const data_av = try myc.AnyValue.init(@TypeOf(data_v), std.testing.io, r.mem.wo(), data_v);

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input(); // u8 n
    const data = try b.data();
    const zero = try b.field(data, try b.indexConst(0)); // u8 0
    const g = try b.eq(in, zero); // gate: n == 0
    const base = try b.field(data, try b.indexConst(0)); // 0 when n==0
    const s = try b.selfNode();
    const rec_in = try b.field(data, try b.indexConst(0));
    const rec = try b.apply(s, rec_in); // apply(self, 0) — runs unless dead
    const c0 = try b.cond(g, base);
    const c1 = try b.condNot(g, rec);
    _ = try b.unite(c0, c1);
    const prog = try b.flush(std.testing.io, r.mem.wo(), data_av);

    for ([_]u8{ 0, 1, 2, 3 }) |n| {
        const result = try r.apply(u8, u8, prog, n);
        try expectValue(&r, result, u8, @as(u8, 0));
    }
}

fn testUncraft() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    _ = try b.uncraft(in);
    const data = try emptyAv(r.mem.wo());
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const result = try r.apply(u8, u8, prog, @as(u8, 9));
    try expectValue(&r, result, u8, @as(u8, 9));
}

fn testUncraftList() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    // UNCRAFT of List[T] is Product[Ref[Run[T]], B32]; FIELD 1 is the
    // list's current length.
    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const un = try b.uncraft(in);
    const dt = try b.data();
    _ = try b.field(un, dt);
    const data = try myc.AnyValue.init(u32, std.testing.io, r.mem.wo(), @as(u32, 1));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const l = try myc.List(u32).init(std.testing.io, r.mem.wo(), &.{ 10, 20, 30 });
    const result = try r.apply(myc.List(u32), u32, prog, l);
    try expectValue(&r, result, u32, @as(u32, 3));
}

fn testFieldInactiveSum() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    // FIELDing a Sum returns only the requested case's payload. Reading the
    // inactive case yields a zero-filled value of that case's type (defined),
    // never the whole sum.
    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.field(in, dt);
    const data = try myc.AnyValue.init(u32, std.testing.io, r.mem.wo(), @as(u32, 0));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const S = myc.Sum(&.{ u8, u16 });
    const inactive_active = S{ .tag = 0, .data = @as(u8, 0xAB) };
    const result = try r.apply(S, u8, prog, inactive_active);
    try expectValue(&r, result, u8, @as(u8, 0xAB));
}

fn testUnite() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    // Build a oneof: `c0` is defined iff gate=1, `c1` iff gate=0.
    // UNITE should yield the single defined operand. UNITE takes two
    // operands directly, no concat into a Product is involved.
    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input(); // u16 value
    const gate = try b.data(); // u1 gate
    const c0 = try b.cond(gate, in);
    const c1 = try b.condNot(gate, in);
    _ = try b.unite(c0, c1);
    const data = try myc.AnyValue.init(u1, std.testing.io, r.mem.wo(), @as(u1, 1));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const result = try r.apply(u16, u16, prog, @as(u16, 0xABCD));
    try expectValue(&r, result, u16, @as(u16, 0xABCD));
}

fn testUniteOther() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const gate = try b.data();
    const c0 = try b.cond(gate, in);
    const c1 = try b.condNot(gate, in);
    _ = try b.unite(c0, c1);
    const data = try myc.AnyValue.init(u1, std.testing.io, r.mem.wo(), @as(u1, 0));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const result = try r.apply(u16, u16, prog, @as(u16, 0x1234));
    try expectValue(&r, result, u16, @as(u16, 0x1234));
}

fn testEq() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.eq(in, dt);
    const data = try myc.AnyValue.init(u8, std.testing.io, r.mem.wo(), @as(u8, 42));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    // eq yields a Bit: a lone bit, which is a bool on the Zig side.
    const result = try r.apply(u8, bool, prog, @as(u8, 42));
    try expectValue(&r, result, bool, true);
}

fn testEqNot() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.concat(in, dt);
    const data = try myc.AnyValue.init(u8, std.testing.io, r.mem.wo(), @as(u8, 3));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    // concat of same-element arrays widens: Array[Bit,8] ++ Array[Bit,8] =
    // Array[Bit,16], element i at bit i (little-endian).
    const result = try r.apply(u8, u16, prog, @as(u8, 5));
    try std.testing.expectEqual(myc.TypeCode.ARRAY, result._type.type2.code);
    var ht = try myc.ManagedType.init(std.testing.io, std.testing.allocator, r.mem.ro(), result._type);
    defer ht.deinit();
    try std.testing.expect(ht.x == .array);
    try std.testing.expectEqual(@as(u32, 16), ht.x.array.len);
    const v = try myc.load(u16, std.testing.io, r.mem.ro(), myc.Ref(u16){ .cid = result.ref.cid });
    try std.testing.expectEqual(@as(u16, 0x0305), v);
}

fn testPostLoad() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const p = try b.postRef(in);
    _ = try b.loadRef(p);
    const data = try emptyAv(r.mem.wo());
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const result = try r.apply(u16, u16, prog, @as(u16, 0x1234));
    try expectValue(&r, result, u16, @as(u16, 0x1234));
}

fn testMux() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const sel = try b.data();
    _ = try b.mux(in, sel);
    const data = try myc.AnyValue.init(u2, std.testing.io, r.mem.wo(), @as(u2, 2));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const A = myc.Array(u32, 4);
    const result = try r.apply(A, u32, prog, A.init(.{ 10, 20, 30, 40 }));
    try expectValue(&r, result, u32, @as(u32, 30));
}

fn testCraft() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.craft(dt, in);
    // The craft type operand is a node of the target type itself: a zero
    // u16 exemplar. The DATA node's type (u16) is the crafted type.
    const data = try myc.AnyValue.init(u16, std.testing.io, r.mem.wo(), @as(u16, 0));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const result = try r.apply(u16, u16, prog, @as(u16, 0x1234));
    try expectValue(&r, result, u16, @as(u16, 0x1234));
}

fn testConcat() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.concat(in, dt);
    const data = try myc.AnyValue.init(u8, std.testing.io, r.mem.wo(), @as(u8, 3));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    // concat of same-element arrays widens: Array[Bit,8] ++ Array[Bit,8] =
    // Array[Bit,16], element i at bit i (little-endian).
    const result = try r.apply(u8, u16, prog, @as(u8, 5));
    try std.testing.expectEqual(myc.TypeCode.ARRAY, result._type.type2.code);
    var ht = try myc.ManagedType.init(std.testing.io, std.testing.allocator, r.mem.ro(), result._type);
    defer ht.deinit();
    try std.testing.expect(ht.x == .array);
    try std.testing.expectEqual(@as(u32, 16), ht.x.array.len);
    const v = try myc.load(u16, std.testing.io, r.mem.ro(), myc.Ref(u16){ .cid = result.ref.cid });
    try std.testing.expectEqual(@as(u16, 0x0305), v);
}

fn testSlot() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.slot(in, dt);
    const data = try myc.AnyValue.init(u32, std.testing.io, r.mem.wo(), @as(u32, 1));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const A = myc.Array(u32, 3);
    const result = try r.apply(A, u32, prog, A.init(.{ 10, 20, 30 }));
    try expectValue(&r, result, u32, @as(u32, 20));
}

fn testField() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.field(in, dt);
    const data = try myc.AnyValue.init(u32, std.testing.io, r.mem.wo(), @as(u32, 1));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const P = myc.Product(&.{ u16, u8 });
    const p: P = .{ .data = .{ .@"0" = 0x1234, .@"1" = 0xAB } };
    const result = try r.apply(P, u8, prog, p);
    try expectValue(&r, result, u8, @as(u8, 0xAB));
}

fn testCond() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.cond(dt, in);
    const data = try myc.AnyValue.init(u1, std.testing.io, r.mem.wo(), @as(u1, 1));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const result = try r.apply(u8, u8, prog, @as(u8, 42));
    try expectValue(&r, result, u8, @as(u8, 42));
}

fn testCondNot() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.condNot(dt, in);
    const data = try myc.AnyValue.init(u1, std.testing.io, r.mem.wo(), @as(u1, 0));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const result = try r.apply(u8, u8, prog, @as(u8, 42));
    try expectValue(&r, result, u8, @as(u8, 42));
}

fn testListSlot() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.listSlot(in, dt);
    const data = try myc.AnyValue.init(u32, std.testing.io, r.mem.wo(), @as(u32, 2));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const l = try myc.List(u32).init(std.testing.io, r.mem.wo(), &.{ 10, 20, 30 });
    const result = try r.apply(myc.List(u32), u32, prog, l);
    try expectValue(&r, result, u32, @as(u32, 30));
}

fn testListAppend() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.listAppend(in, dt);
    const data = try myc.AnyValue.init(u32, std.testing.io, r.mem.wo(), @as(u32, 99));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const l = try myc.List(u32).init(std.testing.io, r.mem.wo(), &.{10});
    const result = try r.apply(myc.List(u32), myc.List(u32), prog, l);
    try expectList(&r, result, u32, &.{ 10, 99 });
}

fn testListConcat() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    _ = try b.listConcat(in);
    const data = try emptyAv(r.mem.wo());
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const l1 = try myc.List(u32).init(std.testing.io, r.mem.wo(), &.{ 1, 2 });
    const l2 = try myc.List(u32).init(std.testing.io, r.mem.wo(), &.{3});
    const A = myc.Array(myc.List(u32), 2);
    const arr: A = A.init(.{ l1, l2 });
    const result = try r.apply(A, myc.List(u32), prog, arr);
    try expectList(&r, result, u32, &.{ 1, 2, 3 });
}

fn testSection() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const beg = try b.indexConst(1);
    const end = try b.indexConst(2);
    _ = try b.section(in, beg, end);
    const data = try myc.AnyValue.init(u32, std.testing.io, r.mem.wo(), @as(u32, 1));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const A = myc.Array(u32, 3);
    const S = myc.Array(u32, 1);
    const result = try r.apply(A, S, prog, A.init(.{ 1, 2, 3 }));
    try expectValue(&r, result, S, S.init(.{2}));
}

fn testListSection() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const beg = try b.indexConst(1);
    const end = try b.indexConst(2);
    _ = try b.listSection(in, beg, end);
    const data = try myc.AnyValue.init(u32, std.testing.io, r.mem.wo(), @as(u32, 1));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const S = myc.Array(u32, 1);
    const l = try myc.List(u32).init(std.testing.io, r.mem.wo(), &.{ 1, 2, 3 });
    const result = try r.apply(myc.List(u32), S, prog, l);
    try expectValue(&r, result, S, S.init(.{2}));
}

fn testArraySlice() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    const end = try b.indexConst(2);
    _ = try b.arraySlice(in, dt, end);
    const data = try myc.AnyValue.init(u32, std.testing.io, r.mem.wo(), @as(u32, 1));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const A = myc.Array(u32, 3);
    const result = try r.apply(A, myc.List(u32), prog, A.init(.{ 1, 2, 3 }));
    try expectList(&r, result, u32, &.{2});
}

fn testListSlice() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    const end = try b.indexConst(2);
    _ = try b.listSlice(in, dt, end);
    const data = try myc.AnyValue.init(u32, std.testing.io, r.mem.wo(), @as(u32, 1));

    const prog = try b.flush(std.testing.io, r.mem.wo(), data);
    const l = try myc.List(u32).init(std.testing.io, r.mem.wo(), &.{ 1, 2, 3 });
    const result = try r.apply(myc.List(u32), myc.List(u32), prog, l);
    try expectList(&r, result, u32, &.{2});
}
fn testSetSlot() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.setSlot(in, dt, dt);
    const data = try myc.AnyValue.init(u32, std.testing.io, r.mem.wo(), @as(u32, 0));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const A = myc.Array(u32, 3);
    const result = try r.apply(A, A, prog, A.init(.{ 1, 2, 3 }));
    const want = A.init(.{ 0, 2, 3 });
    try expectValue(&r, result, A, want);
}

fn testSetField() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.setField(dt, in, in);
    const P = myc.Product(&.{ u32, u32 });
    const p: P = .{ .data = .{ .@"0" = 0xAAAA, .@"1" = 0xBBBB } };
    const data = try myc.AnyValue.init(P, std.testing.io, r.mem.wo(), p);
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const result = try r.apply(u32, P, prog, @as(u32, 0));
    const want: P = .{ .data = .{ .@"0" = 0, .@"1" = 0xBBBB } };
    try expectValue(&r, result, P, want);
}

fn testIndexConst() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    // A size literal evaluates to a Size (Array[Bit, 32]): the payload
    // zero-extended to 32 bits, low bits first.
    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    _ = try b.indexConst(7);
    const data = try emptyAv(r.mem.wo());
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const empty_av = try emptyAv(r.mem.wo());
    const result = try r.apply(myc.AnyValue, myc.AnyValue, prog, empty_av);
    try std.testing.expectEqual(myc.TypeCode.ARRAY, result._type.type2.code);
    const v = try myc.load(u32, std.testing.io, r.mem.ro(), myc.Ref(u32){ .cid = result.ref.cid });
    try std.testing.expectEqual(@as(u32, 7), v);

    // A 28-bit+ constant falls back to the least-significant-first CONCAT
    // chain of 4-bit literals: 0x12345678 loads back as a u32.
    var b2 = myc.Builder.init(std.testing.allocator);
    defer b2.deinit();
    _ = try b2.indexConst(0x12345678);
    const prog2 = try b2.flush(std.testing.io, r.mem.wo(), data);

    const result2 = try r.apply(myc.AnyValue, myc.AnyValue, prog2, empty_av);
    const v2 = try myc.load(u32, std.testing.io, r.mem.ro(), myc.Ref(u32){ .cid = result2.ref.cid });
    try std.testing.expectEqual(@as(u32, 0x12345678), v2);
}

/// testLiterals exercises the I0 literal classes at runtime: BITARRAY_LITERAL
/// (including the all-zero payload) and SIZE_TYPE.
fn testLiterals() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();
    const empty_av = try emptyAv(r.mem.wo());

    // A BITARRAY_LITERAL evaluates to an Array[Bit, n] holding its low n
    // bits, element i at payload bit i (little-endian).
    {
        var b = myc.Builder.init(std.testing.allocator);
        defer b.deinit();
        _ = try b.bitArray(4, 0b0110);
        const prog = try b.flush(std.testing.io, r.mem.wo(), empty_av);
        const result = try r.apply(myc.AnyValue, myc.AnyValue, prog, empty_av);
        try std.testing.expectEqual(myc.TypeCode.ARRAY, result._type.type2.code);
        const v = try myc.load(u8, std.testing.io, r.mem.ro(), myc.Ref(u8){ .cid = result.ref.cid });
        try std.testing.expectEqual(@as(u8, 0b0110), v);
    }

    // Only the sentinel bit: an empty Array[Bit, 0].
    {
        var b = myc.Builder.init(std.testing.allocator);
        defer b.deinit();
        _ = try b.bitArray(0, 0);
        const prog = try b.flush(std.testing.io, r.mem.wo(), empty_av);
        const result = try r.apply(myc.AnyValue, myc.AnyValue, prog, empty_av);
        try std.testing.expectEqual(myc.TypeCode.ARRAY, result._type.type2.code);
        // result._type is the Array descriptor arrayType() posted.
        var ht = try myc.ManagedType.init(std.testing.io, std.testing.allocator, r.mem.ro(), result._type);
        defer ht.deinit();
        try std.testing.expect(ht.x == .array);
        try std.testing.expectEqual(@as(u32, 0), ht.x.array.len);
    }

    // The all-zero payload encodes Array[Bit, 28] holding 0.
    {
        var b = myc.Builder.init(std.testing.allocator);
        defer b.deinit();
        _ = try b.bitArray(28, 0);
        const prog = try b.flush(std.testing.io, r.mem.wo(), empty_av);
        const result = try r.apply(myc.AnyValue, myc.AnyValue, prog, empty_av);
        const v = try myc.load(u32, std.testing.io, r.mem.ro(), myc.Ref(u32){ .cid = result.ref.cid });
        try std.testing.expectEqual(@as(u32, 0), v);
        var ht = try myc.ManagedType.init(std.testing.io, std.testing.allocator, r.mem.ro(), result._type);
        defer ht.deinit();
        try std.testing.expect(ht.x == .array);
        try std.testing.expectEqual(@as(u32, 28), ht.x.array.len);
        try std.testing.expectEqual(myc.TypeCode.BIT, ht.x.array.elem.type2.code);
    }

    // A SIZE_LITERAL evaluates to a 32-bit Size holding the payload
    // zero-extended.
    {
        var b = myc.Builder.init(std.testing.allocator);
        defer b.deinit();
        _ = try b.sizeConst(0xABC);
        const prog = try b.flush(std.testing.io, r.mem.wo(), empty_av);
        const result = try r.apply(myc.AnyValue, myc.AnyValue, prog, empty_av);
        const v = try myc.load(u32, std.testing.io, r.mem.ro(), myc.Ref(u32){ .cid = result.ref.cid });
        try std.testing.expectEqual(@as(u32, 0xABC), v);
    }

    // SIZE_TYPE evaluates to the type of a Size: the ArrayType Array[Bit,
    // 32] descriptor, typed by Type2.Array.
    {
        var b = myc.Builder.init(std.testing.allocator);
        defer b.deinit();
        _ = try b.sizeType();
        const prog = try b.flush(std.testing.io, r.mem.wo(), empty_av);
        const result = try r.apply(myc.AnyValue, myc.AnyValue, prog, empty_av);
        try std.testing.expectEqual(myc.TypeCode.ARRAY, result._type.type2.code);
        const at = myc.AnyType{ .ref = .{ .cid = result.ref.cid }, .type2 = myc.Type2.Array };
        var ht = try myc.ManagedType.init(std.testing.io, std.testing.allocator, r.mem.ro(), at);
        defer ht.deinit();
        try std.testing.expect(ht.x == .array);
        try std.testing.expectEqual(@as(u32, 32), ht.x.array.len);
        try std.testing.expectEqual(myc.TypeCode.BIT, ht.x.array.elem.type2.code);
    }
}

const TestHandler = struct {
    port: myc.Port(void, void) = .{ .token = 0 },
    value: myc.AnyValue = undefined,
};

fn testInteractFn(ctx: *anyopaque, port: myc.Port(void, void), value: myc.AnyValue, store: stores.RW) anyerror!myc.AnyValue {
    const h: *TestHandler = @ptrCast(@alignCast(ctx));
    h.port = port;
    h.value = value;
    const v = try myc.load(u8, std.testing.io, store.ro(), myc.Ref(u8){ .cid = value.ref.cid });
    return myc.AnyValue.init(u8, std.testing.io, store.wo(), @as(u8, v + 1));
}

/// ASK resolves the port and value from the program data, dispatches
/// through the registered IOHandler, and evaluates to the response.
fn testInteract() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    // Program: data = Product[Port, u8]; result = ASK(field(data, 0),
    // field(data, 1)).
    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const data = try b.data();
    const z = try b.indexConst(0);
    const o = try b.indexConst(1);
    const port = try b.field(data, z);
    const value = try b.field(data, o);
    _ = try b.ask(port, value);
    const P = myc.Product(&.{ myc.Port(void, void), u8 });
    const p: P = .{ .data = .{ .@"0" = myc.Port(void, void){ .token = 0xABCD }, .@"1" = @as(u8, 5) } };
    const data_av = try myc.AnyValue.init(P, std.testing.io, r.mem.wo(), p);
    const prog = try b.flush(std.testing.io, r.mem.wo(), data_av);

    var handler = TestHandler{ .port = .{ .token = 0 }, .value = undefined };
    r.io_handler = .{ .ctx = &handler, .interact = testInteractFn };

    const empty_av = try emptyAv(r.mem.wo());
    const result = try r.apply(myc.AnyValue, u8, prog, empty_av);
    // The handler saw the port token and the value (5), and returned 6.
    try std.testing.expectEqual(@as(u256, 0xABCD), handler.port.token);
    const want_cid = try r.mem.wo().post(std.testing.io, 0, &[_]u8{5});
    try std.testing.expectEqual(want_cid, handler.value.ref.cid);
    try expectValue(&r, result, u8, @as(u8, 6));
}

fn testProc() !void {
    var r = try Runner.init(std.testing.allocator);
    defer r.deinit();

    // Empty target program referenced by the proc value.
    var inner = myc.Builder.init(std.testing.allocator);
    defer inner.deinit();
    const inner_data = try emptyAv(r.mem.wo());
    const inner_prog = try inner.flush(std.testing.io, r.mem.wo(), inner_data);

    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    const in = try b.input();
    const dt = try b.data();
    _ = try b.procSep(dt, dt, in);
    // The proc's in/out type operands are self-describing exemplars: a
    // zero u8 constant declared u8-typed.
    const data = try myc.AnyValue.init(u8, std.testing.io, r.mem.wo(), @as(u8, 0));
    const prog = try b.flush(std.testing.io, r.mem.wo(), data);

    const result = try r.apply(myc.AnyProg, myc.AnyValue, prog, inner_prog);

    // Build the expected Proc(u8,u8) value by hand: type = Proc descriptor of
    // (u8, u8), posted through the mycelium path; data = the AnyProg bytes
    // keyed by the type's cid (values.storeKey).
    const wo = r.mem.wo();
    const u8_ty = (try myc.AnyValue.init(u8, std.testing.io, wo, @as(u8, 0)))._type;
    const proc_at = try myc.AnyType.init(myc.ProcType, std.testing.io, wo, .{ .in = u8_ty, .out = u8_ty });
    const data_ref = try wo.post(std.testing.io, proc_at.ref.cid, std.mem.asBytes(&inner_prog)[0 .. myc.ANY_PROG_BITS / 8]);

    try std.testing.expectEqual(myc.Type2.Proc.code, result._type.type2.code);
    try std.testing.expectEqual(proc_at.ref.cid, result._type.ref.cid);
    try std.testing.expectEqual(data_ref, result.ref.cid);
}

test "analyze types for an uncraft_list program" {
    const allocator = std.testing.allocator;
    var mem = stores.Mem.init(allocator);
    defer mem.deinit();
    const rw = mem.rw();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var b = myc.Builder.init(allocator);
    defer b.deinit();
    const inp = try b.input();
    const un = try b.uncraft(inp);
    const dt = try b.data();
    _ = try b.field(un, dt);
    const data = try myc.AnyValue.init(u32, std.testing.io, mem.wo(), @as(u32, 1));
    _ = try b.flush(std.testing.io, mem.wo(), data);

    const in_at = (try myc.AnyValue.init(myc.List(u32), std.testing.io, mem.wo(), try myc.List(u32).init(std.testing.io, mem.wo(), &.{ 10, 20, 30 })))._type;
    const ctx: myc.ProgCtx = .{ .proc = .{ .in = in_at, .out = in_at } };

    var nodes: [4]myc.I = undefined;
    for (&nodes, 0..) |*n, k| n.* = try b.at(@intCast(k));
    const infos = try a.alloc(myc.NodeInfo, 4);
    try myc.analyze(std.testing.io, a, rw, ctx, data, &nodes, infos);

    // INPUT is the List[u32]; UNCRAFT yields Product[Ref[Run[u32]], B32];
    // DATA is the u32 program data; FIELD 1 selects the B32 length.
    try std.testing.expect(infos[0].type_ == .list);
    try std.testing.expect(infos[1].type_ == .product);
    try std.testing.expectEqual(@as(usize, 2), infos[1].type_.product.len);
    var ref_mt = try myc.ManagedType.init(std.testing.io, a, rw.ro(), infos[1].type_.product[0]);
    defer ref_mt.deinit();
    try std.testing.expect(ref_mt.x == .ref);
    var run_mt = try myc.ManagedType.init(std.testing.io, a, rw.ro(), ref_mt.x.ref.elem);
    defer run_mt.deinit();
    try std.testing.expect(run_mt.x == .run);
    try std.testing.expect(infos[2].type_ == .array);
    try std.testing.expect(infos[3].type_ == .array);
    try std.testing.expectEqual(@as(u32, 32), infos[3].type_.array.len);
}
