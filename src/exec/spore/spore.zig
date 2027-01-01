const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const spore = @import("spore");
const myccanon = @import("myccanon");
const mvm = @import("../mvm/mvm.zig");
const mvm_root = @import("mvm");
const job_compilation = @import("compilation.zig");

/// Source is a filesystem root plus the prefix its files live under. Every
/// spore task names the sources to build from; the standard library is added
/// implicitly by the Session, so it need not be listed.
pub const Source = struct {
    prefix: []const u8,
    root: wantfs.Segment,
};

/// emptyNS returns an empty build-context namespace, for callers that need a
/// RunTask but have no context to supply.
pub fn emptyNS(io: std.Io, wo: stores.WO) !myccanon.NS {
    return myccanon.makeNS(io, wo, &.{});
}

/// BuildTask builds the package at `path` from `srcs`.
pub const BuildTask = struct {
    srcs: []const Source,
    path: []const u8,
};

/// RunTask builds and runs the entrypoint at `path`. `ns` is the build
/// context namespace applied to the entrypoint.
pub const RunTask = struct {
    srcs: []const Source,
    path: []const u8,
    ns: myccanon.NS,
};

/// BuildTestTask builds the package at `path` including its `_test.sp` sources.
pub const BuildTestTask = struct {
    srcs: []const Source,
    path: []const u8,
};

/// RunTestsTask builds the package at `path` with tests and runs every test.
pub const RunTestsTask = struct {
    srcs: []const Source,
    path: []const u8,
};

/// RunAllTestsTask walks every source and runs the tests of every package that
/// has them.
pub const RunAllTestsTask = struct {
    srcs: []const Source,
    path: []const u8,
};

/// CompileFile is one source file of a CompileTask.
pub const CompileFile = struct {
    name: []const u8,
    contents: []const u8,
};

/// CompileImport is one already-compiled import of a CompileTask, keyed by the
/// import path exactly as spelled in the importing source.
pub const CompileImport = struct {
    raw_path: []const u8,
    package: spore.Package,
};

/// CompileExpected is one entry of a CompileTask's expected-type map: an
/// exported symbol name (or "" for the main) and the type descriptor its
/// value must have.
pub const CompileExpected = struct {
    name: []const u8,
    ty: myc.AnyType,
};

/// CompileEmbed is one `#embedFile` file of a CompileTask: the path exactly as
/// spelled in the source and the file's raw bytes. Carrying the bytes in the
/// task makes the compile job's cache key cover them.
pub const CompileEmbed = struct {
    path: []const u8,
    contents: []const u8,
};

/// CompileTask compiles one package's `files` against its already-compiled
/// `imports` (the spore Session owns the build graph and recursion, so the job
/// does not recurse). `embeds` supplies each `#embedFile` path's bytes;
/// `expected` constrains exported symbols and the main; `bindings` are
/// compile-time names seeded into every file scope.
pub const CompileTask = struct {
    files: []const CompileFile,
    imports: []const CompileImport,
    embeds: []const CompileEmbed = &.{},
    expected: []const CompileExpected = &.{},
    bindings: []const CompileBinding = &.{},
};

/// CompileBinding is one compile-time name a compile is seeded with: the name
/// and the mycelium value it resolves to (a type alias is an AnyValue whose
/// dynamic type is an AnyType).
pub const CompileBinding = struct {
    name: []const u8,
    value: myc.AnyValue,
};

/// makeTask builds the sys.Task for a spore op: the op name marshalled as a
/// String and the input marshalled as its task AnyValue, both into `wo`. It is
/// the one place op tasks are constructed, so a task's identity (its cache
/// key) is defined identically for callers and tests.
pub fn makeTask(io: std.Io, wo: stores.WO, op: []const u8, comptime T: type, input: T) !sys.Task {
    return .{
        .op_name = try myccanon.SmallString.init(op),
        .input = try exec_root.task_marshaller.makeAnyValue(T, io, wo, input),
    };
}

pub const OP_BUILD = "spore.build";
pub const OP_RUN = "spore.run";
pub const OP_BUILD_TEST = "spore.build_test";
pub const OP_RUN_TESTS = "spore.run_tests";
pub const OP_RUN_ALL_TESTS = "spore.run_all_tests";
pub const OP_COMPILE = "spore.compile";

pub const Executor = struct {
    state_dir: std.Io.Dir,

    pub fn init(state_dir: std.Io.Dir) Executor {
        return .{ .state_dir = state_dir };
    }

    pub const op_names = [_][]const u8{
        OP_BUILD,
        OP_RUN,
        OP_BUILD_TEST,
        OP_RUN_TESTS,
        OP_RUN_ALL_TESTS,
        OP_COMPILE,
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
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{
                .{ "build", OP_BUILD, BuildTask },
                .{ "run", OP_RUN, RunTask },
                .{ "build_test", OP_BUILD_TEST, BuildTestTask },
                .{ "run_tests", OP_RUN_TESTS, RunTestsTask },
                .{ "run_all_tests", OP_RUN_ALL_TESTS, RunAllTestsTask },
                .{ "compile", OP_COMPILE, CompileTask },
            },
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .build => |t| buildOp(jc, alloc, t),
            .run => |t| runOp(jc, alloc, t),
            .build_test => |t| buildTestOp(jc, alloc, t),
            .run_tests => |t| runTestsOp(jc, alloc, t),
            .run_all_tests => |t| runAllTestsOp(jc, alloc, t),
            .compile => |t| compileOp(jc, alloc, t),
        };
    }
};

/// spawnBuild marshals a spore.build task into `wo` and schedules it as a root job.
pub fn spawnBuild(io: std.Io, bsys: *sys.System, ro: stores.RO, wo: stores.WO, x: BuildTask) !struct { sys.FQJobID, *sys.Job } {
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_BUILD),
        .input = try exec_root.task_marshaller.makeAnyValue(BuildTask, io, wo, x),
    };
    return try bsys.spawn(ro, task);
}

/// spawnRun marshals a spore.run task into `wo` and schedules it as a root job.
pub fn spawnRun(
    io: std.Io,
    bsys: *sys.System,
    ro: stores.RO,
    wo: stores.WO,
    x: RunTask,
) !struct { sys.FQJobID, *sys.Job } {
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN),
        .input = try exec_root.task_marshaller.makeAnyValue(RunTask, io, wo, x),
    };
    return try bsys.spawn(ro, task);
}

/// spawnBuildTest marshals a spore.build_test task into `wo` and schedules it
/// as a root job.
pub fn spawnBuildTest(
    io: std.Io,
    bsys: *sys.System,
    ro: stores.RO,
    wo: stores.WO,
    x: BuildTestTask,
) !struct { sys.FQJobID, *sys.Job } {
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_BUILD_TEST),
        .input = try exec_root.task_marshaller.makeAnyValue(BuildTestTask, io, wo, x),
    };
    return try bsys.spawn(ro, task);
}

/// spawnRunTests marshals a spore.run_tests task into `wo` and schedules it as
/// a root job.
pub fn spawnRunTests(
    io: std.Io,
    bsys: *sys.System,
    ro: stores.RO,
    wo: stores.WO,
    x: RunTestsTask,
) !struct { sys.FQJobID, *sys.Job } {
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN_TESTS),
        .input = try exec_root.task_marshaller.makeAnyValue(RunTestsTask, io, wo, x),
    };
    return try bsys.spawn(ro, task);
}

