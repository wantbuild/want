const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");

const vm = @import("vm.zig");
const bc = @import("bytecode.zig");
const Translator = @import("Translator.zig");
const accels = @import("accelerators.zig");

const Bit = accels.Bit;
const Bit2 = accels.Bit2;
const AddIn = accels.AddIn;
const Kind = accels.Kind;

/// runAccelerated applies `kind`'s canonical proc to `input` through a fresh
/// domain with the accelerators installed, and requires that the canonical
/// proc resolved to its native STF rather than to the interpreter.
fn runAccelerated(comptime In: type, comptime Out: type, set: *const accels.Set, kind: Kind, input: In) !Out {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var domain = try vm.Domain.init(io, alloc, mem.rw());
    defer domain.deinit();

    const acc = set.get(kind);
    var machine = vm.VM.init(domain, alloc, mem.rw());
    defer machine.deinit();
    try machine.setApply(In, Out, .{ .prog = acc.prog }, input);
    try std.testing.expectEqual(acc.stf, machine.next.stf);
    try machine.run(io, vm.Cost.max());
    return machine.output(Out);
}

test "bit accelerators match their truth tables" {
    const io = std.testing.io;
    const set = try accels.Set.build(io, stores.Null.wo());

    const cases = [_]struct { kind: Kind, a: Bit, b: Bit, want: Bit }{
        .{ .kind = .xor, .a = false, .b = false, .want = false },
        .{ .kind = .xor, .a = true, .b = false, .want = true },
        .{ .kind = .xor, .a = false, .b = true, .want = true },
        .{ .kind = .xor, .a = true, .b = true, .want = false },
        .{ .kind = .orr, .a = false, .b = false, .want = false },
        .{ .kind = .orr, .a = true, .b = false, .want = true },
        .{ .kind = .orr, .a = false, .b = true, .want = true },
        .{ .kind = .orr, .a = true, .b = true, .want = true },
        .{ .kind = .aand, .a = false, .b = false, .want = false },
        .{ .kind = .aand, .a = true, .b = false, .want = false },
        .{ .kind = .aand, .a = false, .b = true, .want = false },
        .{ .kind = .aand, .a = true, .b = true, .want = true },
    };
    for (cases) |c| {
        const input: Bit2 = .{ .data = .{ .@"0" = c.a, .@"1" = c.b } };
        const got = try runAccelerated(Bit2, Bit, &set, c.kind, input);
        try std.testing.expectEqual(c.want, got);
    }
}

test "add32 accelerator wraps like the full adder" {
    const io = std.testing.io;
    const set = try accels.Set.build(io, stores.Null.wo());

    const cases = [_][2]u32{
        .{ 1, 2 },
        .{ 0, 0 },
        .{ 0xFFFF_FFFF, 1 },
        .{ 0xFFFF_FFFF, 0xFFFF_FFFF },
        .{ 0x8000_0000, 0x8000_0000 },
        .{ 0x1234_5678, 0x8765_4321 },
    };
    for (cases) |c| {
        const input: AddIn = .{ .data = .{ .@"0" = c[0], .@"1" = c[1] } };
        const got = try runAccelerated(AddIn, u32, &set, .add32, input);
        try std.testing.expectEqual(c[0] +% c[1], got);
    }
}

test "domain installs each canonical proc as an accelerator" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const set = try accels.Set.build(io, stores.Null.wo());
    var domain = try vm.Domain.init(io, alloc, mem.rw());
    defer domain.deinit();

    for (&set.entries) |*acc| {
        const got = domain.translator.accels.get(.{ .prog = acc.prog.ref.cid, .in = acc.in.ref.cid, .out = acc.out.ref.cid }) orelse
            return error.MissingAccelerator;
        try std.testing.expectEqual(acc.stf, got.stf);
    }
}

/// expectDecl checks that a public Accels declaration builds exactly the
/// program and descriptors of the installed accelerator: what a program
/// producer emits via `mvm.Accels` is what the VM accelerates.
fn expectDecl(comptime A: type, io: std.Io, set: *const accels.Set) !void {
    const wo = stores.Null.wo();
    const proc_ty = try A.ProcType.mtype();
    const prog = try A.build(io, wo);
    const acc = set.get(A.kind);
    try std.testing.expectEqual(acc.prog.ref.cid, prog.ref.cid);
    try std.testing.expectEqual(acc.in.ref.cid, proc_ty.proc.in.ref.cid);
    try std.testing.expectEqual(acc.out.ref.cid, proc_ty.proc.out.ref.cid);
}

test "Accels declarations build the accelerated programs" {
    const io = std.testing.io;
    const set = try accels.Set.build(io, stores.Null.wo());
    try expectDecl(accels.Accels.xor, io, &set);
    try expectDecl(accels.Accels.orr, io, &set);
    try expectDecl(accels.Accels.aand, io, &set);
    try expectDecl(accels.Accels.add32, io, &set);
}

/// runInterpreted applies the same canonical proc in a domain with no
/// accelerators installed, so the program is compiled and interpreted.
fn runInterpreted(comptime In: type, comptime Out: type, kind: Kind, input: In) !Out {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    // Materialize the canonical program blobs so the interpreter can load
    // them; the accelerator fingerprints are unchanged (content-addressed).
    const local = try accels.Set.build(io, mem.wo());
    const acc = local.get(kind);

    var tr = try Translator.init(io, alloc, mem.rw());
    defer tr.deinit();
    const domain = vm.Domain{ .translator = &tr };

    var machine = vm.VM.init(domain, alloc, mem.rw());
    defer machine.deinit();
    try machine.setApply(In, Out, .{ .prog = acc.prog }, input);
    try std.testing.expectEqual(&bc.Func.run, machine.next.stf);
    try machine.run(io, vm.Cost.max());
    return machine.output(Out);
}

test "interpreted canonical procs agree with the accelerators" {
    const io = std.testing.io;
    const set = try accels.Set.build(io, stores.Null.wo());

    const bit_cases = [_]struct { kind: Kind, a: Bit, b: Bit }{
        .{ .kind = .xor, .a = false, .b = false },
        .{ .kind = .xor, .a = true, .b = true },
        .{ .kind = .orr, .a = true, .b = false },
        .{ .kind = .aand, .a = true, .b = true },
    };
    for (bit_cases) |c| {
        const input: Bit2 = .{ .data = .{ .@"0" = c.a, .@"1" = c.b } };
        const native = try runAccelerated(Bit2, Bit, &set, c.kind, input);
        const interp = try runInterpreted(Bit2, Bit, c.kind, input);
        try std.testing.expectEqual(native, interp);
    }

    const add_cases = [_][2]u32{
        .{ 1, 2 },
        .{ 0xFFFF_FFFF, 1 },
        .{ 0x8000_0000, 0x8000_0000 },
    };
    for (add_cases) |c| {
        const input: AddIn = .{ .data = .{ .@"0" = c[0], .@"1" = c[1] } };
        const native = try runAccelerated(AddIn, u32, &set, .add32, input);
        const interp = try runInterpreted(AddIn, u32, .add32, input);
        try std.testing.expectEqual(native, interp);
        try std.testing.expectEqual(c[0] +% c[1], interp);
    }
}
