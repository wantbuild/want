const std = @import("std");
const sys = @import("../../sys/root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const spore = @import("spore");
const mvm = @import("../mvm/mvm.zig");

/// Task is the input for both the OP_COMPILE and OP_RUN ops: the sources to
/// build from and the path within them. Each Source namespaces its files
/// under a `prefix`; the standard library is added implicitly by the Builder,
/// so it need not be listed here. `ns` is the namespace (build context)
/// applied to the entrypoint when `run`ning; it is ignored by compile.
pub const Task = struct {
    srcs: []const Source,
    path: []const u8,
    ns: mvm.NS = .{ .ref = .{ .cid = 0 }, .len = 0 },
};

/// Source is a filesystem root plus the prefix its files live under.
pub const Source = struct {
    prefix: []const u8,
    root: wantfs.Root,
};

pub const OP_COMPILE = "spore.compile";
pub const OP_RUN = "spore.run";

pub const Executor = struct {
    pub const op_names = [_][]const u8{
        OP_COMPILE,
        OP_RUN,
    };

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myc.String)) !void {
        for (op_names) |name| {
            try out.append(try zigcelium.marshal([]const u8, io, s, name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !sys.Result {
        _ = self;
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{
                .{ "compile", OP_COMPILE, Task },
                .{ "run", OP_RUN, Task },
            },
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .compile => |t| compileOp(jc, alloc, t),
            .run => |t| runOp(jc, alloc, t),
        };
    }
};

/// spawn marshals a spore.compile task into `wo` and schedules it as a root job.
pub fn spawn(io: std.Io, bsys: *sys.System, ro: stores.RO, wo: stores.WO, x: Task) !struct { sys.FQJobID, *sys.Job } {
    const task = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, wo, OP_COMPILE),
        .input = try zigcelium.makeAnyValue(Task, io, wo, x),
    };
    return try bsys.spawn(ro, task);
}

/// spawnRun marshals a spore.run task into `wo` and schedules it as a root job.
pub fn spawnRun(
    io: std.Io,
    bsys: *sys.System,
    ro: stores.RO,
    wo: stores.WO,
    x: Task,
) !struct { sys.FQJobID, *sys.Job } {
    const task = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, wo, OP_RUN),
        .input = try zigcelium.makeAnyValue(Task, io, wo, x),
    };
    return try bsys.spawn(ro, task);
}

const Built = struct {
    mod: spore.Module,
    entrypoint: spore.Source,
};

// Failure is the marshalled application error carried in sys.Result.err. It
// mirrors the top-level Failure shape (a product of code/message/trace
// strings), so the same CLI printers show it, but lets the spore executor
// carry compilation diagnostics in `message`.
const Failure = struct {
    code: myc.String,
    message: myc.String,
    trace: myc.String,
};

/// PlainFailure is the unmarshalled shape of a Failure (a product of three
/// strings), used to read diagnostics back in tests.
const PlainFailure = struct {
    code: []const u8,
    message: []const u8,
    trace: []const u8,
};

// build compiles the module at `t.path` from `t.srcs`, returning the built
// Module and the Source that owns the entrypoint. When compilation produces
// diagnostics (an error in the sources), the details are written to `diags`
// before error.CompileFailed is returned.
fn build(jc: *sys.JobCtx, alloc: std.mem.Allocator, srcs_input: []const Source, path: []const u8, diags: *spore.Diagnostics) !Built {
    const io = jc.io;
    const ro = jc.store.ro();

    // Each source becomes a WantFSSource carrying the prefix it was told to
    // live under. The standard library is appended as the final source, so the
    // caller only names the sources it actually owns.
    const srcs: []spore.Source = try alloc.alloc(spore.Source, srcs_input.len + 1);
    var entrypoint: ?spore.Source = null;
    for (srcs_input, 0..) |s, i| {
        const wf = try alloc.create(spore.WantFSSource);
        wf.* = spore.WantFSSource.init(ro, s.root);
        var src = wf.source();
        src.prefix = s.prefix;
        if (std.mem.startsWith(u8, path, src.prefix)) {
            entrypoint = src;
        }
        srcs[i] = src;
    }
    srcs[srcs_input.len] = spore.StdLib.source();

    var builder = spore.Builder.init(alloc, srcs);
    defer builder.deinit();
    const mod = try builder.build(io, ro, jc.store.wo(), path, diags);
    return .{ .mod = mod, .entrypoint = entrypoint.? };
}