/// spawnRunAllTests marshals a spore.run_all_tests task into `wo` and schedules
/// it as a root job.
pub fn spawnRunAllTests(
    io: std.Io,
    bsys: *sys.System,
    ro: stores.RO,
    wo: stores.WO,
    x: RunAllTestsTask,
) !struct { sys.FQJobID, *sys.Job } {
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN_ALL_TESTS),
        .input = try exec_root.task_marshaller.makeAnyValue(RunAllTestsTask, io, wo, x),
    };
    return try bsys.spawn(ro, task);
}

// build compiles the package at `t.path` from `t.srcs`. When compilation
// produces diagnostics (an error in the sources), the details are written to
// `diags` before error.CompileFailed is returned.
fn build(jc: *sys.Ctx, alloc: std.mem.Allocator, srcs_input: []const Source, path: []const u8, diags: *spore.Diagnostics) !spore.Package {
    return buildImpl(jc, alloc, srcs_input, path, diags, false);
}

// buildTest is build, but with `_test.sp` sources included, so the returned
// Package carries the package's tests ready for a test runner.
fn buildTest(jc: *sys.Ctx, alloc: std.mem.Allocator, srcs_input: []const Source, path: []const u8, diags: *spore.Diagnostics) !spore.Package {
    return buildImpl(jc, alloc, srcs_input, path, diags, true);
}

fn buildImpl(jc: *sys.Ctx, alloc: std.mem.Allocator, srcs_input: []const Source, path: []const u8, diags: *spore.Diagnostics, include_tests: bool) !spore.Package {
    const io = jc.io;

    // Each source becomes a WantFSSource carrying the prefix it was told to
    // live under. The Session appends the standard library under "core:", so
    // the caller only names the sources it actually owns.
    const srcs: []spore.Source = try alloc.alloc(spore.Source, srcs_input.len);
    for (srcs_input, 0..) |s, i| {
        const wf = try alloc.create(spore.WantFSSource);
        wf.* = spore.WantFSSource.init(jc.store.ro(), s.root);
        var src = wf.source();
        src.prefix = s.prefix;
        srcs[i] = src;
    }

    // Drive the build graph through JobCompilation: each package is compiled
    // by a `spore.compile` child job, so it is cached (task-keyed) and shared
    // across every build in the System. A package is recompiled only when its
    // own files or one of its dependencies' compiled packages change. The
    // session is bound to the job store, so the compiled packages land there.
    var jobc = job_compilation.JobCompilation.init(jc.*);
    var session = try spore.Session.init(alloc, srcs, .{
        .store = jc.store,
        .compilation = jobc.compilation(),
    });
    defer session.deinit();
    const pkg = if (include_tests)
        try session.build_test(io, path, diags)
    else
        try session.build(io, path, diags);
    // The Package is borrowed from the Session, which is torn down on return;
    // clone its owned file metadata into the caller's allocator so the result
    // outlives this function.
    return try pkg.clone(alloc);
}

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

// compileFailure marshals compile diagnostics into the structured
// CompileFailure task result: each referenced source file travels once and
// diagnostics index into the file table.
fn compileFailure(jc: *sys.Ctx, err: anyerror, diags: *spore.Diagnostics) !myc.AnyValue {
    const io = jc.io;
    const wo = jc.store.wo();
    const items = try jc.allocator.alloc(spore.WireDiagnostic, diags.items.items.len);
    defer jc.allocator.free(items);
    for (diags.items.items, 0..) |d, i| {
        items[i] = .{
            .msg = d.msg,
            .file = d.file,
            .line_beg = d.line_beg,
            .col_beg = d.col_beg,
            .line_end = d.line_end,
            .col_end = d.col_end,
        };
    }
    const cf = spore.CompileFailure{
        .code = @errorName(err),
        .files = diags.files.items,
        .diagnostics = items,
    };
    return try exec_root.task_marshaller.makeAnyValue(spore.CompileFailure, io, wo, cf);
}

// notAProcFailure marshals a Failure for a run entrypoint that is not a Proc: a
// package's entry may compile to any value, and only a Proc can be applied. The
// message pretty-prints the offending value so the user can see what the
// program produced.
fn notAProcFailure(jc: *sys.Ctx, alloc: std.mem.Allocator, value: myc.AnyValue) !myc.AnyValue {
    const io = jc.io;
    const wo = jc.store.wo();

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("want host-run doesn't know what to do with ");
    try myc.print.AnyValue(w, io, alloc, jc.store.ro(), value);
    const message = try aw.toOwnedSlice();
    defer alloc.free(message);

    const f = Failure{
        .code = try zigcelium.marshal([]const u8, io, wo, "NotAProc"),
        .message = try zigcelium.marshal([]const u8, io, wo, message),
        .trace = try zigcelium.marshal([]const u8, io, wo, ""),
    };
    return try exec_root.task_marshaller.makeAnyValue(Failure, io, wo, f);
}

// buildOp builds the package at `t.path` and returns it. It does not write
// to the shared process stdout: ops run as (possibly nested) jobs, and
// writing to stdout from a job would corrupt a test runner's --listen
// protocol. The `want sp build` command prints the package's AST directly via
// the spore Session instead.
fn buildOp(jc: *sys.Ctx, alloc: std.mem.Allocator, t: BuildTask) !sys.Result {
    const io = jc.io;
    const wo = jc.store.wo();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const pkg = build(jc, alloc, t.srcs, t.path, &diags) catch |err| {
        // Surface compilation diagnostics in the failure value so the caller
        // sees more than just the error code.
        if (diags.count() > 0) return .{ .err = try compileFailure(jc, err, &diags) };
        return err;
    };
    return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(spore.Package, io, wo, pkg) } };
}

// buildTestOp compiles the package at `t.path` including its `_test.sp`
// sources, like buildOp but for tests. The returned Package carries the
// package's test Procs (its `tests` list), ready for the spore.run_tests op.
fn buildTestOp(jc: *sys.Ctx, alloc: std.mem.Allocator, t: BuildTestTask) !sys.Result {
    const io = jc.io;
    const wo = jc.store.wo();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const pkg = buildTest(jc, alloc, t.srcs, t.path, &diags) catch |err| {
        if (diags.count() > 0) return .{ .err = try compileFailure(jc, err, &diags) };
        return err;
    };
    return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(spore.Package, io, wo, pkg) } };
}

