const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");

const vmmod = @import("vm.zig");
const VM = vmmod.VM;
const Translator = @import("Translator.zig");

test "vm state transitions" {
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var tr = try Translator.init(
        std.testing.io,
        alloc,
        mem.rw(),
    );
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    const one = try oneProc(mem.wo());
    var machine = VM.init(domain, alloc, mem.rw());
    defer machine.deinit();

    try machine.setApply(u32, bool, one, 7);
    try std.testing.expectEqual(vmmod.Status.RUNNING, machine.status);
    // setApply is only valid from RESET.
    try std.testing.expectError(error.NotReset, machine.setApply(u32, bool, one, 7));

    try machine.run(std.testing.io, .{ .steps = 1000 });
    try std.testing.expectEqual(vmmod.Status.HALT, machine.status);
    try std.testing.expectEqual(true, try machine.output(bool));

    machine.reset();
    try std.testing.expectEqual(vmmod.Status.RESET, machine.status);
}

/// oneProc builds a Proc[u32, bool] whose body ignores its input and evaluates
/// to Bit 1.
fn oneProc(wo: myc.WO) !myc.Proc(u32, bool) {
    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    _ = try b.one();
    return b.flushProc(u32, bool, std.testing.io, wo);
}

/// nestedAskProc builds Proc[Port(u8,u8), u8] with body
/// ask(p, apply(callee, p)) where callee(p) = ask(p, 7): a nested call
/// suspends first, and the entry resumes after it to ask again.
fn nestedAskProc(wo: myc.WO) !myc.Proc(myc.Port(u8, u8), u8) {
    const alloc = std.testing.allocator;
    // callee(p) = ask(p, 7): one request, returns the sensor.
    var cb = myc.Builder.init(alloc);
    defer cb.deinit();
    _ = try cb.ask(try cb.input(), try cb.bitArray(8, 7));
    const callee = try cb.flushProc(myc.Port(u8, u8), u8, std.testing.io, wo);

    // entry(p) = ask(p, apply(callee, p)): the request is produced by the
    // nested call.
    var eb = myc.Builder.init(alloc);
    defer eb.deinit();
    const P = myc.Product(&.{myc.Proc(myc.Port(u8, u8), u8)});
    const v: P = .{ .data = .{ .@"0" = callee } };
    eb.setData(try myc.AnyValue.init(P, std.testing.io, wo, v));
    const proc_node = try eb.field(try eb.data(), try eb.sizeConst(0));
    const applied = try eb.apply(proc_node, try eb.input());
    _ = try eb.ask(try eb.input(), applied);
    return eb.flushProc(myc.Port(u8, u8), u8, std.testing.io, wo);
}

/// mapAskProc builds Proc[Array[u8, 3], Array[u8, 3]] whose map scope body
/// asks on a port carried in the program's DATA. The body suspends once per
/// element, so the map state must survive three suspensions.
fn mapAskProc(wo: myc.WO) !myc.Proc(myc.Array(u8, 3), myc.Array(u8, 3)) {
    const alloc = std.testing.allocator;
    var b = myc.Builder.init(alloc);
    defer b.deinit();
    const P = myc.Product(&.{myc.Port(u8, u8)});
    const pv: P = .{ .data = .{ .@"0" = .{ .token = 0x1234 } } };
    b.setData(try myc.AnyValue.init(P, std.testing.io, wo, pv));
    const port = try b.field(try b.data(), try b.sizeConst(0));
    const arr = try b.input();
    const elem = try b.mapEnter(arr);
    _ = try b.mapExit(try b.ask(port, elem));
    return b.flushProc(myc.Array(u8, 3), myc.Array(u8, 3), std.testing.io, wo);
}