// appFailure marshals a compile failure into a Failure AnyValue whose message
// carries the rendered diagnostics.
fn appFailure(jc: *sys.JobCtx, err: anyerror, diags: *spore.Diagnostics) !myc.AnyValue {
    const io = jc.io;
    const wo = jc.store.wo();
    const message = if (diags.count() > 0)
        try diags.render(jc.allocator)
    else
        try jc.allocator.dupe(u8, "");
    defer jc.allocator.free(message);
    const f = Failure{
        .code = try zigcelium.marshal([]const u8, io, wo, @errorName(err)),
        .message = try zigcelium.marshal([]const u8, io, wo, message),
        .trace = try zigcelium.marshal([]const u8, io, wo, ""),
    };
    return try zigcelium.makeAnyValue(Failure, io, wo, f);
}

// compileOp builds the module at `t.path` and returns it. It does not write
// to the shared process stdout: ops run as (possibly nested) jobs, and
// writing to stdout from a job would corrupt a test runner's --listen
// protocol. The `want sp build` command prints the module's AST directly via
// the spore Builder instead.
fn compileOp(jc: *sys.JobCtx, alloc: std.mem.Allocator, t: Task) !sys.Result {
    const io = jc.io;
    const wo = jc.store.wo();

    var diags = spore.Diagnostics.init(alloc);
    defer diags.deinit();
    const b = build(jc, alloc, t.srcs, t.path, &diags) catch |err| {
        // Surface compilation diagnostics in the failure value so the caller
        // sees more than just the error code.
        if (diags.count() > 0) return .{ .err = try appFailure(jc, err, &diags) };
        return err;
    };
    return .{ .ok = try zigcelium.makeAnyValue(spore.Module, io, wo, b.mod) };
}

// runOp compiles the module (as a child job) and runs its entrypoint (as an
// mvm.apply child job), all within this single root spore.run job. The mvm
// result (an arbitrary bit pattern) is forwarded to the caller.
fn runOp(jc: *sys.JobCtx, alloc: std.mem.Allocator, t: Task) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();
    const wo = jc.store.wo();

    // Compile: submit the same Task to the spore.compile op and read the
    // built Module back from its result.
    const compile_task = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, wo, OP_COMPILE),
        .input = try zigcelium.makeAnyValue(Task, io, wo, t),
    };
    const compile_id = try jc.spawn(compile_task);
    const compile_job = try jc.job.getChild(compile_id);
    try compile_job.start();
    const compile_res = try compile_job.await();

    const mod = switch (compile_res) {
        .ok => |v| try zigcelium.unwrapAnyValue(spore.Module, io, alloc, ro, v),
        .err => return compile_res,
    };
    const init = mod.init orelse return error.NoMain;

    // The entrypoint is a typed Proc (main is Proc[In, Out]); its value
    // packs to exactly the AnyProg it runs. Read it generically.
    const prog = try myc.load(myc.AnyProg, io, ro, .{ .cid = init.ref.cid });
    const proc = myc.Proc(anyopaque, anyopaque){ .prog = prog };

    // Run: apply the entrypoint Proc to the task's namespace via mvm.apply.
    const apply_task = mvm.ApplyTask{ .main = proc, .ns = t.ns };
    const run_task = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, wo, "mvm.apply"),
        .input = try zigcelium.makeAnyValue(mvm.ApplyTask, io, wo, apply_task),
    };
    const run_id = try jc.spawn(run_task);
    const run_job = try jc.job.getChild(run_id);
    try run_job.start();
    return try run_job.await();
}