// compileOp compiles one package's files against its already-compiled imports
// using the in-process LocalCompilation, constant-folding through a
// RemoteEval so every fold is itself a cacheable mvm.eval child job. The
// spore Session owns the graph, so this op does not recurse; it is the
// job-backed half of the spore Compilation service.
fn compileOp(jc: *sys.Ctx, alloc: std.mem.Allocator, t: CompileTask) !sys.Result {
    const io = jc.io;
    const wo = jc.store.wo();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();

    const files = try alloc.alloc(spore.File, t.files.len);
    for (t.files, 0..) |f, i| files[i] = .{ .name = f.name, .contents = f.contents };
    const entries = try alloc.alloc(spore.Compilation.ImportTable.Entry, t.imports.len);
    for (t.imports, 0..) |im, i| entries[i] = .{ .raw_path = im.raw_path, .package = im.package };
    const embed_entries = try alloc.alloc(spore.EmbedTable.Entry, t.embeds.len);
    for (t.embeds, 0..) |e, i| embed_entries[i] = .{ .path = e.path, .contents = e.contents };
    const expected = try alloc.alloc(spore.Expected.Entry, t.expected.len);
    for (t.expected, 0..) |e, i| expected[i] = .{ .name = e.name, .ty = e.ty };
    const bindings = try alloc.alloc(spore.Binding, t.bindings.len);
    for (t.bindings, 0..) |b, i| bindings[i] = .{ .name = b.name, .value = b.value };

    var remote = job_compilation.RemoteEval.init(jc.*);
    var lc = spore.LocalCompilation.init(alloc, remote.mvm());
    const c = lc.compilation();
    const pkg = c.compile(io, alloc, jc.store.ro(), wo, files, .{ .entries = entries }, .{ .entries = embed_entries }, .{ .entries = expected }, bindings, &diags) catch |err| {
        if (diags.count() > 0) return .{ .err = try compileFailure(jc, err, &diags) };
        return err;
    };
    if (diags.count() > 0) return .{ .err = try compileFailure(jc, error.CompileFailed, &diags) };
    return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(spore.Package, io, wo, pkg) } };
}

/// TestSpawner is the per-test concurrency hook passed to
/// spore.Session.runTests.
const TestSpawner = struct {
    jc: *sys.Ctx,
    /// do_not_cache records that a test's mvm.apply child result was marked
    /// do_not_cache (the test read a cache mount). Tests run concurrently, so
    /// the flag is atomic. See Result.Ok.do_not_cache.
    do_not_cache: std.atomic.Value(bool) = .init(false),
};

/// TestSpawn is the opaque Spawned handle for one test: it holds the child's
/// id (re-fetched at wait time, since the parent's children array can
/// reallocate between spawns) and the owning context.
const TestSpawn = struct {
    jc: *sys.Ctx,
    alloc: std.mem.Allocator,
    id: sys.Ctx.JobHandle,
};

fn testSpawn(data: *anyopaque, alloc: std.mem.Allocator, io: std.Io, proc: myc.AnyValue) anyerror!spore.Session.Spawned {
    const ts: *TestSpawner = @ptrCast(@alignCast(data));
    const jc = ts.jc;

    // The test Proc's value is a typed Proc given as an AnyValue (its type
    // carries In/Out); apply it (via mvm.apply) to a `testing.T` input
    // (currently the empty product).
    const input = try zigcelium.makeAnyValue(myc.Unit, io, jc.store.wo(), myc.Unit{ .data = .{} });

    const apply_task = mvm.ApplyTask{
        .main = proc,
        .input = input,
    };
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(mvm.OP_APPLY),
        .input = try exec_root.task_marshaller.makeAnyValue(mvm.ApplyTask, io, jc.store.wo(), apply_task),
    };
    const id = try jc.spawn(task, jc.budget);
    const h = try alloc.create(TestSpawn);
    h.* = .{ .jc = jc, .alloc = alloc, .id = id };
    return @ptrCast(h);
}

fn testStart(data: *anyopaque, spawned: spore.Session.Spawned) anyerror!void {
    _ = data;
    const h: *TestSpawn = @ptrCast(@alignCast(spawned));
    try h.jc.start(h.id);
}

fn testWait(data: *anyopaque, io: std.Io, spawned: spore.Session.Spawned) anyerror!spore.Session.WaitResult {
    const ts: *TestSpawner = @ptrCast(@alignCast(data));
    const h: *TestSpawn = @ptrCast(@alignCast(spawned));
    const fut = try h.jc.future(h.id);
    const res = try fut.await(io);
    h.alloc.destroy(h);
    if (res == .ok and res.ok.do_not_cache) ts.do_not_cache.store(true, .monotonic);
    return switch (res) {
        .ok => .{ .err = null },
        .err => |e| .{ .err = e },
    };
}

// runTestsOp builds the package at `t.path` (including `_test.sp` sources, as a
// spore.build_test child job) and then runs every test through the
// test-running logic in spore.Session, spawning a concurrent mvm.apply
// child job per test as the spawner. The result is the marshalled
// `(List (Product String TestOutcome))`.
fn runTestsOp(jc: *sys.Ctx, alloc: std.mem.Allocator, t: RunTestsTask) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();
    const wo = jc.store.wo();

    // Build (with tests) as a child job; read the Package back.
    const build_task = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_BUILD_TEST),
        .input = try exec_root.task_marshaller.makeAnyValue(BuildTestTask, io, wo, .{ .srcs = t.srcs, .path = t.path }),
    };
    const build_id = try jc.spawn(build_task, jc.budget);
    try jc.start(build_id);
    const compile_fut = try jc.future(build_id);
    const compile_res = try compile_fut.await(io);

    const pkg = switch (compile_res) {
        .ok => |v| try exec_root.task_marshaller.unwrapAnyValue(spore.Package, io, alloc, ro, v.value),
        .err => return compile_res,
    };

    var ts = TestSpawner{ .jc = jc };
    const runner = spore.Session.Runner{
        .data = @ptrCast(&ts),
        .spawn = testSpawn,
        .start = testStart,
        .wait = testWait,
    };
    const result = try spore.Session.runTests(alloc, io, ro, wo, pkg, runner);
    return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(spore.Session.RunResult, io, wo, result), .do_not_cache = ts.do_not_cache.load(.monotonic) } };
}

/// PackageRun bundles a package's path (fully prefixed) with the id of its
/// spawned spore.run_tests child. The child is re-fetched by id at await time,
/// since the parent's children array reallocates between spawns.
const PackageRun = struct {
    path: []const u8,
    id: sys.Ctx.JobHandle,
};

/// runAllTestsOp walks every source root of `t`, finds each package that has
/// tests (a directory containing a `_test.sp` source), and runs that package's
/// tests as a concurrent spore.run_tests child job. The aggregated result is
/// `(List (Product String (List (Product String TestOutcome))))`, one entry
/// per test-bearing package: the package's prefixed path and its per-test
/// outcomes. A package whose tests fail to build or run is recorded as a single
/// failing entry rather than aborting the whole walk.
fn runAllTestsOp(jc: *sys.Ctx, alloc: std.mem.Allocator, t: RunAllTestsTask) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();
    const wo = jc.store.wo();

    // Enumerate the packages with tests across every source, dedup by their
    // (prefixed) build path.
    const paths = try collectTestPackagePaths(alloc, io, ro, t.srcs);
    defer {
        for (paths) |p| alloc.free(p);
        alloc.free(paths);
    }

    // Spawn every package's tests first, without starting: the children array
    // reallocates as children are added, so any pointer taken during the spawn
    // loop is only safe to start/await after the set is complete.
    const runs = try alloc.alloc(PackageRun, paths.len);
    defer alloc.free(runs);
    for (paths, 0..) |path, i| {
        const package_task = RunTestsTask{ .srcs = t.srcs, .path = path };
        const task = sys.Task{
            .op_name = try myccanon.SmallString.init(OP_RUN_TESTS),
            .input = try exec_root.task_marshaller.makeAnyValue(RunTestsTask, io, wo, package_task),
        };
        const id = try jc.spawn(task, jc.budget);
        runs[i] = .{ .path = path, .id = id };
    }
    for (runs) |r| {
        try jc.start(r.id);
    }

    // Await each and marshal the aggregated groups.
    const groups = try alloc.alloc(spore.Session.PackageResults, paths.len);
    defer alloc.free(groups);
    var do_not_cache = false;
    for (paths, 0..) |_, i| {
        const fut = try jc.future(runs[i].id);
        const res = try fut.await(io);
        if (res == .ok and res.ok.do_not_cache) do_not_cache = true;
        const package = try myc.String.init(io, wo, runs[i].path);
        groups[i] = switch (res) {
            .ok => |v| .{
                .package = package,
                .results = try exec_root.task_marshaller.unwrapAnyValue(spore.Session.RunResult, io, alloc, ro, v.value),
            },
            .err => |e| .{
                .package = package,
                .results = try spore.Session.failRunResult(io, alloc, ro, wo, runs[i].path, e),
            },
        };
    }
    const all = try zigcelium.marshal([]spore.Session.PackageResults, io, wo, groups);
    return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(spore.Session.AllResults, io, wo, all), .do_not_cache = do_not_cache } };
}

