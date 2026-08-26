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
/// input, syncing the result back into the job store. The VM's IOHandler is
/// built from `jc` + its System, so `interact` can spawn sub-jobs.
fn apply(jc: *sys.JobCtx, alloc: std.mem.Allocator, t: ApplyTask) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();
    const wo = jc.store.wo();

    const args = try zigcelium.makeAnyValue(NS, io, wo, t.ns);

    var vm_state = mvm.VM.init(alloc, io, ro);
    defer vm_state.deinit();
    vm_state.io_handler = .{ .ctx = jc, .interact = interactFn };
    const result = try vm_state.apply(ro, t.main, args);
    try result.sync(io, alloc, vm_state.reader(), wo);
    return .{ .ok = result };
}

/// interactFn is the IOHandler callback built from a JobCtx + System. Only
/// the sys port is supported for now: the value is a marshalled Task, which
/// is spawned and awaited, and the result is written into the store. Any
/// other port (stdin/stdout/etc.) is an error until the linux executor wires
/// it up.
fn interactFn(ctx: *anyopaque, port: myc.Port(void, void), value: myc.AnyValue, store: stores.RW) anyerror!myc.AnyValue {
    const jc: *sys.JobCtx = @ptrCast(@alignCast(ctx));
    const system = jc.job.system;
    const p = system.get_port(port) orelse return error.UnknownPort;
    if (p != .sys) return error.UnsupportedPort;

    const task = try zigcelium.unwrapAnyValue(sys.Task, jc.io, jc.allocator, store.ro(), value);
    const id = try jc.spawn(task);
    const child = try jc.job.getChild(id);
    try child.start();
    const result = try child.await();
    return switch (result) {
        .ok => |ok| blk: {
            // The child's result lives in the shared system store; copy it
            // into the VM's store so the response is readable from there.
            try ok.sync(jc.io, jc.allocator, jc.store.ro(), store.wo());
            break :blk ok;
        },
        .err => error.TaskFailed,
    };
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

test "mvm.apply interact spawns and awaits a sys task" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // The task the program spawns: mvm.identity returns its input (42).
    const task = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, rw.wo(), "mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 42)),
    };
    const MarshalTask = zigcelium.typeOfMarshal(sys.Task);
    const mt = try zigcelium.marshal(sys.Task, io, rw.wo(), task);

    // Program data = Product[Port, MarshalTask]; body =
    // INTERACT(field(data, 0), field(data, 1)) on the sys port.
    const DataT = myc.Product(&.{ myc.Port(void, void), MarshalTask });
    const data_v: DataT = .{ .data = .{
        .@"0" = myc.Port(void, void){ .token = 0 }, // the sys port
        .@"1" = mt,
    } };
    const data_av = try myc.AnyValue.init(DataT, io, rw.wo(), data_v);

    var b = myc.ProgBuilder.init(alloc);
    defer b.deinit();
    const data = try b.data();
    const z = try b.imm(8, 0);
    const o = try b.imm(8, 1);
    const port_node = try b.field(data, z);
    const task_node = try b.field(data, o);
    _ = try b.interact(port_node, task_node);
    const prog = try b.flush(io, rw.wo(), data_av);

    const ns = try zigcelium.marshal([]NSEntry, io, rw.wo(), &.{});
    const apply_task = ApplyTask{ .main = myc.Proc(anyopaque, anyopaque){ .prog = prog }, .ns = ns };
    const stask = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, rw.wo(), "mvm.apply"),
        .input = try zigcelium.makeAnyValue(ApplyTask, io, rw.wo(), apply_task),
    };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };
    const value = try zigcelium.unwrapAnyValue(u8, io, alloc, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 42), value);
}