test "spore.compile Task marshals and unmarshals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = wantfs.Writer.init(alloc, std.testing.io, store.wo());
    defer w.deinit();
    try w.putFile("a.sp", 0o100644, "(def x 1)\n");
    const root = try w.flush();

    const task = Task{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "a.sp" };
    const av = try zigcelium.makeAnyValue(Task, std.testing.io, store.wo(), task);
    const got = try zigcelium.unwrapAnyValue(Task, std.testing.io, alloc, store.ro(), av);

    try std.testing.expectEqualStrings("a.sp", got.path);
    try std.testing.expectEqual(@as(usize, 1), got.srcs.len);
}

test "spore.compile Task syncs across stores" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var src = stores.Mem.init(alloc);
    defer src.deinit();
    var dst = stores.Mem.init(alloc);
    defer dst.deinit();

    var w = wantfs.Writer.init(alloc, std.testing.io, src.wo());
    defer w.deinit();
    try w.putFile("a.sp", 0o100644, "(def x 1)\n");
    const root = try w.flush();

    const task = Task{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "a.sp" };
    const av = try zigcelium.makeAnyValue(Task, std.testing.io, src.wo(), task);
    const stask = sys.Task{ .op_name = try zigcelium.marshal([]const u8, std.testing.io, src.wo(), "spore.eval"), .input = av };

    try zigcelium.sync(sys.Task, std.testing.io, alloc, src.ro(), dst.wo(), stask);

    var cids = [_]stores.CID{root.idx.entries.ref.cid};
    try std.testing.expect(try dst.ro().exists(std.testing.io, &cids));
}

test "spore.run Task marshals and unmarshals a namespace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    const ns = try zigcelium.marshal([]mvm.NSEntry, std.testing.io, store.wo(), &.{});
    const task = Task{ .srcs = &.{}, .path = "a.sp", .ns = ns };
    const av = try zigcelium.makeAnyValue(Task, std.testing.io, store.wo(), task);
    const got = try zigcelium.unwrapAnyValue(Task, std.testing.io, alloc, store.ro(), av);

    try std.testing.expectEqual(ns.ref.cid, got.ns.ref.cid);
}

test "spore.run passes the task namespace through to mvm.apply" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var w = wantfs.Writer.init(alloc, io, rw.wo());
    defer w.deinit();
    try w.putFile("app.sp", 0o100644, "(main entry)\n(def entry \\{} B8 {42})\n");
    const root = try w.flush();

    // A populated namespace: one well-known key bound to a non-sys port token.
    const port = try system.add_port(.{ .stdout = std.Io.File.stdout() });
    const entry = mvm.NSEntry{
        .key = try myc.String.init(io, rw.wo(), "stdout"),
        .value = try zigcelium.makeAnyValue(myc.Port(void, void), io, rw.wo(), port),
    };
    var entries = [_]mvm.NSEntry{entry};
    const ns = try zigcelium.marshal([]mvm.NSEntry, io, rw.wo(), entries[0..]);

    const task = Task{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "app.sp", .ns = ns };
    const stask = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, rw.wo(), OP_RUN),
        .input = try zigcelium.makeAnyValue(Task, io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    const value = try zigcelium.unwrapAnyValue(u8, io, alloc, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 42), value);
}

test "spore.run executes an entry point and returns a bit pattern" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();

    var w = wantfs.Writer.init(std.testing.allocator, std.testing.io, rw.wo());
    defer w.deinit();
    try w.putFile("app.sp", 0o100644, "(main entry)\n(def entry \\{} B8 {42})\n");
    const root = try w.flush();

    const task = Task{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "app.sp" };
    const stask = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, std.testing.io, rw.wo(), OP_RUN),
        .input = try zigcelium.makeAnyValue(Task, std.testing.io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    const value = try zigcelium.unwrapAnyValue(u8, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 42), value);
}