/// collectTestPackagePaths walks each source root and returns the prefixed
/// build paths of every directory that directly contains a `_test.sp` source
/// file (i.e. the packages with tests). Dirs at a source root (parent "") and
/// duplicate paths across sources are omitted.
fn collectTestPackagePaths(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, sources: []const Source) ![][]const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (paths.items) |p| alloc.free(p);
        paths.deinit(alloc);
    }
    var seen = std.StringHashMap(void).init(alloc);
    defer seen.deinit();

    for (sources) |src| {
        var it = wantfs.Iter.init(io, alloc, ro, src.root, .{}) catch continue;
        defer it.deinit();

        // The parent dirs (relative to this source) that hold a _test.sp file.
        var parents = std.StringHashMap(void).init(alloc);
        defer parents.deinit();
        while (try it.next(io)) |e| {
            if (e.key.end_at == 0) continue; // only extent entries are files
            if (!std.mem.endsWith(u8, e.key.path, "_test.sp")) continue;
            const parent = parentDir(e.key.path) orelse continue; // skip root-level
            const dup = try alloc.dupe(u8, parent);
            errdefer alloc.free(dup);
            try parents.put(dup, {});
        }
        var pit = parents.iterator();
        while (pit.next()) |kv| {
            const parent = kv.key_ptr.*;
            // The package path is the source's prefix plus the relative dir; an
            // unnamed source contributes the relative dir alone.
            const full = if (src.prefix.len > 0)
                try std.fmt.allocPrint(alloc, "{s}{s}", .{ src.prefix, parent })
            else
                try alloc.dupe(u8, parent);
            errdefer alloc.free(full);
            if (seen.contains(full)) continue;
            const key = try alloc.dupe(u8, full);
            errdefer alloc.free(key);
            try seen.put(key, {});
            try paths.append(alloc, full);
        }
    }
    return paths.toOwnedSlice(alloc);
}

/// parentDir returns the directory component of `path` (everything up to the
/// last slash), or null when there is none.
fn parentDir(path: []const u8) ?[]const u8 {
    const i = std.mem.lastIndexOfScalar(u8, path, '/') orelse return null;
    return path[0..i];
}

// runOp compiles the package (as a child job) and runs its entrypoint (as an
// mvm.apply child job), all within this single root spore.run job. The mvm
// result (an arbitrary bit pattern) is forwarded to the caller.
fn runOp(jc: *sys.Ctx, alloc: std.mem.Allocator, t: RunTask) !sys.Result {
    const io = jc.io;
    const ro = jc.store.ro();
    const wo = jc.store.wo();

    // Compile: submit a compile task for the same sources and read the built
    // Package back from its result.
    const build_task = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_BUILD),
        .input = try exec_root.task_marshaller.makeAnyValue(BuildTask, io, wo, .{ .srcs = t.srcs, .path = t.path }),
    };
    const build_id = try jc.spawn(build_task, jc.budget);
    try jc.start(build_id);
    const compile_fut = try jc.future(build_id);
    const compile_res = try compile_fut.await(io);

    const pkg = switch (compile_res) {
        .ok => |v| try exec_root.task_marshaller.unwrapAnyValue(spore.Package, io, alloc, ro, v.value),
        .err => return compile_res,
    };
    var init = try pkg.main(io, alloc, ro);

    // An SExpr entry is a Lazy; force it so the entrypoint is the value the
    // expression produced (which may itself be a Proc).
    if (init._type.type2.code == myc.TypeCode.LAZY) {
        const prog = try myc.load(myc.AnyProg, io, ro, init.ref.cast(myc.AnyProg));
        const lazy = myc.Lazy(myc.AnyValue){ .prog = prog };
        init = try mvm_root.doEval(myc.AnyValue, io, alloc, ro, wo, lazy);
    }

    // The entrypoint must be a typed Proc given as an AnyValue (its type
    // carries In/Out). Anything else is not something `run` can execute: hand
    // back a Failure that names the offending value (e.g. a script whose last
    // expression is a literal).
    var input = try zigcelium.makeAnyValue(myccanon.NS, io, wo, t.ns);
    {
        var ht = try myc.ManagedType.init(io, alloc, ro, init._type);
        defer ht.deinit();
        const pd = switch (ht.x) {
            .proc => |p| p,
            else => return .{ .err = try notAProcFailure(jc, alloc, init) },
        };
        if (pd.in.type2.code == myc.TypeCode.PRODUCT and pd.in.type2.data == 0) {
            input = try zigcelium.makeAnyValue(myc.Unit, io, wo, myc.Unit{ .data = .{} });
        }
    }

    // Run: apply the entrypoint Proc to the input via mvm.apply.
    const apply_task = mvm.ApplyTask{ .main = init, .input = input };
    const run_task = sys.Task{
        .op_name = try myccanon.SmallString.init(mvm.OP_APPLY),
        .input = try exec_root.task_marshaller.makeAnyValue(mvm.ApplyTask, io, wo, apply_task),
    };
    const run_id = try jc.spawn(run_task, jc.budget);
    try jc.start(run_id);
    const run_fut = try jc.future(run_id);
    return try run_fut.await(io);
}

test "spore.build Task marshals and unmarshals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    const io = std.testing.io;
    var w = try wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "a.sp", 0o100644, ".x = 1\n");
    const root = try w.flush(io);

    const task = BuildTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "a.sp" };
    const av = try exec_root.task_marshaller.makeAnyValue(BuildTask, std.testing.io, store.wo(), task);
    const got = try exec_root.task_marshaller.unwrapAnyValue(BuildTask, std.testing.io, alloc, store.ro(), av);

    try std.testing.expectEqualStrings("a.sp", got.path);
    try std.testing.expectEqual(@as(usize, 1), got.srcs.len);
}

