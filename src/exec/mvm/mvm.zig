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
    const proc = myc.Proc(myc.AnyValue, myc.AnyValue){ .prog = t.main.prog };
    const result = try mvm.doApplyIO(
        myc.AnyValue,
        myc.AnyValue,
        io,
        alloc,
        ro,
        wo,
        proc,
        args,
        .{ .ctx = jc, .interact = interactFn },
    );
    return .{ .ok = result };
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
            const task = try zigcelium.unwrapAnyValue(sys.Task, io, jc.allocator, store.ro(), value);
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
                    // The child's result lives in the shared system store; copy it
                    // into the VM's store so the response is readable from there.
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
    const data_v: DataT = .{
        .data = .{
            .@"0" = myc.Port(void, void){ .token = 0 }, // the sys port
            .@"1" = mt,
        },
    };
    const data_av = try myc.AnyValue.init(DataT, io, rw.wo(), data_v);

    var b = myc.ProgBuilder.init(alloc);
    defer b.deinit();
    const data = try b.data();
    const z = try b.indexConst(0);
    const o = try b.indexConst(1);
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
    // interact(stdout, out), interact(stderr, err), interact(stdin, req), and
    // the program returns the stdin result, threaded so every interact runs.
    const OutStr = myc.String;
    const data_v: myc.Product(&.{ myc.Port(void, void), myc.Port(void, void), myc.Port(void, void), OutStr, OutStr, OutStr }) = .{ .data = .{
        .@"0" = stdin_port,
        .@"1" = stdout_port,
        .@"2" = stderr_port,
        .@"3" = try OutStr.init(io, rw.wo(), "hi-out\n"),
        .@"4" = try OutStr.init(io, rw.wo(), "hi-err\n"),
        .@"5" = try OutStr.init(io, rw.wo(), ""),
    } };
    const data_av = try myc.AnyValue.init(@TypeOf(data_v), io, rw.wo(), data_v);

    var b = myc.ProgBuilder.init(alloc);
    defer b.deinit();
    const data = try b.data();
    const z = try b.indexConst(0);
    const o = try b.indexConst(1);
    const t = try b.indexConst(2);
    const three = try b.indexConst(3);
    const four = try b.indexConst(4);
    const five = try b.indexConst(5);
    const r_out = try b.interact(try b.field(data, o), try b.field(data, three));
    const r_err = try b.interact(try b.field(data, t), try b.field(data, four));
    const r_in = try b.interact(try b.field(data, z), try b.field(data, five));
    // concat(r_out, concat(r_err, r_in)); field(...,1) => concat(r_err, r_in);
    // field(...,1) => r_in. Naming every interact makes each one evaluate.
    const chain = try b.concat(r_err, r_in);
    const chained = try b.concat(r_out, chain);
    const inner = try b.field(chained, o);
    _ = try b.field(inner, o);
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
    const value = try zigcelium.unwrapAnyValue([]const u8, io, alloc, rw.ro(), got);
    defer alloc.free(value);
    try std.testing.expectEqualStrings("hello\n", value);

    var buf: [64]u8 = undefined;
    const out_written = try tmp.dir.readFile(io, "out.txt", &buf);
    try std.testing.expectEqualStrings("hi-out\n", out_written);
    const err_written = try tmp.dir.readFile(io, "err.txt", &buf);
    try std.testing.expectEqualStrings("hi-err\n", err_written);
}
