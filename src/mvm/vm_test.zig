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