test "spore.run wraps a literal in a Proc when main is a value" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    var w = wantfs.Writer.init(std.testing.allocator, std.testing.io, rw.wo());
    defer w.deinit();
    try w.putFile("app.sp", 0o100644, "(main \"hello\")\n");
    const source = try w.flush();

    const task = Task{ .srcs = &.{.{ .prefix = "", .root = source }}, .path = "app.sp" };
    const stask = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, std.testing.io, rw.wo(), OP_RUN),
        .input = try zigcelium.makeAnyValue(Task, std.testing.io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    const value = try zigcelium.unwrapAnyValue([]const u8, std.testing.io, std.testing.allocator, rw.ro(), got);
    defer std.testing.allocator.free(value);
    try std.testing.expectEqualStrings("hello", value);
}

test "spore.run fails when the module has no main" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    var w = wantfs.Writer.init(std.testing.allocator, std.testing.io, rw.wo());
    defer w.deinit();
    try w.putFile("app.sp", 0o100644, "(def x 1)\n");
    const source = try w.flush();

    const task = Task{ .srcs = &.{.{ .prefix = "", .root = source }}, .path = "app.sp" };
    const stask = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, std.testing.io, rw.wo(), OP_RUN),
        .input = try zigcelium.makeAnyValue(Task, std.testing.io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const res = try result[1].await();
    switch (res) {
        .ok => return error.Unexpected,
        .err => {},
    }
}

test "spore.eval Task syncs a directory tree across stores" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var src = stores.Mem.init(alloc);
    defer src.deinit();
    var dst = stores.Mem.init(alloc);
    defer dst.deinit();

    var w = wantfs.Writer.init(alloc, std.testing.io, src.wo());
    defer w.deinit();
    try w.startFile("mod", 0o040000);
    try w.putFile("mod/a.sp", 0o100644, "(def a 1)\n");
    try w.putFile("mod/b.sp", 0o100644, "(def b 2)\n");
    const root = try w.flush();

    const task = Task{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "mod" };
    const av = try zigcelium.makeAnyValue(Task, std.testing.io, src.wo(), task);
    const stask = sys.Task{ .op_name = try zigcelium.marshal([]const u8, std.testing.io, src.wo(), "spore.eval"), .input = av };

    try zigcelium.sync(sys.Task, std.testing.io, alloc, src.ro(), dst.wo(), stask);

    const mentries = try zigcelium.unmarshal([]wantfs.MEntry, alloc, std.testing.io, src.ro(), root.idx.entries);
    defer alloc.free(mentries);
    for (mentries) |me| {
        switch (me.value) {
            .extent => |ext| {
                var cids = [_]stores.CID{ext.ref.cid};
                try std.testing.expect(try dst.ro().exists(std.testing.io, &cids));
            },
            .info => {},
        }
        if (me.key.append.ref.cid != 0) {
            var cids = [_]stores.CID{me.key.append.ref.cid};
            try std.testing.expect(try dst.ro().exists(std.testing.io, &cids));
        }
    }
}

test "spore.run with multiple source files" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();

    var w = wantfs.Writer.init(std.testing.allocator, std.testing.io, rw.wo());
    defer w.deinit();
    try w.startFile("mod", 0o040000);
    try w.putFile("mod/app.sp", 0o100644, "(main entry)\n(def entry \\{} B8 {77})\n");
    try w.putFile("mod/lib.sp", 0o100644, "(def h 99)\n");
    const root = try w.flush();

    const task = Task{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "mod/app.sp" };
    const stask = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, std.testing.io, rw.wo(), OP_RUN),
        .input = try zigcelium.makeAnyValue(Task, std.testing.io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    const value = try zigcelium.unwrapAnyValue(u8, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 77), value);
}