test "map suspends and resumes through each element application" {
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var tr = try Translator.init(
        std.testing.io,
        alloc,
        mem.rw(),
    );
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    const entry = try mapAskProc(mem.wo());
    const input = myc.Array(u8, 3).init(.{ 1, 2, 3 });

    var machine = VM.init(domain, alloc, mem.rw());
    defer machine.deinit();
    try machine.setApply(myc.Array(u8, 3), myc.Array(u8, 3), entry, input);

    const Handler = struct {
        requests: []u8,
        count: *usize,

        fn ask(ctx: *anyopaque, x: u8) anyerror!u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.requests[self.count.*] = x;
            self.count.* += 1;
            return x + 1;
        }
    };
    var requests: [4]u8 = undefined;
    var nreq: usize = 0;
    var handler = Handler{ .requests = &requests, .count = &nreq };
    const ioh = VM.IO(u8, u8){ .userdata = &handler, .ask = Handler.ask };

    const budget = vmmod.Cost{ .steps = std.math.maxInt(u64) };
    var nio: usize = 0;
    while (true) {
        try machine.run(std.testing.io, budget);
        if (machine.status != .IO) break;
        nio += 1;
        try machine.serveIOTyped(u8, u8, ioh);
    }

    try std.testing.expectEqual(vmmod.Status.HALT, machine.status);
    // One suspension per element, in order.
    try std.testing.expectEqual(@as(usize, 3), nio);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, requests[0..nreq]);
    try std.testing.expectEqual(myc.Array(u8, 3).init(.{ 2, 3, 4 }), try machine.output(myc.Array(u8, 3)));
}

/// nestedMapAskProc builds Proc[Array[u8, 2], Array[u8, 2]] with a map scope
/// whose body maps each element over a one-element array and asks on a port
/// inside the inner scope. Each outer iteration therefore suspends inside a
/// nested map, exercising resumption with one map state inside another.
fn nestedMapAskProc(wo: myc.WO) !myc.Proc(myc.Array(u8, 2), myc.Array(u8, 2)) {
    const alloc = std.testing.allocator;
    const arr_at = (try myc.AnyValue.init(myc.Array(u8, 1), std.testing.io, wo, myc.Array(u8, 1).init(.{0})))._type;
    const P = myc.Product(&.{ myc.Port(u8, u8), myc.AnyType });
    const pv: P = .{ .data = .{ .@"0" = .{ .token = 0x42 }, .@"1" = arr_at } };
    var b = myc.Builder.init(alloc);
    defer b.deinit();
    b.setData(try myc.AnyValue.init(P, std.testing.io, wo, pv));
    const port = try b.field(try b.data(), try b.sizeConst(0));
    const arr_ex = try b.field(try b.data(), try b.sizeConst(1));

    const arr = try b.input();
    const outer = try b.mapEnter(arr);
    const one = try b.craft(arr_ex, outer);
    const inner = try b.mapEnter(one);
    const asked = try b.ask(port, inner);
    const mapped = try b.mapExit(asked);
    _ = try b.mapExit(try b.slot(mapped, try b.sizeConst(0)));
    return b.flushProc(myc.Array(u8, 2), myc.Array(u8, 2), std.testing.io, wo);
}

test "nested maps resume through each other's interrupted applications" {
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var tr = try Translator.init(
        std.testing.io,
        alloc,
        mem.rw(),
    );
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    const entry = try nestedMapAskProc(mem.wo());

    var machine = VM.init(domain, alloc, mem.rw());
    defer machine.deinit();
    try machine.setApply(myc.Array(u8, 2), myc.Array(u8, 2), entry, myc.Array(u8, 2).init(.{ 10, 20 }));

    const Handler = struct {
        requests: []u8,
        count: *usize,

        fn ask(ctx: *anyopaque, x: u8) anyerror!u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.requests[self.count.*] = x;
            self.count.* += 1;
            return x + 7;
        }
    };
    var requests: [4]u8 = undefined;
    var nreq: usize = 0;
    var handler = Handler{ .requests = &requests, .count = &nreq };
    const ioh = VM.IO(u8, u8){ .userdata = &handler, .ask = Handler.ask };

    const budget = vmmod.Cost{ .steps = std.math.maxInt(u64) };
    var nio: usize = 0;
    while (true) {
        try machine.run(std.testing.io, budget);
        if (machine.status != .IO) break;
        nio += 1;
        try machine.serveIOTyped(u8, u8, ioh);
    }

    try std.testing.expectEqual(vmmod.Status.HALT, machine.status);
    try std.testing.expectEqual(@as(usize, 2), nio);
    try std.testing.expectEqualSlices(u8, &.{ 10, 20 }, requests[0..nreq]);
    try std.testing.expectEqual(myc.Array(u8, 2).init(.{ 17, 27 }), try machine.output(myc.Array(u8, 2)));
}