test "spore.build Task syncs across stores" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var src = stores.Mem.init(alloc);
    defer src.deinit();
    var dst = stores.Mem.init(alloc);
    defer dst.deinit();

    const io = std.testing.io;
    var w = try wantfs.Writer.init(alloc, src.wo());
    defer w.deinit();
    try w.putFile(io, "a.sp", 0o100644, ".x = 1\n");
    const root = try w.flush(io);

    const task = BuildTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "a.sp" };
    const av = try exec_root.task_marshaller.makeAnyValue(BuildTask, std.testing.io, src.wo(), task);
    const stask = sys.Task{ .op_name = try myccanon.SmallString.init("spore.eval"), .input = av };

    // Opaque refs are not copied by task sync: the source FS and every blob it
    // references must already be in the destination. Materialize it first,
    // then task sync only has to confirm it is present.
    try root.myceliumSync(std.testing.io, alloc, src.ro(), dst.wo());
    try zigcelium.sync(sys.Task, std.testing.io, alloc, src.ro(), dst.wo(), stask);

    var cids = [_]stores.CID{root.index.ref};
    try std.testing.expect(try dst.ro().existsAll(std.testing.io, &cids));
}

test "spore.run Task marshals and unmarshals a namespace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    const ns = try myccanon.makeNS(std.testing.io, store.wo(), &.{});
    const task = RunTask{ .srcs = &.{}, .path = "a.sp", .ns = ns };
    const av = try exec_root.task_marshaller.makeAnyValue(RunTask, std.testing.io, store.wo(), task);
    const got = try exec_root.task_marshaller.unwrapAnyValue(RunTask, std.testing.io, alloc, store.ro(), av);

    try std.testing.expectEqual(ns.ref.cid, got.ns.ref.cid);
}

test "spore.run passes the task namespace through to mvm.apply" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.putFile(io, "mod/app.sp", 0o100644, ".entry = \\() B8 {42}\nentry\n");
    const root = try w.flush(io);

    // A populated namespace: one well-known key bound to a non-sys port token.
    // The port borrows this writer, which the test frame keeps alive. It backs
    // onto the test's tmp dir, never the real stdout: a guest write there
    // would land in the test runner's protocol stream (see DEV.md).
    var stdout_file = try tmp.dir.createFile(io, "port-stdout.txt", .{});
    defer stdout_file.close(io);
    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(stdout_file, io, &stdout_buf);
    const port = try system.add_port(.{ .bytes_out = &stdout_writer.interface });
    const entry = myccanon.NSEntry{
        .key = try myc.String.init(io, rw.wo(), "stdout"),
        .value = try zigcelium.makeAnyValue(myc.Port(void, void), io, rw.wo(), port),
    };
    var entries = [_]myccanon.NSEntry{entry};
    const ns = try myccanon.makeNS(io, rw.wo(), entries[0..]);

    const task = RunTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "mod", .ns = ns };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN),
        .input = try exec_root.task_marshaller.makeAnyValue(RunTask, io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const value = try zigcelium.unwrapAnyValue(u8, io, alloc, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 42), value);
}

test "spore.run executes an entry point and returns a bit pattern" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    var w = try wantfs.Writer.init(std.testing.allocator, rw.wo());
    defer w.deinit();
    try w.putFile(io, "mod/app.sp", 0o100644, ".entry = \\() B8 {42}\nentry\n");
    const root = try w.flush(io);

    const ns = try myccanon.makeNS(io, rw.wo(), &.{});
    const task = RunTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "mod", .ns = ns };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN),
        .input = try exec_root.task_marshaller.makeAnyValue(RunTask, std.testing.io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const value = try zigcelium.unwrapAnyValue(u8, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 42), value);
}

test "spore.run reports a literal package main as not a proc" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const rw = system.store.rw();
    var w = try wantfs.Writer.init(std.testing.allocator, rw.wo());
    defer w.deinit();
    // A package's main can be any value; this one is a string, so run fails.
    try w.putFile(io, "mod/app.sp", 0o100644, "\"hello\"\n");
    const source = try w.flush(io);

    const ns = try myccanon.makeNS(io, rw.wo(), &.{});
    const task = RunTask{ .srcs = &.{.{ .prefix = "", .root = source }}, .path = "mod", .ns = ns };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN),
        .input = try exec_root.task_marshaller.makeAnyValue(RunTask, std.testing.io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const res = try result[1].await();
    const err_val = switch (res) {
        .ok => return error.Unexpected,
        .err => |v| v,
    };
    const fail = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, std.testing.io, std.testing.allocator, rw.ro(), err_val);
    defer {
        std.testing.allocator.free(fail.code);
        std.testing.allocator.free(fail.message);
        std.testing.allocator.free(fail.trace);
    }
    try std.testing.expectEqualStrings("NotAProc", fail.code);
    try std.testing.expect(std.mem.indexOf(u8, fail.message, "want host-run doesn't know what to do with") != null);
}

test "spore.run fails when the package has no main" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const rw = system.store.rw();
    var w = try wantfs.Writer.init(std.testing.allocator, rw.wo());
    defer w.deinit();
    try w.putFile(io, "mod/app.sp", 0o100644, ".x = 1\n");
    const source = try w.flush(io);

    const ns = try myccanon.makeNS(io, rw.wo(), &.{});
    const task = RunTask{ .srcs = &.{.{ .prefix = "", .root = source }}, .path = "mod", .ns = ns };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN),
        .input = try exec_root.task_marshaller.makeAnyValue(RunTask, std.testing.io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const res = try result[1].await();
    switch (res) {
        .ok => return error.Unexpected,
        .err => {},
    }
}

test "spore.run reports a non-proc script result" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const rw = system.store.rw();
    var w = try wantfs.Writer.init(std.testing.allocator, rw.wo());
    defer w.deinit();
    // A single-file path is a one-file package; this one's unassigned
    // expression is a literal, so its entrypoint is not a Proc.
    try w.putFile(io, "app.sp", 0o100644, "42\n");
    const source = try w.flush(io);

    const ns = try myccanon.makeNS(io, rw.wo(), &.{});
    const task = RunTask{ .srcs = &.{.{ .prefix = "", .root = source }}, .path = "app.sp", .ns = ns };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN),
        .input = try exec_root.task_marshaller.makeAnyValue(RunTask, io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const res = try result[1].await();
    const err_val = switch (res) {
        .ok => return error.Unexpected,
        .err => |v| v,
    };
    const fail = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, io, std.testing.allocator, rw.ro(), err_val);
    defer {
        std.testing.allocator.free(fail.code);
        std.testing.allocator.free(fail.message);
        std.testing.allocator.free(fail.trace);
    }
    try std.testing.expectEqualStrings("NotAProc", fail.code);
    try std.testing.expect(std.mem.indexOf(u8, fail.message, "want host-run doesn't know what to do with") != null);
}

test "spore.eval Task syncs a directory tree across stores" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var src = stores.Mem.init(alloc);
    defer src.deinit();
    var dst = stores.Mem.init(alloc);
    defer dst.deinit();

    const io = std.testing.io;
    var w = try wantfs.Writer.init(alloc, src.wo());
    defer w.deinit();
    try w.startFile(io, "mod/", 0o040000);
    try w.putFile(io, "mod/a.sp", 0o100644, ".a = 1\n");
    try w.putFile(io, "mod/b.sp", 0o100644, ".b = 2\n");
    const root = try w.flush(io);

    const task = BuildTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "mod" };
    const av = try exec_root.task_marshaller.makeAnyValue(BuildTask, std.testing.io, src.wo(), task);
    const stask = sys.Task{ .op_name = try myccanon.SmallString.init("spore.eval"), .input = av };

    // Opaque refs are not copied by task sync: the source FS and every blob it
    // references must already be in the destination. Materialize it first.
    try root.myceliumSync(std.testing.io, alloc, src.ro(), dst.wo());
    try zigcelium.sync(sys.Task, std.testing.io, alloc, src.ro(), dst.wo(), stask);

    var it = try wantfs.Iter.init(std.testing.io, alloc, src.ro(), root, .{});
    defer it.deinit();
    while (try it.next(std.testing.io)) |ent| {
        switch (ent.value) {
            .extent => |ext| {
                var cids = [_]stores.CID{ext.ref};
                try std.testing.expect(try dst.ro().existsAll(std.testing.io, &cids));
            },
            .info => {},
        }
    }
}

