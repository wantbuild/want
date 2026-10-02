const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const mvm = @import("mvm");

/// NSEntry maps a symbol in a namespace to its value.
pub const NSEntry = zigcelium.assertType(struct {
    key: myc.String,
    value: myc.AnyValue,
});

/// ns_marshaller keeps the namespace boundary types plain: NSEntry marshals
/// as a plain Product so it matches the spore stdlib's ns.NS
/// (`(#List (#Product String AnyValue))`) exactly. The annotate-always
/// default would wrap entries in a Distinct mark the spore side does not
/// declare.
pub const ns_marshaller: zigcelium.Marshaller = .{ .do_not_annotate = &.{NSEntry} };

/// NS is a marshallable namespace: a list of key/value entries, the same
/// representation the spore Session produces.
pub const NS = myc.List(ns_marshaller.typeOfMarshal(NSEntry));

pub const Task = struct {
    /// main is a mycelium.Proc[NS, AnyValue]
    main: myc.Proc(myc.String, myc.AnyValue),
    /// env is used to specify the env that is passed to the mvm.
    env: NS,
};

/// ApplyTask is the input to the mvm.apply op: a Proc (as an AnyValue) to run
/// and the AnyValue it is applied to. `main` must be a Proc value whose type
/// descriptor carries its In/Out types (checked at the top of the executor);
/// `input` is the marshalled value the Proc receives as its argument, unwrapped
/// when main is called. When `flatten_anyvalue` is true (valid only for a Proc
/// whose output is an AnyValue) the op returns the inner AnyValue directly
/// rather than wrapping the Proc's result a second time.
pub const ApplyTask = struct {
    main: myc.AnyValue,
    input: myc.AnyValue,
    /// 1 to flatten an AnyValue output (valid only for a Proc whose output is
    /// an AnyValue); 0 to leave the output as-is. A u1 rather than a bool so
    /// the struct is marshallable.
    flatten_anyvalue: u1 = 0,
};

/// JobResult is the outcome of a finished child job: the value the op produced
/// (ok) or a marshalled application error (err).
pub const JobResult = union(enum) {
    ok: myc.AnyValue,
    err: myc.AnyValue,
};

/// JobState describes a child job as seen by a VM program: still running, or
/// finished with a result. A job waiting in the queue is reported as running,
/// because it is admitted and not done yet.
pub const JobState = union(enum) {
    running: void,
    done: JobResult,
};

/// SpawnReq is a job port spawn request: the child's resource ceiling plus the
/// plain `sys.Task` Product (task_marshaller never annotates sys.Task),
/// matching build.sp's spawn shape.
pub const SpawnReq = struct {
    limits: sys.Resources,
    task: sys.Task,
};

/// JobReq is the job port's motor: what a VM program asks the host to do.
/// `spawn` carries a SpawnReq; `inspect` and `awaitAny` operate on the 32-bit
/// child job index (`sys.Ctx.JobID`). `limits` takes no payload and asks for the
/// requesting job's own spawn-time ceiling.
pub const JobReq = union(enum) {
    spawn: SpawnReq,
    inspect: sys.Ctx.JobID,
    awaitAny: []const sys.Ctx.JobID,
    limits: void,
};

/// JobResp is the job port's sensor: the host's response. The active case
/// mirrors the request that produced it.
pub const JobResp = union(enum) {
    spawned: sys.Ctx.JobID,
    inspected: JobState,
    awaited: sys.Ctx.JobID,
    limits: sys.Resources,
};

pub const OP_RUN = "mvm.run";

