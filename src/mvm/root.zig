const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");

pub const vmmod = @import("vm.zig");
pub const Domain = vmmod.Domain;
pub const VM = vmmod.VM;
pub const Status = vmmod.Status;
pub const Cost = vmmod.Cost;

/// Accels declares the canonical accelerator procs (value types, Proc types,
/// and program builders). Program producers use it to emit the exact programs
/// the VM accelerates.
pub const Accels = @import("accelerators.zig").Accels;

pub fn doApply(
    comptime In: type,
    comptime Out: type,
    io: std.Io,
    alloc: std.mem.Allocator,
    src: stores.RO,
    dst: stores.WO,
    proc: myc.Proc(In, Out),
    input: In,
) anyerror!Out {
    var s = stores.OverlayROWO{ .src = src, .dst = dst };
    var d = try Domain.init(io, alloc, s.rw());
    defer d.deinit();

    var vm = VM.init(d, alloc, s.rw());
    defer vm.deinit();
    try vm.setApply(In, Out, proc, input);

    const budget = Cost.max();
    while (vm.status == .RUNNING) {
        try vm.run(io, budget);
    }

    if (vm.status == .IO) return error.IONotSetup;
    return vm.output(Out);
}

pub fn doEval(
    comptime Out: type,
    io: std.Io,
    alloc: std.mem.Allocator,
    src: stores.RO,
    dst: stores.WO,
    lazy: myc.Lazy(Out),
) anyerror!Out {
    var s = stores.OverlayROWO{ .src = src, .dst = dst };
    var d = try Domain.init(io, alloc, s.rw());
    defer d.deinit();

    var vm = VM.init(d, alloc, s.rw());
    defer vm.deinit();
    try vm.setEval(Out, lazy);

    const budget = Cost.max();
    while (vm.status == .RUNNING) {
        try vm.run(io, budget);
    }

    if (vm.status == .IO) return error.IONotSetup;
    return vm.output(Out);
}

/// doEvalAny is doEval for a type-erased Lazy. The output descriptor travels
/// with the lazy, and the result is returned as an AnyValue: a Lazy whose
/// output is AnyValue yields the boxed value it produced, and any other
/// output is boxed under the lazy's output descriptor.
pub fn doEvalAny(
    io: std.Io,
    alloc: std.mem.Allocator,
    src: stores.RO,
    dst: stores.WO,
    lazy: myc.AnyLazy,
) anyerror!myc.AnyValue {
    var s = stores.OverlayROWO{ .src = src, .dst = dst };
    var d = try Domain.init(io, alloc, s.rw());
    defer d.deinit();

    var vm = VM.init(d, alloc, s.rw());
    defer vm.deinit();
    try vm.setEvalAny(lazy);

    const budget = Cost.max();
    while (vm.status == .RUNNING) {
        try vm.run(io, budget);
    }

    if (vm.status == .IO) return error.IONotSetup;
    // outputAny would pop the abandoned (faulting) program's stack; report
    // the fault itself, matching doApply/doEval.
    if (vm.status == .FAULT) return error.Faulted;
    return vm.outputAny(io, lazy.out);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("test.zig");
    _ = @import("vm_test.zig");
    _ = @import("accelerators_test.zig");
}