test "reset while a map is suspended releases its state" {
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var tr = try Translator.init(
        std.testing.io,
        alloc,
        mem.rw(),
    );
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    const entry = try mapAskProc(mem.wo());

    var machine = VM.init(domain, alloc, mem.rw());
    defer machine.deinit();
    try machine.setApply(myc.Array(u8, 3), myc.Array(u8, 3), entry, myc.Array(u8, 3).init(.{ 1, 2, 3 }));
    try machine.run(std.testing.io, .{ .steps = std.math.maxInt(u64) });

    // The first element application is suspended: the map state is live.
    try std.testing.expectEqual(vmmod.Status.IO, machine.status);
    try std.testing.expectEqual(@as(usize, 1), machine.maps.items.len);

    machine.reset();
    try std.testing.expectEqual(vmmod.Status.RESET, machine.status);
    try std.testing.expectEqual(@as(usize, 0), machine.maps.items.len);
    try std.testing.expectEqual(@as(usize, 0), machine.frames.items.len);
}

test "ask suspends a nested frame and resumes it" {
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var tr = try Translator.init(
        std.testing.io,
        alloc,
        mem.rw(),
    );
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    const entry = try nestedAskProc(mem.wo());

    var machine = VM.init(domain, alloc, mem.rw());
    defer machine.deinit();
    try machine.setApply(myc.Port(u8, u8), u8, entry, .{ .token = 0x1234 });

    const Handler = struct {
        requests: []u8,
        count: *usize,

        fn ask(ctx: *anyopaque, x: u8) anyerror!u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.requests[self.count.*] = x;
            self.count.* += 1;
            return x + 1;
        }
    };
    var requests: [4]u8 = undefined;
    var nreq: usize = 0;
    var handler = Handler{ .requests = &requests, .count = &nreq };
    const ioh = VM.IO(u8, u8){ .userdata = &handler, .ask = Handler.ask };

    const budget = vmmod.Cost{ .steps = std.math.maxInt(u64) };
    var tokens: [4]u256 = undefined;
    var nio: usize = 0;
    while (true) {
        try machine.run(std.testing.io, budget);
        if (machine.status != .IO) break;
        tokens[nio] = machine.io_state.wait_on;
        nio += 1;
        try machine.serveIOTyped(u8, u8, ioh);
    }

    try std.testing.expectEqual(vmmod.Status.HALT, machine.status);
    // Both the nested callee's ask and the entry's second ask were served.
    try std.testing.expectEqual(@as(usize, 2), nio);
    try std.testing.expectEqual(@as(u8, 7), requests[0]);
    try std.testing.expectEqual(@as(u8, 8), requests[1]);
    try std.testing.expectEqual(@as(u256, 0x1234), tokens[0]);
    try std.testing.expectEqual(@as(u256, 0x1234), tokens[1]);
    try std.testing.expectEqual(@as(u8, 9), try machine.output(u8));
}

test "reset while a frame is suspended drops its handle" {
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var tr = try Translator.init(
        std.testing.io,
        alloc,
        mem.rw(),
    );
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    const entry = try nestedAskProc(mem.wo());

    var machine = VM.init(domain, alloc, mem.rw());
    defer machine.deinit();
    try machine.setApply(myc.Port(u8, u8), u8, entry, .{ .token = 0x1234 });
    try machine.run(std.testing.io, .{ .steps = std.math.maxInt(u64) });

    // The nested callee is suspended: its caller's frame is live and owns the
    // callee's compiled handle.
    try std.testing.expectEqual(vmmod.Status.IO, machine.status);
    try std.testing.expectEqual(@as(usize, 1), machine.frames.items.len);

    machine.reset();
    try std.testing.expectEqual(vmmod.Status.RESET, machine.status);
    try std.testing.expectEqual(@as(usize, 0), machine.frames.items.len);
}