pub const Executor = struct {
    state_dir: std.Io.Dir,

    pub fn init(state_dir: std.Io.Dir) Executor {
        return .{ .state_dir = state_dir };
    }

    pub const op_names = [_][]const u8{
        OP_RUN,
        "mvm.identity",
        "mvm.apply",
    };

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myccanon.SmallString)) !void {
        _ = io;
        _ = s;
        for (op_names) |name| {
            try out.append(try myccanon.SmallString.init(name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.Ctx, task: sys.Task) !sys.Result {
        _ = self;
        // Copy the packed field out before slicing: a pointer into the packed
        // Task cannot coerce to a normal pointer in Zig 0.17.
        const op_name = task.op_name;
        if (std.mem.eql(u8, op_name.str(), "mvm.identity")) {
            return .{ .ok = .{ .value = task.input } };
        }
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{
                .{ "run", OP_RUN, RunTask },
                .{ "apply", "mvm.apply", ApplyTask },
            },
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .run => |t| run(jc, alloc, t),
            .apply => |t| apply(jc, alloc, t),
        };
    }
};

/// RunTask is the input to the mvm.run op: a Proc (as an AnyValue) applied
/// to `env`, the namespace it runs against (e.g. a build context: the
/// well-known ports plus the target's input tree). Both fields are
/// pre-marshalled values so their descriptors are carried exactly: the
/// build driver builds the env with the canonical ns.NS descriptor and the
/// main proc with its compiled Proc descriptor. When the Proc's declared
/// output is AnyValue (a build do proc's is: `Proc build.Ctx build.FS`
/// compiles against the permissive Work shape), the op returns the value
/// the output cell references directly rather than wrapping it a second
/// time.
pub const RunTask = struct {
    main: myc.AnyValue,
    env: myc.AnyValue,
};

/// run applies `t.main` (a Proc given as an AnyValue) to `t.env` (the
/// namespace the proc runs against), returning the result. The VM's
/// IOHandler is built from `jc` + its System, so the proc's ports (sys,
/// stdin, stdout, ...) resolve: a do proc can spawn sub-jobs and write to
/// the host's streams.
fn run(jc: *sys.Ctx, alloc: std.mem.Allocator, t: RunTask) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();

    // `main` must be a Proc value; its type descriptor carries the Proc's
    // In/Out types.
    if (t.main._type.type2.code != .PROC) return error.NotAProc;
    var ht = try myc.ManagedType.init(io, std.heap.page_allocator, ro, t.main._type);
    defer ht.deinit();
    const pd = switch (ht.x) {
        .proc => |p| p,
        else => return error.NotAProc,
    };

    // The env's descriptor must match the Proc's declared input type. A
    // Proc whose input is an AnyValue accepts any marshalled value.
    if (pd.in.type2.code != .ANY_VALUE and !sameType(t.env._type, pd.in)) return error.InputTypeMismatch;

    // An AnyValue output (the permissive Work shape) flattens: the result
    // is the value the output cell references, not the cell itself.
    const flatten: u1 = if (pd.out.type2.code == .ANY_VALUE) 1 else 0;
    return runProc(jc, alloc, t.main, t.env, flatten);
}

/// apply runs the mycelium VM on `t.main` (a Proc given as an AnyValue) with
/// `t.input` as its argument, syncing the result back into the job store. The
/// VM's IOHandler is built from `jc` + its System, so `interact` can spawn
/// sub-jobs.
fn apply(jc: *sys.Ctx, alloc: std.mem.Allocator, t: ApplyTask) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();

    // `main` must be a Proc value; its type descriptor carries the Proc's
    // In/Out types.
    if (t.main._type.type2.code != .PROC) return error.NotAProc;
    var ht = try myc.ManagedType.init(io, std.heap.page_allocator, ro, t.main._type);
    defer ht.deinit();
    const pd = switch (ht.x) {
        .proc => |p| p,
        else => return error.NotAProc,
    };
    const in_at = pd.in;
    const out_at = pd.out;

    // flatten_anyvalue is only meaningful for a Proc whose output is an
    // AnyValue; fail immediately otherwise.
    if (t.flatten_anyvalue == 1 and out_at.type2.code != .ANY_VALUE) return error.FlattenRequiresAnyValueOutput;

    // The input's descriptor must match the Proc's declared input type. A Proc
    // whose input is an AnyValue accepts any marshalled value (it is used as
    // the argument directly).
    if (in_at.type2.code != .ANY_VALUE and !sameType(t.input._type, in_at)) return error.InputTypeMismatch;

    return runProc(jc, alloc, t.main, t.input, t.flatten_anyvalue);
}

