const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");

pub const VM = @import("vm.zig").VM;
pub const StepResult = @import("vm.zig").StepResult;
pub const Prog = @import("vm.zig").Prog;
pub const IOHandler = @import("io.zig").IOHandler;
pub const InteractFn = @import("io.zig").InteractFn;
pub const accelerators = @import("accelerators.zig");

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
    return doApplyIO(In, Out, io, alloc, src, dst, proc, input, null);
}

pub fn doApplyIO(
    comptime In: type,
    comptime Out: type,
    io: std.Io,
    alloc: std.mem.Allocator,
    src: stores.RO,
    dst: stores.WO,
    proc: myc.Proc(In, Out),
    input: In,
    handler: ?IOHandler,
) anyerror!Out {
    var vm = VM.init(alloc, io, src);
    defer vm.deinit();
    vm.io_handler = handler;
    try vm.setApply(In, Out, proc, input);
    while (true) {
        const step_res = try vm.step(1000);
        if (step_res.is_halted) break;
    }
    return vm.getResult(Out, dst);
}

pub fn doEval(
    comptime Out: type,
    io: std.Io,
    alloc: std.mem.Allocator,
    src: stores.RO,
    dst: stores.WO,
    lazy: myc.Lazy(Out),
) anyerror!Out {
    var vm = VM.init(alloc, io, src);
    defer vm.deinit();
    try vm.setEval(Out, lazy);
    while (true) {
        const step_res = try vm.step(1000);
        if (step_res.is_halted) break;
    }
    return vm.getResult(Out, dst);
}

/// doEvalAny is doEval for a dynamically-typed Lazy AnyValue: the lazy's own
/// descriptor supplies the output type, and the result is returned as an
/// AnyValue of that type (synced into dst).
pub fn doEvalAny(
    io: std.Io,
    alloc: std.mem.Allocator,
    src: stores.RO,
    dst: stores.WO,
    lazy: myc.AnyValue,
) anyerror!myc.AnyValue {
    var vm = VM.init(alloc, io, src);
    defer vm.deinit();
    try vm.setEvalAny(lazy);
    while (true) {
        const step_res = try vm.step(1000);
        if (step_res.is_halted) break;
    }
    return vm.getResult(myc.AnyValue, dst);
}

pub const do_apply = doApply;
pub const do_eval = doEval;

test {
    std.testing.refAllDecls(@This());
    _ = @import("vm_test.zig");
    _ = @import("accelerators_test.zig");
}