test "spore.run with multiple source files" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();

    const io = std.testing.io;
    var w = try wantfs.Writer.init(std.testing.allocator, rw.wo());
    defer w.deinit();
    try w.startFile(io, "mod/", 0o040000);
    try w.putFile(io, "mod/app.sp", 0o100644, ".entry = \\() B8 {77}\nentry\n");
    try w.putFile(io, "mod/lib.sp", 0o100644, ".h = 99\n");
    const root = try w.flush(io);

    const ns = try myccanon.makeNS(io, rw.wo(), &.{});
    const task = RunTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "mod", .ns = ns };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN),
        .input = try exec_root.task_marshaller.makeAnyValue(RunTask, std.testing.io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const value = try zigcelium.unwrapAnyValue(u8, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 77), value);
}

test "spore.build surfaces diagnostics in the failure value" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const rw = system.store.rw();
    var w = try wantfs.Writer.init(std.testing.allocator, rw.wo());
    defer w.deinit();
    try w.putFile(io, "mod/app.sp", 0o100644, ".bad = \\() B8 {missing}\n");
    const root = try w.flush(io);

    const task = BuildTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "mod" };
    const spawned = try spawnBuild(std.testing.io, &system, rw.ro(), rw.wo(), task);
    const res = try spawned[1].await();

    // The compile op fails, marshalling the diagnostics into the err value.
    const err_val = switch (res) {
        .ok => return error.Unexpected,
        .err => |v| v,
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cf = try exec_root.task_marshaller.unwrapAnyValue(spore.CompileFailure, std.testing.io, arena.allocator(), rw.ro(), err_val);
    try std.testing.expectEqualStrings("CompileFailed", cf.code);
    try std.testing.expectEqual(@as(usize, 1), cf.files.len);
    try std.testing.expectEqualStrings("mod/app.sp", cf.files[0].name);
    try std.testing.expect(std.mem.indexOf(u8, cf.files[0].contents, ".bad =") != null);
    try std.testing.expectEqual(@as(usize, 1), cf.files[0].newlines.len);
    try std.testing.expectEqual(@as(u32, 23), cf.files[0].newlines[0]);
    try std.testing.expectEqual(@as(usize, 1), cf.diagnostics.len);
    try std.testing.expectEqual(@as(u32, 1), cf.diagnostics[0].line_beg);
    try std.testing.expect(std.mem.indexOf(u8, cf.diagnostics[0].msg, "undefined symbol") != null);

    var rendered: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.testing.expect(try spore.renderTaskFailure(std.testing.io, arena.allocator(), rw.ro(), err_val, &rendered.writer, .{}));
    try std.testing.expect(std.mem.indexOf(u8, rendered.written(), "mod/app.sp:1:") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.written(), "undefined symbol") != null);
}

test "spore.build qualifies diagnostics from an imported package" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const rw = system.store.rw();
    var w = try wantfs.Writer.init(std.testing.allocator, rw.wo());
    defer w.deinit();
    try w.putFile(io, "app/app.sp", 0o100644, "d = (#import \"dep\")\n.use = d.x\n");
    try w.putFile(io, "dep/dep.sp", 0o100644, ".real = missing\n");
    const root = try w.flush(io);

    const task = BuildTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "app" };
    const spawned = try spawnBuild(io, &system, rw.ro(), rw.wo(), task);
    const res = try spawned[1].await();
    const err_val = switch (res) {
        .ok => return error.Unexpected,
        .err => |v| v,
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var rendered: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.testing.expect(try spore.renderTaskFailure(io, arena.allocator(), rw.ro(), err_val, &rendered.writer, .{}));
    try std.testing.expect(std.mem.indexOf(u8, rendered.written(), "dep/dep.sp:1:") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.written(), ".real = missing") != null);
}

test "spore.renderTaskFailure renders plain failures and strings, not arbitrary values" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const ro = store.ro();

    const Plain = struct { code: []const u8, message: []const u8, trace: []const u8 };
    const failure = try exec_root.task_marshaller.makeAnyValue(Plain, io, store.wo(), .{
        .code = "PlanFailed",
        .message = "WANT:1:1-1:2: undefined symbol 'x'",
        .trace = "",
    });
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.testing.expect(try spore.renderTaskFailure(io, alloc, ro, failure, &out.writer, .{}));
    try std.testing.expectEqualStrings("PlanFailed: WANT:1:1-1:2: undefined symbol 'x'", out.written());

    out.clearRetainingCapacity();
    const text = try zigcelium.makeAnyValue([]const u8, io, store.wo(), @as([]const u8, "boom-message"));
    try std.testing.expect(try spore.renderTaskFailure(io, alloc, ro, text, &out.writer, .{}));
    try std.testing.expectEqualStrings("boom-message", out.written());

    out.clearRetainingCapacity();
    const StructValue = struct { a: u32, b: []const u8 };
    const opaque_value = try exec_root.task_marshaller.makeAnyValue(StructValue, io, store.wo(), .{ .a = 7, .b = "x" });
    try std.testing.expect(!try spore.renderTaskFailure(io, alloc, ro, opaque_value, &out.writer, .{}));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "spore.run spawns a compile child and an mvm.apply child" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const rw = system.store.rw();
    var w = try wantfs.Writer.init(std.testing.allocator, rw.wo());
    defer w.deinit();
    try w.putFile(io, "mod/app.sp", 0o100644, ".entry = \\() B8 {7}\nentry\n");
    const root = try w.flush(io);

    const ns = try myccanon.makeNS(io, rw.wo(), &.{});
    const task = RunTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "mod", .ns = ns };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN),
        .input = try exec_root.task_marshaller.makeAnyValue(RunTask, std.testing.io, rw.wo(), task),
    };

    const result = try system.spawn(rw.ro(), stask);
    const root_job = result[1];
    const res = try root_job.await();

    // A single root job orchestrates a compile child and an mvm.apply child.
    try std.testing.expectEqual(@as(usize, 2), root_job.children.?.jobs.items.len);

    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const value = try zigcelium.unwrapAnyValue(u8, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 7), value);
}

test "spore.build returns a marshalled Package" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    var w = try wantfs.Writer.init(std.testing.allocator, rw.wo());
    defer w.deinit();
    try w.putFile(io, "mod/app.sp", 0o100644, ".entry = \\() B8 {1}\nentry\n");
    const root = try w.flush(io);

    const task = BuildTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "mod" };
    const spawned = try spawnBuild(std.testing.io, &system, rw.ro(), rw.wo(), task);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const pkg = try exec_root.task_marshaller.unwrapAnyValue(spore.Package, std.testing.io, std.testing.allocator, rw.ro(), got);
    defer pkg.deinit(std.testing.allocator);
    _ = try pkg.main(std.testing.io, std.testing.allocator, rw.ro());
}