/// runProc boots the VM on `proc` (a Proc AnyValue whose In/Out have already
/// been type-checked by the caller) with `input` as its argument and steps it
/// to halt, syncing the result into the job store. A PANIC fault returns the
/// faulting value (wrapped in an AnyValue) as the job's err, keeping the
/// fault distinguishable from a result. When `flatten` is set (only valid
/// for a Proc whose output is an AnyValue) the result unwraps the inner
/// AnyValue: the Proc's output cell is replaced by the value it references.
fn runProc(jc: *sys.Ctx, alloc: std.mem.Allocator, proc: myc.AnyValue, input: myc.AnyValue, flatten: u1) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();
    const wo = jc.store.wo();

    // The Proc value's data is the AnyProg it runs; read it generically and
    // apply it to the (already type-checked) input.
    const prog = try myc.load(myc.AnyProg, io, ro, .{ .cid = proc.ref.cid });
    const p = myc.Proc(myc.AnyValue, myc.AnyValue){ .prog = prog };

    // Run the VM directly so a PANIC fault is distinguishable: record the
    // faulting value (wrapped in an AnyValue) as the job's err, letting a test
    // runner classify the test as failed with that payload.
    var vm_state = mvm.VM.init(alloc, io, ro);
    defer vm_state.deinit();
    vm_state.io_handler = .{ .ctx = jc, .interact = interactFn };
    try vm_state.setApply(myc.AnyValue, myc.AnyValue, p, input);
    while (true) {
        const step_res = try vm_state.step(1000);
        if (step_res.is_halted) break;
    }
    var result = vm_state.getResult(myc.AnyValue, wo) catch |e| switch (e) {
        error.Panic => {
            const fv = vm_state.getFaultValue() orelse return e;
            try fv.sync(io, alloc, vm_state.reader(), wo);
            return .{ .err = fv };
        },
        else => return e,
    };

    // flatten (set by the caller for a Proc with an AnyValue output): when
    // the result is still an AnyValue cell, return the value it references
    // directly instead of the cell itself. The VM may already have resolved
    // the output to its concrete value (e.g. the built FS), which is
    // returned as-is.
    if (flatten == 1 and result._type.type2.code == .ANY_VALUE) {
        const inner = try myc.load(myc.AnyValue, io, vm_state.reader(), myc.Ref(myc.AnyValue){ .cid = result.ref.cid });
        try inner.sync(io, alloc, vm_state.reader(), wo);
        result = inner;
    }
    return .{ .ok = .{ .value = result } };
}

/// sameType reports whether two AnyType descriptors name the same type, by
/// their static type code and payload. (Content-address refs are ignored, so
/// the same type re-posted in the store still matches.)
fn sameType(a: myc.AnyType, b: myc.AnyType) bool {
    return a.type2.code == b.type2.code and a.type2.data == b.type2.data;
}

/// makeProcValueAt builds a Proc value (as an AnyValue) with the given input and
/// output type descriptors around `anyprog`, mirroring spore's makeProcValue.
fn makeProcValueAt(io: std.Io, wo: stores.WO, in_at: myc.AnyType, out_at: myc.AnyType, anyprog: myc.AnyProg) !myc.AnyValue {
    const proc_at = try myc.AnyType.init(myc.ProcType, io, wo, .{ .in = in_at, .out = out_at });
    const PT = myc.Proc(anyopaque, anyopaque);
    const val = PT{ .prog = anyprog };
    // The value blob is keyed by the cid of posting the value's type
    // descriptor (values.storeKey), matching the erased sync's recovery.
    const cid = try wo.post(io, proc_at.ref.cid, std.mem.asBytes(&val)[0 .. myc.ANY_PROG_BITS / 8]);
    return .{ ._type = proc_at, .ref = .{ .cid = cid } };
}