/// panicProc builds a Proc[AnyValue, Sum[]] whose body panics with its own
/// input. The declared out is the panic's bottom type, matching the body.
fn panicProc(wo: myc.WO) !myc.Proc(myc.AnyValue, myc.Sum(&.{})) {
    var b = myc.Builder.init(std.testing.allocator);
    defer b.deinit();
    _ = try b.panicOp(try b.input());
    return b.flushProc(myc.AnyValue, myc.Sum(&.{}), std.testing.io, wo);
}

test "panic faults the VM with its payload" {
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var tr = try Translator.init(
        std.testing.io,
        alloc,
        mem.rw(),
    );
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    const entry = try panicProc(mem.wo());

    // The payload is the input AnyValue itself: the fault carries it whole.
    const payload = try myc.AnyValue.init(u32, std.testing.io, mem.wo(), 42);
    var machine = VM.init(domain, alloc, mem.rw());
    defer machine.deinit();
    try machine.setApply(myc.AnyValue, myc.Sum(&.{}), entry, payload);
    try machine.run(std.testing.io, .{ .steps = 1000 });

    // A panic stops the VM without producing an output; the host reads the
    // payload from `fault` instead.
    try std.testing.expectEqual(vmmod.Status.FAULT, machine.status);
    const fault = machine.fault orelse return error.NoFault;
    try std.testing.expectEqual(payload._type.type2, fault._type.type2);
    try std.testing.expectEqual(
        @as(u32, 42),
        try myc.load(u32, std.testing.io, mem.ro(), .{ .cid = fault.ref.cid }),
    );
}

/// BraceOut is the result of a BRACE_APPLY over a Proc[..., Out]: case 0
/// holds the callee's result, case 1 the AnyValue a panic faulted with.
fn BraceOut(comptime Out: type) type {
    return myc.Sum(&.{ Out, myc.AnyValue });
}

/// braceOkProc builds Proc[u32, Sum[u32, AnyValue]] whose DATA holds a
/// Proc[u32, u32] returning its input; the body brace-applies it.
fn braceOkProc(wo: myc.WO) !myc.Proc(u32, BraceOut(u32)) {
    const alloc = std.testing.allocator;
    var ib = myc.Builder.init(alloc);
    defer ib.deinit();
    _ = try ib.input();
    const inner = try ib.flushProc(u32, u32, std.testing.io, wo);

    var b = myc.Builder.init(alloc);
    defer b.deinit();
    const P = myc.Product(&.{myc.Proc(u32, u32)});
    const v: P = .{ .data = .{ .@"0" = inner } };
    b.setData(try myc.AnyValue.init(P, std.testing.io, wo, v));
    const proc_node = try b.field(try b.data(), try b.sizeConst(0));
    _ = try b.braceApply(proc_node, try b.input());
    return b.flushProc(u32, BraceOut(u32), std.testing.io, wo);
}

test "brace_apply returns the callee's result as case 0" {
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var tr = try Translator.init(std.testing.io, alloc, mem.rw());
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    const entry = try braceOkProc(mem.wo());
    var machine = VM.init(domain, alloc, mem.rw());
    defer machine.deinit();
    try machine.setApply(u32, BraceOut(u32), entry, 0xBEEF);
    try machine.run(std.testing.io, .{ .steps = 1000 });

    try std.testing.expectEqual(vmmod.Status.HALT, machine.status);
    const got = try machine.output(BraceOut(u32));
    try std.testing.expectEqual(@as(u1, 0), got.tag);
    try std.testing.expectEqual(@as(u32, 0xBEEF), got.data);
}