test "spore.build compiles a package through a cached spore.compile job" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.startFile(io, "app/", 0o040000);
    try w.putFile(io, "app/app.sp", 0o100644, "d = (#import \"dep\")\n.use = d.sentinel\n");
    try w.startFile(io, "dep/", 0o040000);
    try w.putFile(io, "dep/dep.sp", 0o100644, ".real = 1\n");
    const root = try w.flush(io);

    // Compile a sentinel "dep" package (exporting `.sentinel`, not `.real`) and
    // seed it as dep's spore.compile result. app imports `dep.sentinel`, so the
    // build succeeds only if the Session takes dep from the per-package cache
    // instead of recompiling it from dep.sp.
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    var le = spore.LocalEval{};
    var lc = spore.LocalCompilation.init(alloc, le.mvm());
    const sentinel_files = [_]spore.File{.{ .name = "dep.sp", .contents = ".sentinel = 1\n" }};
    const sentinel_mod = try lc.compilation().compile(io, alloc, rw.ro(), rw.wo(), sentinel_files[0..], .{ .entries = &.{} }, .{}, .{}, &.{}, &diags);
    defer sentinel_mod.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    const dep_files = [_]CompileFile{.{ .name = "dep.sp", .contents = ".real = 1\n" }};
    const dep_task = try makeTask(io, rw.wo(), OP_COMPILE, CompileTask, CompileTask{
        .files = dep_files[0..],
        .imports = &.{},
    });
    const sentinel_av = try exec_root.task_marshaller.makeAnyValue(spore.Package, io, rw.wo(), sentinel_mod);
    try system.execs.cache.put(io, dep_task, sys.FQJobID{ .created_at = 1, .random = 2 }, sentinel_av);

    const task = BuildTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "app" };
    const spawned = try spawnBuild(io, &system, rw.ro(), rw.wo(), task);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const pkg = try exec_root.task_marshaller.unwrapAnyValue(spore.Package, io, alloc, rw.ro(), got);
    defer pkg.deinit(alloc);
    // app compiled against the cached sentinel, so `.use` resolved and app
    // carries its single export.
    try std.testing.expectEqual(@as(usize, 1), pkg.ns.len);
}

const runSnippet = struct {
    fn run(tmp: std.testing.TmpDir, source: []const u8, comptime T: type, expected: T) !void {
        var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
        defer system.deinit();
        const rw = system.store.rw();
        const io = std.testing.io;
        var w = try wantfs.Writer.init(std.testing.allocator, rw.wo());
        defer w.deinit();
        try w.putFile(io, "mod/app.sp", 0o100644, source);
        const seg = try w.flush(io);
        const root = try seg.clone(std.testing.allocator);
        defer root.deinit(std.testing.allocator);
        const ns = try myccanon.makeNS(io, rw.wo(), &.{});
        const task = RunTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "mod", .ns = ns };
        const stask = sys.Task{
            .op_name = try myccanon.SmallString.init(OP_RUN),
            .input = try exec_root.task_marshaller.makeAnyValue(RunTask, std.testing.io, rw.wo(), task),
        };
        const spawned = try system.spawn(rw.ro(), stask);
        const res = try spawned[1].await();
        const got = switch (res) {
            .ok => |v| v.value,
            .err => return error.Unexpected,
        };
        // A snippet whose entry def declares AnyValue (or Unit) returns a real
        // erased AnyValue cell; unwrap it to the value it carries before the
        // typed unwrap.
        var value_av = got;
        if (got._type.type2 == myc.Type2.AnyValue) {
            value_av = try myc.load(myc.AnyValue, io, rw.ro(), got.ref.cast(myc.AnyValue));
        }
        const value = try zigcelium.unwrapAnyValue(T, std.testing.io, std.testing.allocator, rw.ro(), value_av);
        try std.testing.expectEqual(expected, value);
    }
};

test "spore.run executes a lambda with an assignment" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runSnippet.run(tmp, ".f = \\() B8 { x = (B8 42) x }\nf\n", u8, @as(u8, 42));
}

test "spore.run executes a def with a lambda body" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runSnippet.run(tmp, ".f = \\() Unit {(B8 42)}\nf\n", u8, @as(u8, 42));
}

test "spore.run executes a lambda with a parameter" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // B8 is used here because the spore.run op's exec path has a CID mismatch
    // for 32+ bit type descriptors between the VM's internal store and
    // deriveAnyType. B8 inference works and proves the mechanism is sound.
    try runSnippet.run(tmp, ".id = \\(x: B8) B8 {x}\n.f = \\() AnyValue {(#anyValue (id 5))}\nf\n", u8, @as(u8, 5));
}

test "spore.run assignments bind multiple variables and returns the named one" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runSnippet.run(tmp, ".f = \\() B8 { a = (B8 1) b = (B8 2) _ = a b }\nf\n", u8, @as(u8, 2));
}

test "spore.run assignment shadowing picks the inner binding" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runSnippet.run(tmp, ".f = \\() B8 { a = (B8 1) a = (B8 2) a }\nf\n", u8, @as(u8, 2));
}

test "spore.run assignment body may use an outer binding" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runSnippet.run(tmp, ".f = \\() B8 { a = (B8 7) b = a b }\nf\n", u8, @as(u8, 7));
}

test "spore.run applies xor to two bits and returns the XOR" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // xor(1,1) = 0 (a single bit)
    try runSnippet.run(tmp, ".f = \\() B1 {(#xor 1 1)}\nf\n", u1, @as(u1, 0));
}

test "spore.run applies xor to differing bits and returns 1" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // xor(1,0) = 1 (a single bit)
    try runSnippet.run(tmp, ".f = \\() B1 {(#xor 1 0)}\nf\n", u1, @as(u1, 1));
}

test "spore.run reads a regular input parameter" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // id(a) returns its B8 parameter, so run's call id(5) yields 5 as u8.
    try runSnippet.run(tmp, ".id = \\(a: B8) B8 {a}\n.f = \\() AnyValue {(#anyValue (id 5))}\nf\n", u8, @as(u8, 5));
}

test "mvm.apply runs a proc synced from a foreign store" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();
    const rw = system.store.rw();

    // Compile a proc that returns a list of strings into a foreign store: the
    // prog blob and its data section (the string constants) exist only there.
    // If sync fails to carry them over, the job cannot build the list.
    var src = stores.Mem.init(alloc);
    defer src.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    var le = spore.LocalEval{};
    var lc = spore.LocalCompilation.init(alloc, le.mvm());
    const c = lc.compilation();
    const files = [_]spore.File{.{ .name = "a.sp", .contents = ".m = \\() AnyValue {(#anyValue (#list [\"ab\", \"cd\"]))}\n" }};
    const pkg = try c.compile(std.testing.io, alloc, src.ro(), src.wo(), files[0..], .{ .entries = &.{} }, .{}, .{}, &.{}, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    const proc_value = (try myccanon.nsGet(std.testing.io, alloc, src.ro(), pkg.ns, "m")) orelse
        return error.SymbolNotFound;

    const apply_task = mvm.ApplyTask{
        .main = proc_value,
        .input = try zigcelium.makeAnyValue(myc.Unit, std.testing.io, src.wo(), myc.Unit{ .data = .{} }),
    };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(mvm.OP_APPLY),
        .input = try exec_root.task_marshaller.makeAnyValue(mvm.ApplyTask, std.testing.io, src.wo(), apply_task),
    };

    const spawned = try system.spawn(src.ro(), stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    // m is declared AnyValue, so the result is a real erased AnyValue cell;
    // unwrap it to the List it carries.
    var got_av = got;
    if (got._type.type2 == myc.Type2.AnyValue) {
        got_av = try myc.load(myc.AnyValue, std.testing.io, rw.ro(), got.ref.cast(myc.AnyValue));
    }
    const strs = try zigcelium.unwrapAnyValue([]const []const u8, std.testing.io, alloc, rw.ro(), got_av);
    defer alloc.free(strs);
    try std.testing.expectEqual(@as(usize, 2), strs.len);
    try std.testing.expectEqualStrings("ab", strs[0]);
    try std.testing.expectEqualStrings("cd", strs[1]);
}