/// interactFn is the IOHandler callback built from a Ctx + System. The sys
/// (job) port's motor is a JobReq TaggedUnion and its sensor a JobResp
/// TaggedUnion: spawn(Task) -> JobID, inspect(JobID) -> JobState,
/// awaitAny(List[JobID]) -> JobID, all on the 32-bit child job index, and
/// limits() -> Resources, the requesting job's own ceiling.
/// The stdin/stdout/stderr ports carry the host file they read from/write to
/// (interning the port resolves it to the file): stdout/stderr write value's
/// bytes to the file (returning Unit) and stdin reads a chunk from the file
/// and returns it as a String. Any other port (a worktree/host-path port, &c)
/// is an error until another executor wires it up.
fn interactFn(ctx: *anyopaque, port: myc.Port(void, void), value: myc.AnyValue, store: stores.RW) anyerror!myc.AnyValue {
    const jc: *sys.Ctx = @ptrCast(@alignCast(ctx));
    const io = jc.io;
    const system = jc.system();
    const p = system.get_port(port) orelse return error.UnknownPort;
    return switch (p) {
        .sys => sys_blk: {
            var arena = std.heap.ArenaAllocator.init(jc.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();

            // The motor is a JobReq TaggedUnion: spawn/inspect/awaitAny/limits,
            // dispatched by its active case. The spore side uncrafts the Task
            // to its plain Product before the request, matching sys.Task
            // (task_marshaller never annotates it).
            const req = try exec_root.task_marshaller.unwrapAnyValue(JobReq, io, alloc, store.ro(), value);
            break :sys_blk switch (req) {
                .spawn => |spawn_req| spawn_blk: {
                    // The marshalled task's value blobs live in the VM's
                    // writable store, while the type descriptors it references
                    // were posted at compile time into the shared system store.
                    // Overlay the two and copy the request into the shared
                    // store before spawning, so the child job can unmarshal
                    // its input (content-addressed and idempotent).
                    var overlay = stores.OverlayRO{ .a = store.ro(), .b = jc.store.ro() };
                    try value.sync(io, alloc, overlay.ro(), jc.store.wo());
                    const id = try jc.spawn(spawn_req.task, spawn_req.limits);
                    try jc.start(id);
                    break :spawn_blk try exec_root.task_marshaller.makeAnyValue(JobResp, io, store.wo(), .{ .spawned = id });
                },
                .inspect => |id| inspect_blk: {
                    const info = try jc.inspect(id);
                    // A queued child is not done yet, so VM programs see it as
                    // running: the wasm guest protocol has no queued state.
                    const state: JobState = switch (info.state) {
                        .spawned, .queued, .running => .running,
                        .done => |d| done_blk: {
                            const res = d.result catch |e| return e;
                            const result: JobResult = switch (res) {
                                .ok => |ok| ok_blk: {
                                    // Make the result readable to the VM.
                                    // `store` is the VM's read-through writable
                                    // view, so this copies only blobs the VM
                                    // reader cannot already see.
                                    try ok.value.sync(io, alloc, jc.store.ro(), store.wo());
                                    break :ok_blk .{ .ok = ok.value };
                                },
                                .err => |v| err_blk: {
                                    try v.sync(io, alloc, jc.store.ro(), store.wo());
                                    break :err_blk .{ .err = v };
                                },
                            };
                            break :done_blk .{ .done = result };
                        },
                    };
                    break :inspect_blk try exec_root.task_marshaller.makeAnyValue(JobResp, io, store.wo(), .{ .inspected = state });
                },
                .awaitAny => |ids| await_blk: {
                    const id = try jc.awaitAny(ids);
                    break :await_blk try exec_root.task_marshaller.makeAnyValue(JobResp, io, store.wo(), .{ .awaited = id });
                },
                .limits => limits_blk: {
                    // The caller's own spawn-time ceiling, so a child spawned
                    // with it inherits the parent's limit unchanged.
                    break :limits_blk try exec_root.task_marshaller.makeAnyValue(JobResp, io, store.wo(), .{ .limits = jc.limits });
                },
            };
        },
        .stdout => |w| writeOutput(io, w, jc, store, value),
        .stderr => |w| writeOutput(io, w, jc, store, value),
        .stdin => |r| blk: {
            var buf: [4096]u8 = undefined;
            const n = r.readSliceShort(&buf) catch 0;
            break :blk try zigcelium.makeAnyValue([]const u8, io, store.wo(), buf[0..n]);
        },
        else => error.UnsupportedPort,
    };
}

/// writeOutput decodes `value` (a marshalled String/List[Byte]) and writes its
/// bytes to `dst`, returning a marshalled Unit. The writer may buffer, so the
/// bytes are flushed through to the underlying file before returning.
fn writeOutput(io: std.Io, dst: *std.Io.Writer, jc: *sys.Ctx, store: stores.RW, value: myc.AnyValue) anyerror!myc.AnyValue {
    if (value._type.type2.code != myc.TypeCode.LIST) return error.TypeMismatch;
    // The String cell itself was posted into the VM's store, but its byte blob
    // lives in the shared system store; Ctx.get falls back to it (and to
    // the job's input store), like the sys-port task path does.
    const str = try myc.load(myc.String, io, store.ro(), .{ .cid = value.ref.cid });
    var buf: [4096]u8 = undefined;
    const n = try jc.get(str.ref.cid, &buf);
    if (n != str.len) return error.InvalidLoadSize;
    try dst.writeAll(buf[0..n]);
    try dst.flush();
    return try zigcelium.makeAnyValue(void, io, store.wo(), {});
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
        .op_name = try myccanon.SmallString.init("mvm.apply"),
        .input = try exec_root.task_marshaller.makeAnyValue(ApplyTask, io, wo, x),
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
    const ns = try ns_marshaller.marshal([]NSEntry, std.testing.io, store.wo(), entries[0..]);

    // Build a Proc value referencing an (empty) program.
    var builder = myc.Builder.init(alloc);
    defer builder.deinit();
    // The prog data must be well-formed: a posted Opaque descriptor and a
    // posted (empty) value blob — no zero CIDs.
    const prog_data: myc.AnyValue = .{
        ._type = try myc.AnyType.initDyn(std.testing.io, store.wo(), .{ .opaque_ = .{} }),
        .ref = .{ .cid = try store.wo().post(std.testing.io, 0, &.{}) },
    };
    const prog = try builder.flush(std.testing.io, store.wo(), prog_data);
    const in_av = try zigcelium.makeAnyValue(NS, std.testing.io, store.wo(), ns);
    const out_av = try zigcelium.makeAnyValue(myc.AnyValue, std.testing.io, store.wo(), in_av);
    const main = try makeProcValueAt(std.testing.io, store.wo(), in_av._type, out_av._type, prog);

    const task = ApplyTask{ .main = main, .input = in_av };
    const av = try exec_root.task_marshaller.makeAnyValue(ApplyTask, std.testing.io, store.wo(), task);
    const got = try exec_root.task_marshaller.unwrapAnyValue(ApplyTask, std.testing.io, alloc, store.ro(), av);

    try std.testing.expectEqual(main.ref.cid, got.main.ref.cid);
    try std.testing.expectEqual(myc.TypeCode.PROC, got.main._type.type2.code);
    // The input is the NS marshalled into an AnyValue (a List).
    try std.testing.expectEqual(myc.TypeCode.LIST, got.input._type.type2.code);
}

test "JobCtx port: spawn, awaitAny, inspect, limits" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(std.testing.io, std.testing.allocator));
    defer system.deinit();

    const rw = system.fsstore.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // A parent job whose Ctx owns the child jobs. It is inert (identity on
    // 0) and only exists so interactFn has a Job to spawn/inspect through.
    const parent_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 0)),
    };
    const parent_limit = try sys.systemLimit();
    const parent = (try system.spawn(rw.ro(), parent_task))[1];

    // The VM's read-through writable store; the request/response AnyValues are
    // posted here, as the bytecode INTERACT op would.
    var vm_store = stores.Mem.init(alloc);
    defer vm_store.deinit();

    var jc = parent.ctx();
    const sys_port = myc.Port(void, void){ .token = 0 };

    // The task the port spawns: mvm.identity returns its input (42).
    const child_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 42)),
    };

    // spawn(Task) -> JobID
    const req_spawn = try exec_root.task_marshaller.makeAnyValue(JobReq, io, vm_store.wo(), .{ .spawn = .{ .limits = try sys.systemLimit(), .task = child_task } });
    const resp_spawn_av = try interactFn(@ptrCast(&jc), sys_port, req_spawn, vm_store.rw());
    const resp_spawn = try exec_root.task_marshaller.unwrapAnyValue(JobResp, io, alloc, vm_store.ro(), resp_spawn_av);
    const id = switch (resp_spawn) {
        .spawned => |x| x,
        else => return error.Unexpected,
    };

    // awaitAny([JobID]) -> JobID
    const ids = [_]sys.Ctx.JobID{id};
    const req_await = try exec_root.task_marshaller.makeAnyValue(JobReq, io, vm_store.wo(), .{ .awaitAny = ids[0..] });
    const resp_await_av = try interactFn(@ptrCast(&jc), sys_port, req_await, vm_store.rw());
    const resp_await = try exec_root.task_marshaller.unwrapAnyValue(JobResp, io, alloc, vm_store.ro(), resp_await_av);
    const id2 = switch (resp_await) {
        .awaited => |x| x,
        else => return error.Unexpected,
    };
    try std.testing.expectEqual(id, id2);

    // inspect(JobID) -> JobState.done(ok(42))
    const req_inspect = try exec_root.task_marshaller.makeAnyValue(JobReq, io, vm_store.wo(), .{ .inspect = id2 });
    const resp_inspect_av = try interactFn(@ptrCast(&jc), sys_port, req_inspect, vm_store.rw());
    const resp_inspect = try exec_root.task_marshaller.unwrapAnyValue(JobResp, io, alloc, vm_store.ro(), resp_inspect_av);
    const state = switch (resp_inspect) {
        .inspected => |s| s,
        else => return error.Unexpected,
    };
    const result = switch (state) {
        .done => |d| d,
        .running => return error.Unexpected,
    };
    const ok = switch (result) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };
    const value = try zigcelium.unwrapAnyValue(u8, io, alloc, vm_store.ro(), ok);
    try std.testing.expectEqual(@as(u8, 42), value);

    // limits() -> Resources: the requesting job's own spawn-time ceiling, the
    // value a spore caller passes straight back to spawn to propagate it down.
    const req_limits = try exec_root.task_marshaller.makeAnyValue(JobReq, io, vm_store.wo(), .{ .limits = {} });
    const resp_limits_av = try interactFn(@ptrCast(&jc), sys_port, req_limits, vm_store.rw());
    const resp_limits = try exec_root.task_marshaller.unwrapAnyValue(JobResp, io, alloc, vm_store.ro(), resp_limits_av);
    const got_limits = switch (resp_limits) {
        .limits => |l| l,
        else => return error.Unexpected,
    };
    try std.testing.expectEqual(parent_limit.memory, got_limits.memory);
    try std.testing.expectEqual(parent_limit.cpu, got_limits.cpu);
    try std.testing.expectEqual(parent_limit.max_duration, got_limits.max_duration);
}