/// bracePanicProc builds Proc[AnyValue, Sum[Sum[], AnyValue]] whose DATA
/// holds a Proc[AnyValue, Sum[]] panicking with its input; the body
/// brace-applies it, so the panic becomes case 1 with that input.
fn bracePanicProc(wo: myc.WO) !myc.Proc(myc.AnyValue, BraceOut(myc.Sum(&.{}))) {
    const alloc = std.testing.allocator;
    var ib = myc.Builder.init(alloc);
    defer ib.deinit();
    _ = try ib.panicOp(try ib.input());
    const inner = try ib.flushProc(myc.AnyValue, myc.Sum(&.{}), std.testing.io, wo);

    var b = myc.Builder.init(alloc);
    defer b.deinit();
    const P = myc.Product(&.{myc.Proc(myc.AnyValue, myc.Sum(&.{}))});
    const v: P = .{ .data = .{ .@"0" = inner } };
    b.setData(try myc.AnyValue.init(P, std.testing.io, wo, v));
    const proc_node = try b.field(try b.data(), try b.sizeConst(0));
    _ = try b.braceApply(proc_node, try b.input());
    return b.flushProc(myc.AnyValue, BraceOut(myc.Sum(&.{})), std.testing.io, wo);
}

test "brace_apply catches a panic as case 1" {
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var tr = try Translator.init(std.testing.io, alloc, mem.rw());
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    const entry = try bracePanicProc(mem.wo());
    const payload = try myc.AnyValue.init(u32, std.testing.io, mem.wo(), 42);
    var machine = VM.init(domain, alloc, mem.rw());
    defer machine.deinit();
    try machine.setApply(myc.AnyValue, BraceOut(myc.Sum(&.{})), entry, payload);
    try machine.run(std.testing.io, .{ .steps = 1000 });

    // The panic was caught: the VM halted normally and the output's case 1
    // carries the panic payload.
    try std.testing.expectEqual(vmmod.Status.HALT, machine.status);
    const got = try machine.output(BraceOut(myc.Sum(&.{})));
    try std.testing.expectEqual(@as(u1, 1), got.tag);
    const fault = got.field(1);
    try std.testing.expectEqual(payload._type.type2, fault._type.type2);
    try std.testing.expectEqual(payload.ref.cid, fault.ref.cid);
}

/// braceAskOkProc builds Proc[Port(u8,u8), Sum[u8, AnyValue]] whose DATA
/// holds a Proc[Port(u8,u8), u8] asking on its port; the body brace-applies
/// it, so a callee that suspends on IO and then completes normally returns
/// case 0.
fn braceAskOkProc(wo: myc.WO) !myc.Proc(myc.Port(u8, u8), BraceOut(u8)) {
    const alloc = std.testing.allocator;
    var ib = myc.Builder.init(alloc);
    defer ib.deinit();
    _ = try ib.ask(try ib.input(), try ib.bitArray(8, 7));
    const inner = try ib.flushProc(myc.Port(u8, u8), u8, std.testing.io, wo);

    var b = myc.Builder.init(alloc);
    defer b.deinit();
    const P = myc.Product(&.{myc.Proc(myc.Port(u8, u8), u8)});
    const v: P = .{ .data = .{ .@"0" = inner } };
    b.setData(try myc.AnyValue.init(P, std.testing.io, wo, v));
    const proc_node = try b.field(try b.data(), try b.sizeConst(0));
    _ = try b.braceApply(proc_node, try b.input());
    return b.flushProc(myc.Port(u8, u8), BraceOut(u8), std.testing.io, wo);
}

