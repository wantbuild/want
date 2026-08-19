const std = @import("std");
const sys = @import("../../sys/root.zig");
const myc = @import("mycelium");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const mvm = @import("mvm");

const identity_cid = blk: {
    @setEvalBranchQuota(2_000_000);
    break :blk stores.hash("mvm.identity");
};

/// NSEntry maps a symbol in a namespace to its value.
pub const NSEntry = zigcelium.assertType(struct {
    key: myc.String,
    value: myc.AnyValue,
});

/// NS is a marshallable namespace: a list of key/value entries, the same
/// representation the spore Builder produces.
pub const NS = myc.List(zigcelium.typeOfMarshal(NSEntry));

pub const Task = struct {
    /// main is a mycelium.Proc[NS, AnyValue]
    main: myc.Proc(myc.String, myc.AnyValue),
    /// env is used to specify the env that is passed to the mvm.
    env: NS,
};

/// ApplyTask is the input to the mvm.apply op: a Proc to run and the
/// namespace it is applied to.
pub const ApplyTask = struct {
    main: myc.Proc(anyopaque, anyopaque),
    ns: NS,
};

pub const Executor = struct {
    pub const op_names = [_][]const u8{
        "mvm.run",
        "mvm.identity",
        "mvm.apply",
    };

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myc.String)) !void {
        for (op_names) |name| {
            try out.append(try zigcelium.marshal([]const u8, io, s, name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !sys.Result {
        _ = self;
        if (task.op_name.ref.cid == identity_cid) {
            return .{ .ok = task.input };
        }
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{.{ "apply", "mvm.apply", ApplyTask }},
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .apply => |t| apply(jc, alloc, t),
        };
    }
};

/// apply runs the mycelium VM on `t.main` with the namespace `t.ns` as its
/// input, syncing the result back into the job store.
fn apply(jc: *sys.JobCtx, alloc: std.mem.Allocator, t: ApplyTask) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();
    const wo = jc.store.wo();

    const args = try zigcelium.makeAnyValue(NS, io, wo, t.ns);

    var vm_state = mvm.VM.init(alloc, io, ro);
    defer vm_state.deinit();
    const result = try vm_state.apply(ro, t.main, args);
    try result.sync(io, alloc, vm_state.store(), wo);
    return .{ .ok = result };
}

/// spawn marshals an mvm.apply task into `wo` and schedules it as a root job.
pub fn spawn(
    io: std.Io,
    bsys: *sys.System,
    ro: stores.RO,
    wo: stores.WO,
    x: ApplyTask,
) !struct { sys.FQJobID, *sys.Job } {
    const task = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, wo, "mvm.apply"),
        .input = try zigcelium.makeAnyValue(ApplyTask, io, wo, x),
    };
    return try bsys.spawn(ro, task);
}

test "mvm.apply Task marshals and unmarshals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    // Build a tiny namespace with one entry.
    const entry = NSEntry{
        .key = try myc.String.init(std.testing.io, store.wo(), "x"),
        .value = try zigcelium.makeAnyValue(u8, std.testing.io, store.wo(), @as(u8, 7)),
    };
    var entries = [_]NSEntry{entry};
    const ns = try zigcelium.marshal([]NSEntry, std.testing.io, store.wo(), entries[0..]);

    // Build a Proc value referencing an (empty) program.
    var builder = myc.ProgBuilder.init(alloc);
    defer builder.deinit();
    const prog_data = myc.AnyValue{ ._type = .{ .type2 = myc.Type2.Opaque, .ref = .{ .cid = 0 } }, .ref = .{ .cid = 0 } };
    const prog = try builder.flush(std.testing.io, store.wo(), prog_data);
    const main = myc.Proc(anyopaque, anyopaque){ .prog = prog };

    const task = ApplyTask{ .main = main, .ns = ns };
    const av = try zigcelium.makeAnyValue(ApplyTask, std.testing.io, store.wo(), task);
    const got = try zigcelium.unwrapAnyValue(ApplyTask, std.testing.io, alloc, store.ro(), av);

    try std.testing.expectEqual(main.prog.ref.cid, got.main.prog.ref.cid);
    try std.testing.expectEqual(ns.ref.cid, got.ns.ref.cid);
}