test "mvm.apply interacts on stdin/stdout/stderr ports against the host files" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "in.txt", .data = "hello\n" });
    var in_file = try tmp.dir.openFile(std.testing.io, "in.txt", .{});
    defer in_file.close(std.testing.io);
    var out_file = try tmp.dir.createFile(std.testing.io, "out.txt", .{ .truncate = true });
    defer out_file.close(std.testing.io);
    var err_file = try tmp.dir.createFile(std.testing.io, "err.txt", .{ .truncate = true });
    defer err_file.close(std.testing.io);

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(std.testing.io, std.testing.allocator));
    defer system.deinit();

    const rw = system.fsstore.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // The stdio ports borrow the file interfaces created here; the test frame
    // owns both, so they stay alive (and unmoved) for the whole test.
    var stdin_buf: [4096]u8 = undefined;
    var stdin_reader = std.Io.File.Reader.init(in_file, io, &stdin_buf);
    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(out_file, io, &stdout_buf);
    var stderr_buf: [4096]u8 = undefined;
    var stderr_writer = std.Io.File.Writer.init(err_file, io, &stderr_buf);

    // Intern the stdio ports with temp files instead of the process's fds
    // 0/1/2, so the wiring is exercised without touching the host terminal
    // (fd 1/2 in a test would corrupt the runner protocol).
    const stdin_port = try system.add_port(.{ .stdin = &stdin_reader.interface });
    const stdout_port = try system.add_port(.{ .stdout = &stdout_writer.interface });
    const stderr_port = try system.add_port(.{ .stderr = &stderr_writer.interface });

    // Program data = Product[stdin, stdout, stderr, out, err, req]; body =
    // ask(stdout, out), ask(stderr, err), ask(stdin, req), and the program
    // returns the stdin result. The bytecode VM schedules every node, so
    // naming the asks makes each one evaluate. The ports carry their real
    // motor/sensor types (write ports send a String and return Unit; the
    // stdin port sends a String and returns a String), so the asks have
    // meaningful static types.
    const OutStr = myc.String;
    const StdinPort = myc.Port(OutStr, OutStr);
    const WritePort = myc.Port(OutStr, myc.Unit);
    const data_v: myc.Product(&.{ StdinPort, WritePort, WritePort, OutStr, OutStr, OutStr }) = .{ .data = .{
        .@"0" = StdinPort{ .token = stdin_port.token },
        .@"1" = WritePort{ .token = stdout_port.token },
        .@"2" = WritePort{ .token = stderr_port.token },
        .@"3" = try OutStr.init(io, rw.wo(), "hi-out\n"),
        .@"4" = try OutStr.init(io, rw.wo(), "hi-err\n"),
        .@"5" = try OutStr.init(io, rw.wo(), ""),
    } };
    const data_av = try myc.AnyValue.init(@TypeOf(data_v), io, rw.wo(), data_v);

    var b = myc.Builder.init(alloc);
    defer b.deinit();
    const data = try b.data();
    const z = try b.indexConst(0);
    const o = try b.indexConst(1);
    const t = try b.indexConst(2);
    const three = try b.indexConst(3);
    const four = try b.indexConst(4);
    const five = try b.indexConst(5);
    _ = try b.ask(try b.field(data, o), try b.field(data, three));
    _ = try b.ask(try b.field(data, t), try b.field(data, four));
    _ = try b.ask(try b.field(data, z), try b.field(data, five));
    const prog = try b.flush(io, rw.wo(), data_av);

    const ns = try ns_marshaller.marshal([]NSEntry, io, rw.wo(), &.{});
    const in_av = try zigcelium.makeAnyValue(NS, io, rw.wo(), ns);
    const out_av = try zigcelium.makeAnyValue(myc.AnyValue, io, rw.wo(), in_av);
    const main = try makeProcValueAt(io, rw.wo(), in_av._type, out_av._type, prog);
    const apply_task = ApplyTask{ .main = main, .input = in_av };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.apply"),
        .input = try exec_root.task_marshaller.makeAnyValue(ApplyTask, io, rw.wo(), apply_task),
    };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const value = try zigcelium.unwrapAnyValue([]const u8, io, alloc, rw.ro(), got);
    defer alloc.free(value);
    try std.testing.expectEqualStrings("hello\n", value);

    var buf: [64]u8 = undefined;
    const out_written = try tmp.dir.readFile(io, "out.txt", &buf);
    try std.testing.expectEqualStrings("hi-out\n", out_written);
    const err_written = try tmp.dir.readFile(io, "err.txt", &buf);
    try std.testing.expectEqualStrings("hi-err\n", err_written);
}