test "brace_apply returns case 0 after an IO suspension" {
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var tr = try Translator.init(std.testing.io, alloc, mem.rw());
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    const entry = try braceAskOkProc(mem.wo());
    var machine = VM.init(domain, alloc, mem.rw());
    defer machine.deinit();
    try machine.setApply(myc.Port(u8, u8), BraceOut(u8), entry, .{ .token = 0x1234 });

    const Handler = struct {
        fn ask(_: *anyopaque, x: u8) anyerror!u8 {
            return x + 1;
        }
    };
    const ioh = VM.IO(u8, u8){ .userdata = undefined, .ask = Handler.ask };

    const budget = vmmod.Cost{ .steps = std.math.maxInt(u64) };
    var nio: usize = 0;
    while (true) {
        try machine.run(std.testing.io, budget);
        if (machine.status != .IO) break;
        nio += 1;
        try machine.serveIOTyped(u8, u8, ioh);
    }

    try std.testing.expectEqual(vmmod.Status.HALT, machine.status);
    try std.testing.expectEqual(@as(usize, 1), nio);
    const got = try machine.output(BraceOut(u8));
    try std.testing.expectEqual(@as(u1, 0), got.tag);
    try std.testing.expectEqual(@as(u8, 8), got.data);
}

/// braceAskPanicProc builds Proc[Port(u8, AnyValue), Sum[Sum[], AnyValue]]
/// whose DATA holds a Proc[Port(u8, AnyValue), Sum[]] that asks on its port
/// and panics with the response; the body brace-applies it, so a panic after
/// an IO suspension becomes case 1 with the response as the payload.
fn braceAskPanicProc(wo: myc.WO) !myc.Proc(myc.Port(u8, myc.AnyValue), BraceOut(myc.Sum(&.{}))) {
    const alloc = std.testing.allocator;
    var ib = myc.Builder.init(alloc);
    defer ib.deinit();
    _ = try ib.panicOp(try ib.ask(try ib.input(), try ib.bitArray(8, 7)));
    const inner = try ib.flushProc(myc.Port(u8, myc.AnyValue), myc.Sum(&.{}), std.testing.io, wo);

    var b = myc.Builder.init(alloc);
    defer b.deinit();
    const P = myc.Product(&.{myc.Proc(myc.Port(u8, myc.AnyValue), myc.Sum(&.{}))});
    const v: P = .{ .data = .{ .@"0" = inner } };
    b.setData(try myc.AnyValue.init(P, std.testing.io, wo, v));
    const proc_node = try b.field(try b.data(), try b.sizeConst(0));
    _ = try b.braceApply(proc_node, try b.input());
    return b.flushProc(myc.Port(u8, myc.AnyValue), BraceOut(myc.Sum(&.{})), std.testing.io, wo);
}

test "brace_apply catches a panic after an IO suspension" {
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var tr = try Translator.init(std.testing.io, alloc, mem.rw());
    defer tr.deinit();
    const domain = vmmod.Domain{ .translator = &tr };

    const entry = try braceAskPanicProc(mem.wo());
    var machine = VM.init(domain, alloc, mem.rw());
    defer machine.deinit();
    try machine.setApply(myc.Port(u8, myc.AnyValue), BraceOut(myc.Sum(&.{})), entry, .{ .token = 0x1234 });

    const AskCtx = struct {
        sensor: myc.AnyValue,

        fn ask(ctx: *anyopaque, x: u8) anyerror!myc.AnyValue {
            _ = x;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.sensor;
        }
    };
    var ctx = AskCtx{ .sensor = try myc.AnyValue.init(u32, std.testing.io, mem.wo(), 7) };
    const ioh = VM.IO(u8, myc.AnyValue){ .userdata = &ctx, .ask = AskCtx.ask };

    const budget = vmmod.Cost{ .steps = std.math.maxInt(u64) };
    var nio: usize = 0;
    while (true) {
        try machine.run(std.testing.io, budget);
        if (machine.status != .IO) break;
        nio += 1;
        try machine.serveIOTyped(u8, myc.AnyValue, ioh);
    }

    // The resumed callee panicked; the brace caught it and the VM halted.
    try std.testing.expectEqual(vmmod.Status.HALT, machine.status);
    try std.testing.expectEqual(@as(usize, 1), nio);
    const got = try machine.output(BraceOut(myc.Sum(&.{})));
    try std.testing.expectEqual(@as(u1, 1), got.tag);
    try std.testing.expectEqual(
        @as(u32, 7),
        try myc.load(u32, std.testing.io, mem.ro(), .{ .cid = got.field(1).ref.cid }),
    );
}
