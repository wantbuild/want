//! LocalEval implements the compiler's MVM interface in-process: it drives
//! the mvm module directly. It is the Session-side default for compiles that
//! run in this process; the spore executor's RemoteEval routes each eval
//! through a cacheable mvm.eval child job instead.
const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");
const mvm_mod = @import("mvm");
const compiler = @import("compiler/compiler.zig");

/// LocalEval is stateless; every eval builds a short-lived VM over the store
/// the caller passes. An instance must outlive any MVM handle taken from it.
pub const LocalEval = struct {
    /// mvm returns the erased handle bound to this instance.
    pub fn mvm(self: *LocalEval) compiler.MVM {
        return .{ .data = @ptrCast(self), .vtable = &vtable };
    }

    const vtable = compiler.MVM.VTable{ .eval = evalImpl };

    fn evalImpl(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, lazy: myc.AnyLazy) anyerror!myc.AnyValue {
        _ = data;
        return mvm_mod.doEvalAny(io, alloc, ro, wo, lazy);
    }
};

test {
    std.testing.refAllDecls(@This());
}
