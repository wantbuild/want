const std = @import("std");
const sys = @import("../../sys/root.zig");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const mvm = @import("mvm");

const identity_cid = blk: {
    @setEvalBranchQuota(2_000_000);
    break :blk stores.hash(0, "mvm.identity");
};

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
/// representation the spore Builder produces.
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

pub const Executor = struct {
    runtime_dir: std.Io.Dir,

    pub fn init(runtime_dir: std.Io.Dir) Executor {
        return .{ .runtime_dir = runtime_dir };
    }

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
            exec_root.task_marshaller,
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

/// apply runs the mycelium VM on `t.main` (a Proc given as an AnyValue) with
/// `t.input` as its argument, syncing the result back into the job store. The
/// VM's IOHandler is built from `jc` + its System, so `interact` can spawn
/// sub-jobs.
fn apply(jc: *sys.JobCtx, alloc: std.mem.Allocator, t: ApplyTask) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();
    const wo = jc.store.wo();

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

    // The Proc value's data is the AnyProg it runs; read it generically and
    // apply it to the (already type-checked) input.
    const prog = try myc.load(myc.AnyProg, io, ro, .{ .cid = t.main.ref.cid });
    const proc = myc.Proc(myc.AnyValue, myc.AnyValue){ .prog = prog };
    const args = t.input;

    // Run the VM directly so a PANIC fault is distinguishable: record the
    // faulting value (wrapped in an AnyValue) as the job's err, letting a test
    // runner classify the test as failed with that payload.
    var vm_state = mvm.VM.init(alloc, io, ro);
    defer vm_state.deinit();
    vm_state.io_handler = .{ .ctx = jc, .interact = interactFn };
    try vm_state.setApply(myc.AnyValue, myc.AnyValue, proc, args);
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

    // flatten_anyvalue (checked above to be a Proc with an AnyValue output):
    // the Proc's result is an AnyValue cell; return the value it references
    // directly instead of wrapping it in an outer AnyValue.
    if (t.flatten_anyvalue == 1) {
        const inner = try myc.load(myc.AnyValue, io, vm_state.reader(), myc.Ref(myc.AnyValue){ .cid = result.ref.cid });
        try inner.sync(io, alloc, vm_state.reader(), wo);
        result = inner;
    }
    return .{ .ok = result };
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

/// interactFn is the IOHandler callback built from a JobCtx + System. The sys
/// port spawns the marshalled Task as a child job and reads back its result.
/// The stdin/stdout/stderr ports carry the host file they read from/write to
/// (interning the port resolves it to the file): stdout/stderr write value's
/// bytes to the file (returning Unit) and stdin reads a chunk from the file
/// and returns it as a String. Any other port (a worktree/host-path port, &c)
/// is an error until another executor wires it up.
fn interactFn(ctx: *anyopaque, port: myc.Port(void, void), value: myc.AnyValue, store: stores.RW) anyerror!myc.AnyValue {
    const jc: *sys.JobCtx = @ptrCast(@alignCast(ctx));
    const io = jc.io;
    const system = jc.job.system;
    const p = system.get_port(port) orelse return error.UnknownPort;
    return switch (p) {
        .sys => sys_blk: {
            // The spore side uncrafts the task to its base Product before the
            // port operation (build.sp), so the envelope must unwrap plain.
            const task = try exec_root.task_marshaller.unwrapAnyValue(sys.Task, io, jc.allocator, store.ro(), value);
            // The marshalled task's value blobs live in the VM's writable
            // store, while the type descriptors it references were posted at
            // compile time into the shared system store. Overlay the two and
            // copy the task into the shared store before spawning, so the
            // child job can unmarshal its input (content-addressed and
            // idempotent).
            var overlay = stores.OverlayRO{ .a = store.ro(), .b = jc.store.ro() };
            try value.sync(io, jc.allocator, overlay.ro(), jc.store.wo());
            const id = try jc.spawn(task);
            const child = try jc.job.getChild(id);
            try child.start();
            const result = try child.await();
            break :sys_blk switch (result) {
                .ok => |ok| ok_blk: {
                    // Make the result readable to the VM. `store` is the VM's
                    // read-through writable view, so this copies only blobs the
                    // VM reader cannot already see; a result the child posted
                    // into the shared system store is a no-op (the reader falls
                    // back to that store) instead of a deep copy of the value.
                    try ok.sync(io, jc.allocator, jc.store.ro(), store.wo());
                    break :ok_blk ok;
                },
                .err => error.TaskFailed,
            };
        },
        .stdout => |f| writeOutput(io, f, jc, store, value),
        .stderr => |f| writeOutput(io, f, jc, store, value),
        .stdin => |in_file| blk: {
            var buf: [4096]u8 = undefined;
            const n = in_file.readStreaming(io, &.{&buf}) catch 0;
            break :blk try zigcelium.makeAnyValue([]const u8, io, store.wo(), buf[0..n]);
        },
        else => error.UnsupportedPort,
    };
}

/// writeOutput decodes `value` (a marshalled String/List[Byte]) and writes its
/// bytes to `dst`, returning a marshalled Unit.
fn writeOutput(io: std.Io, dst: std.Io.File, jc: *sys.JobCtx, store: stores.RW, value: myc.AnyValue) anyerror!myc.AnyValue {
    if (value._type.type2.code != myc.TypeCode.LIST) return error.TypeMismatch;
    // The String cell itself was posted into the VM's store, but its byte blob
    // lives in the shared system store; JobCtx.get falls back to it (and to
    // the job's input store), like the sys-port task path does.
    const str = try myc.load(myc.String, io, store.ro(), .{ .cid = value.ref.cid });
    var buf: [4096]u8 = undefined;
    const n = try jc.get(str.ref.cid, &buf);
    if (n != str.len) return error.InvalidLoadSize;
    try dst.writeStreamingAll(io, buf[0..n]);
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
        .op_name = try zigcelium.marshal([]const u8, io, wo, "mvm.apply"),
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
    const task_m: zigcelium.Marshaller = .{ .do_not_annotate = &.{sys.Task} };
    const MarshalTask = task_m.typeOfMarshal(sys.Task);
    const mt = try task_m.marshal(sys.Task, io, rw.wo(), task);

    // Program data = Product[Port, MarshalTask]; body =
    // ASK(field(data, 0), field(data, 1)) on the sys port.
    const DataT = myc.Product(&.{ myc.Port(void, void), MarshalTask });
    const data_v: DataT = .{
        .data = .{
            .@"0" = myc.Port(void, void){ .token = 0 }, // the sys port
            .@"1" = mt,
        },
    };
    const data_av = try myc.AnyValue.init(DataT, io, rw.wo(), data_v);

    var b = myc.Builder.init(alloc);
    defer b.deinit();
    const data = try b.data();
    const z = try b.indexConst(0);
    const o = try b.indexConst(1);
    const port_node = try b.field(data, z);
    const task_node = try b.field(data, o);
    _ = try b.ask(port_node, task_node);
    const prog = try b.flush(io, rw.wo(), data_av);

    const ns = try ns_marshaller.marshal([]NSEntry, io, rw.wo(), &.{});
    const in_av = try zigcelium.makeAnyValue(NS, io, rw.wo(), ns);
    const out_av = try zigcelium.makeAnyValue(myc.AnyValue, io, rw.wo(), in_av);
    const main = try makeProcValueAt(io, rw.wo(), in_av._type, out_av._type, prog);
    const apply_task = ApplyTask{ .main = main, .input = in_av };
    const stask = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, rw.wo(), "mvm.apply"),
        .input = try exec_root.task_marshaller.makeAnyValue(ApplyTask, io, rw.wo(), apply_task),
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

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // Intern the stdio ports with temp files instead of the process's fds
    // 0/1/2, so the wiring is exercised without touching the host terminal
    // (fd 1/2 in a test would corrupt the runner protocol).
    const stdin_port = try system.add_port(.{ .stdin = in_file });
    const stdout_port = try system.add_port(.{ .stdout = out_file });
    const stderr_port = try system.add_port(.{ .stderr = err_file });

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
        .op_name = try zigcelium.marshal([]const u8, io, rw.wo(), "mvm.apply"),
        .input = try exec_root.task_marshaller.makeAnyValue(ApplyTask, io, rw.wo(), apply_task),
    };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v,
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