test "spore.run_tests runs passing and failing tests" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // A package with two tests: one passes, one panics at runtime.
    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.startFile(io, "lib/", 0o040000);
    try w.putFile(io, "lib/t.sp", 0o100644, "(#test \"passes\" \\() Unit {42})\n" ++
        "(#test \"fails\" \\() Unit {(#panic \"boom\")})\n");
    const root = try w.flush(io);

    const task = RunTestsTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "lib" };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN_TESTS),
        .input = try exec_root.task_marshaller.makeAnyValue(RunTestsTask, io, rw.wo(), task),
    };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const entries = try spore.Session.unmarshalResult(alloc, io, rw.ro(), got);
    defer alloc.free(entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);

    var passed = false;
    var failed = false;
    for (entries) |e| {
        const name = try zigcelium.unmarshal([]u8, alloc, io, rw.ro(), e.name);
        defer alloc.free(name);
        if (std.mem.eql(u8, name, "test/passes")) {
            try std.testing.expectEqual(@as(u32, 0), e.outcome.tag);
            passed = true;
        } else if (std.mem.eql(u8, name, "test/fails")) {
            try std.testing.expectEqual(@as(u32, 1), e.outcome.tag);
            failed = true;
        }
    }
    try std.testing.expect(passed);
    try std.testing.expect(failed);
}

test "spore.run_all_tests walks packages and runs every package's tests" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // Two packages with tests: a passes, b has one passing and one failing.
    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.startFile(io, "a/", 0o040000);
    try w.putFile(io, "a/a_test.sp", 0o100644, "(#test \"a passes\" \\() Unit {1})\n");
    try w.startFile(io, "b/", 0o040000);
    try w.putFile(io, "b/b_test.sp", 0o100644, "(#test \"b passes\" \\() Unit {1})\n" ++
        "(#test \"b fails\" \\() Unit {(#panic \"b boom\")})\n");
    const root = try w.flush(io);

    const task = RunAllTestsTask{ .srcs = &.{.{ .prefix = "", .root = root }}, .path = "" };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN_ALL_TESTS),
        .input = try exec_root.task_marshaller.makeAnyValue(RunAllTestsTask, io, rw.wo(), task),
    };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const groups = try zigcelium.unwrapAnyValue([]spore.Session.PackageResults, io, alloc, rw.ro(), got);
    defer alloc.free(groups);
    try std.testing.expectEqual(@as(usize, 2), groups.len);

    var found_a = false;
    var found_b = false;
    for (groups) |g| {
        const package = try zigcelium.unmarshal([]u8, alloc, io, rw.ro(), g.package);
        defer alloc.free(package);
        const results = try zigcelium.unmarshal([]spore.Session.TestEntry, alloc, io, rw.ro(), g.results);
        defer alloc.free(results);
        if (std.mem.eql(u8, package, "a")) {
            try std.testing.expectEqual(@as(usize, 1), results.len);
            try std.testing.expectEqual(@as(u32, 0), results[0].outcome.tag);
            found_a = true;
        } else if (std.mem.eql(u8, package, "b")) {
            try std.testing.expectEqual(@as(usize, 2), results.len);
            var passes: usize = 0;
            var fails: usize = 0;
            for (results) |r| {
                if (r.outcome.tag == 0) passes += 1 else fails += 1;
            }
            try std.testing.expectEqual(@as(usize, 1), passes);
            try std.testing.expectEqual(@as(usize, 1), fails);
            found_b = true;
        }
    }
    try std.testing.expect(found_a);
    try std.testing.expect(found_b);
}

test "spore.run_all_tests runs the stdlib packages' tests" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // Materialize the spore standard library (including each package's
    // _test.sp) into a root and treat it as the sole source, so
    // spore.run_all_tests walks the stdlib's packages. Every stdlib test must
    // pass: a failure here is a broken primitive, not a broken test (the
    // stdlib tests check primitives with #check).
    const stdlib_seg = try materializeStdlibSegment(alloc, io, rw.wo(), spore.Session.StdLib.data);
    defer stdlib_seg.deinit(alloc);
    const task = RunAllTestsTask{ .srcs = &.{.{ .prefix = "", .root = stdlib_seg }}, .path = "" };
    const stask = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_RUN_ALL_TESTS),
        .input = try exec_root.task_marshaller.makeAnyValue(RunAllTestsTask, io, rw.wo(), task),
    };

    const spawned = try system.spawn(rw.ro(), stask);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const groups = try zigcelium.unwrapAnyValue([]spore.Session.PackageResults, io, alloc, rw.ro(), got);
    defer alloc.free(groups);
    // bits, ns, strings, and testing each carry tests.
    try std.testing.expectEqual(@as(usize, 4), groups.len);

    var saw = [_]bool{ false, false, false, false };
    const names = [_][]const u8{ "bits", "ns", "strings", "testing" };
    for (groups) |g| {
        const package = try zigcelium.unmarshal([]u8, alloc, io, rw.ro(), g.package);
        defer alloc.free(package);
        const results = try zigcelium.unmarshal([]spore.Session.TestEntry, alloc, io, rw.ro(), g.results);
        defer alloc.free(results);
        try std.testing.expect(results.len >= 1);
        for (results) |r| {
            try std.testing.expectEqual(@as(u32, 0), r.outcome.tag);
        }
        for (names, 0..) |n, k| {
            if (std.mem.eql(u8, package, n)) saw[k] = true;
        }
    }
    for (saw) |s_| try std.testing.expect(s_);
}

/// materializeStdlibSegment parses an embedded `path -> contents` JSON map of .sp
/// files (the spore stdlib) and writes them into a wantfs.Segment, so the tree can
/// be walked as a source.
fn materializeStdlibSegment(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, data: []const u8) !wantfs.Segment {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.NotJSONObject,
    };
    var keys = std.ArrayList([]const u8).empty;
    defer keys.deinit(alloc);
    var it = obj.iterator();
    while (it.next()) |kv| {
        if (!std.mem.endsWith(u8, kv.key_ptr.*, ".sp")) continue;
        try keys.append(alloc, kv.key_ptr.*);
    }
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    var writer = try wantfs.Writer.init(alloc, wo);
    defer writer.deinit();
    for (keys.items) |path| {
        try writer.putFile(io, path, 0o100644, obj.get(path).?.string);
    }
    return try (try writer.flush(io)).clone(alloc);
}