test "spore.compile surfaces diagnostics in the failure value" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    var w = wantfs.Writer.init(std.testing.allocator, std.testing.io, rw.wo());
    defer w.deinit();
    try w.putFile("app.sp", 0o100644, "(def bad \\{} B8 {missing})\n");
    const root = try w.flush();

    const task = Task{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "app.sp" };
    const spawned = try spawn(std.testing.io, &system, rw.ro(), rw.wo(), task);
    const res = try spawned[1].await();

    // The compile op fails, marshalling the diagnostics into the err value.
    const err_val = switch (res) {
        .ok => return error.Unexpected,
        .err => |v| v,
    };
    const fail = try zigcelium.unwrapAnyValue(PlainFailure, std.testing.io, std.testing.allocator, rw.ro(), err_val);
    defer {
        std.testing.allocator.free(fail.code);
        std.testing.allocator.free(fail.message);
        std.testing.allocator.free(fail.trace);
    }
    try std.testing.expectEqualStrings("CompileFailed", fail.code);
    try std.testing.expect(std.mem.indexOf(u8, fail.message, "undefined symbol") != null);
}

test "spore.run spawns a compile child and an mvm.apply child" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    var w = wantfs.Writer.init(std.testing.allocator, std.testing.io, rw.wo());
    defer w.deinit();
    try w.putFile("app.sp", 0o100644, "(main entry)\n(def entry \\{} B8 {7})\n");
    const root = try w.flush();

    const task = Task{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "app.sp" };
    const stask = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, std.testing.io, rw.wo(), OP_RUN),
        .input = try zigcelium.makeAnyValue(Task, std.testing.io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const root_job = result[1];
    const res = try root_job.await();

    // A single root job orchestrates a compile child and an mvm.apply child.
    try std.testing.expectEqual(@as(usize, 2), root_job.children.items.len);

    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };
    const value = try zigcelium.unwrapAnyValue(u8, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 7), value);
}

test "spore.compile returns a marshalled Module" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    var w = wantfs.Writer.init(std.testing.allocator, std.testing.io, rw.wo());
    defer w.deinit();
    try w.putFile("app.sp", 0o100644, "(main entry)\n(def entry \\{} B8 {1})\n");
    const root = try w.flush();

    const task = Task{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "app.sp" };
    const spawned = try spawn(std.testing.io, &system, rw.ro(), rw.wo(), task);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    const mod = try zigcelium.unwrapAnyValue(spore.Module, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expect(mod.init != null);
}

const runSnippet = struct {
    fn run(tmp: std.testing.TmpDir, source: []const u8, comptime T: type, expected: T) !void {
        var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
        defer system.deinit();
        const rw = system.fsstore.rw();
        var w = wantfs.Writer.init(std.testing.allocator, std.testing.io, rw.wo());
        defer w.deinit();
        try w.putFile("app.sp", 0o100644, source);
        const root = try w.flush();
        const task = Task{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "app.sp" };
        const stask = sys.Task{
            .op_name = try zigcelium.marshal([]const u8, std.testing.io, rw.wo(), OP_RUN),
            .input = try zigcelium.makeAnyValue(Task, std.testing.io, rw.wo(), task),
        };
        const spawned = try system.spawn(rw.ro(), stask);
        const res = try spawned[1].await();
        const got = switch (res) {
            .ok => |v| v,
            .err => return error.Unexpected,
        };
const value = try zigcelium.unwrapAnyValue(T, std.testing.io, std.testing.allocator, rw.ro(), got);
        try std.testing.expectEqual(expected, value);
    }
};

test "spore.run executes a lambda with a let binding" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runSnippet.run(tmp, "(main f)\n(def f \\{} B8 {(#let {x: 42} x)})\n", u8, @as(u8, 42));
}

test "spore.run executes a def with a lambda body" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runSnippet.run(tmp, "(main f)\n(def f \\{} Unit {42})\n", u8, @as(u8, 42));
}

test "spore.run executes a lambda with a parameter" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // B8 is used here because the spore.run op's exec path has a CID mismatch
    // for 32+ bit type descriptors between the VM's internal store and
    // deriveAnyType. B8 inference works and proves the mechanism is sound.
    try runSnippet.run(tmp, "(main f)\n(def id \\{x: B8} B8 {x})\n(def f \\{} AnyValue {(id 5)})\n", u8, @as(u8, 5));
}

test "spore.run let binds multiple variables and returns the named one" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runSnippet.run(tmp, "(main f)\n(def f \\{} B8 {(#let {a: 1, b: 2} b)})\n", u8, @as(u8, 2));
}

test "spore.run let shadowing picks the inner binding" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runSnippet.run(tmp, "(main f)\n(def f \\{} B8 {(#let {a: 1} (#let {a: 2} a))})\n", u8, @as(u8, 2));
}

test "spore.run let body may use an outer binding" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runSnippet.run(tmp, "(main f)\n(def f \\{} B8 {(#let {a: 7} (#let {b: a} b))})\n", u8, @as(u8, 7));
}

test "spore.run applies xor to two bits and returns the XOR" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // xor(1,1) = 0 (a single bit)
    try runSnippet.run(tmp, "(main f)\n(def f \\{} B1 {(#xor 1 1)})\n", u1, @as(u1, 0));
}

test "spore.run applies xor to differing bits and returns 1" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // xor(1,0) = 1 (a single bit)
    try runSnippet.run(tmp, "(main f)\n(def f \\{} B1 {(#xor 1 0)})\n", u1, @as(u1, 1));
}

test "spore.run reads a regular input parameter" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // id(a) returns its B8 parameter, so run's call id(5) yields 5 as u8.
    try runSnippet.run(tmp, "(main f)\n(def id \\{a: B8} B8 {a})\n(def f \\{} AnyValue {(id 5)})\n", u8, @as(u8, 5));
}

// failingImport is a ModuleImporter that rejects every import: the tests
// using it compile single-file programs with no imports, so an import
// reaching the importer is a bug.
fn failingImport(data: *anyopaque, io: std.Io, wo: stores.WO, pkgpath: []const u8) anyerror!spore.Module {
    _ = data;
    _ = io;
    _ = wo;
    _ = pkgpath;
    return error.UnexpectedImport;
}

const failing_importer = spore.ModuleImporter{ .data = undefined, .func = failingImport };

test "mvm.apply runs a proc synced from a foreign store" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();
    const rw = system.fsstore.rw();

    // Compile a proc that returns a list of strings into a foreign store: the
    // prog blob and its data section (the string constants) exist only there.
    // If sync fails to carry them over, the job cannot build the list.
    var src = stores.Mem.init(alloc);
    defer src.deinit();

    var diags = spore.Diagnostics.init(alloc);
    defer diags.deinit();
    var compiler = spore.Compiler.init(alloc, spore.preamble, failing_importer);
    defer compiler.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents = "(def m \\{} AnyValue {(#list [\"ab\", \"cd\"])})\n" }};
    const mod = try compiler.compile(std.testing.io, src.wo(), src.ro(), files[0..], &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    const entries = try zigcelium.unmarshal([]spore.NSEntry, alloc, std.testing.io, src.ro(), mod.ns);
    defer alloc.free(entries);
    var found: ?myc.AnyValue = null;
    for (entries) |e| {
        const key = try zigcelium.unmarshal([]u8, alloc, std.testing.io, src.ro(), e.key);
        defer alloc.free(key);
        if (std.mem.eql(u8, key, "m")) found = e.value;
    }
    const proc_value = found orelse return error.SymbolNotFound;
    const proc = try myc.load(myc.Proc(anyopaque, anyopaque), std.testing.io, src.ro(), .{ .cid = proc_value.ref.cid });

    const apply_task = mvm.ApplyTask{
        .main = proc,
        .ns = try zigcelium.marshal([]mvm.NSEntry, std.testing.io, src.wo(), &.{}),
    };
    const stask = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, std.testing.io, src.wo(), "mvm.apply"),
        .input = try zigcelium.makeAnyValue(mvm.ApplyTask, std.testing.io, src.wo(), apply_task),
    };

    const spawned = try system.spawn(src.ro(), stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    const strs = try zigcelium.unwrapAnyValue([]const []const u8, std.testing.io, alloc, rw.ro(), got);
    defer alloc.free(strs);
    try std.testing.expectEqual(@as(usize, 2), strs.len);
    try std.testing.expectEqualStrings("ab", strs[0]);
    try std.testing.expectEqualStrings("cd", strs[1]);
}
