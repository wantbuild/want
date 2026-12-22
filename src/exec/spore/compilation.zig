//! JobCompilation is the spore Compilation service backed by a sys.Ctx.
//! Each compile is a `spore.compile` child job, so compilation is cached,
//! single-flighted, observable, and resource-limited like any other job. It
//! lives outside the spore package (which must not depend on the want job
//! system); the Session only sees the erased spore.Compilation vtable.
//!
//! The Session owns the build graph and passes each package's already-loaded
//! files and already-compiled imports in the task. The job does not recurse.
//!
//! RemoteEval is the companion MVM service: the compiler inside a
//! `spore.compile` job constant-folds through it, and every fold becomes a
//! cacheable `mvm.eval` child job.
const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myccanon = @import("myccanon");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const spore = @import("spore");
const exec_spore = @import("spore.zig");
const exec_mvm = @import("../mvm/mvm.zig");

/// JobCompilation wraps a Ctx as a spore Compilation service. The handle
/// owns a copy of the Ctx (a Ctx is a plain handle around its Job); the
/// Job it wraps must outlive the handle. The Session's store must be the
/// job's store (the job reads the task's files/imports from its input store
/// and posts its result into the job store).
pub const JobCompilation = struct {
    jc: sys.Ctx,

    pub fn init(jc: sys.Ctx) JobCompilation {
        return .{ .jc = jc };
    }

    /// compilation returns the erased vtable handle bound to this instance.
    pub fn compilation(self: *JobCompilation) spore.Compilation {
        return .{ .data = @ptrCast(self), .vtable = &vtable };
    }

    const vtable = spore.Compilation.VTable{
        .scanImports = scanImportsImpl,
        .scanEmbeds = scanEmbedsImpl,
        .compile = compileImpl,
        .deinit = deinitImpl,
    };

    fn deinitImpl(data: *anyopaque, allocator: std.mem.Allocator) void {
        _ = data;
        _ = allocator;
        // The JobCompilation is owned by its caller (a local, or a field of
        // the Build that heap-allocated it); nothing to free.
    }

    // scanImports parses the files in-process. Finding imports is pure parsing
    // (no codegen), so routing it through a job would add overhead without
    // buying caching or isolation. It never constant-folds, so an in-process
    // LocalEval backs the throwaway compiler.
    fn scanImportsImpl(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, files: spore.FileSlice) anyerror![][]const u8 {
        _ = data;
        var le = spore.LocalEval{};
        var lc = spore.LocalCompilation.init(alloc, le.mvm());
        return lc.compilation().scanImports(io, alloc, files);
    }

    // scanEmbeds parses the files in-process, like scanImports: finding
    // `#embedFile` paths is pure parsing, so routing it through a job would add
    // overhead without buying caching or isolation.
    fn scanEmbedsImpl(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, files: spore.FileSlice) anyerror![][]const u8 {
        _ = data;
        var le = spore.LocalEval{};
        var lc = spore.LocalCompilation.init(alloc, le.mvm());
        return lc.compilation().scanEmbeds(io, alloc, files);
    }

    fn compileImpl(
        data: *anyopaque,
        io: std.Io,
        alloc: std.mem.Allocator,
        ro: stores.RO,
        wo: stores.WO,
        files: spore.FileSlice,
        imports: spore.Compilation.ImportTable,
        embeds: spore.EmbedTable,
        expected: spore.Expected,
        bindings: []const spore.Binding,
        diags: *spore.Diagnostics,
    ) anyerror!spore.Package {
        const self: *JobCompilation = @ptrCast(@alignCast(data));
        const jc = &self.jc;

        const task_files = try alloc.alloc(exec_spore.CompileFile, files.len);
        defer alloc.free(task_files);
        for (files, 0..) |f, i| task_files[i] = .{ .name = f.name, .contents = f.contents };
        const task_imports = try toCompileImports(io, alloc, ro, jc.store.wo(), imports);
        defer alloc.free(task_imports);
        // Embedded file bytes travel by value in the task, so the compile
        // job's cache key covers them: changing an embedded file invalidates
        // the cached package.
        const task_embeds = try toCompileEmbeds(alloc, embeds);
        defer alloc.free(task_embeds);
        // The expected descriptors and bindings travel with the task, so its
        // cache key covers them: each descriptor/value is synced into the job
        // store and referenced by content.
        const task_expected = try alloc.alloc(exec_spore.CompileExpected, expected.entries.len);
        defer alloc.free(task_expected);
        for (expected.entries, 0..) |e, i| {
            try jc.mycelium.pull(io, ro, myc.AnyType, e.ty);
            task_expected[i] = .{ .name = e.name, .ty = e.ty };
        }
        const task_bindings = try toCompileBindings(io, alloc, ro, jc.mycelium, bindings);
        defer alloc.free(task_bindings);

        const ct = exec_spore.CompileTask{
            .files = task_files,
            .imports = task_imports,
            .embeds = task_embeds,
            .expected = task_expected,
            .bindings = task_bindings,
        };
        const av = try runCompileRaw(jc, io, alloc, exec_spore.OP_COMPILE, exec_spore.CompileTask, ct, diags);
        try jc.mycelium.push(io, wo, myc.AnyValue, av);
        return exec_root.task_marshaller.unwrapAnyValue(spore.Package, io, alloc, ro, av);
    }

    // runCompileRaw marshals `task_input` into the job store, spawns `op` as a
    // child job, and awaits it, returning the result AnyValue (which lives in
    // the job store). A compile failure's message is decoded into `diags` and
    // error.CompileFailed is returned. Callers materialize the value into
    // their own store.
    fn runCompileRaw(
        jc: *sys.Ctx,
        io: std.Io,
        alloc: std.mem.Allocator,
        op: []const u8,
        comptime T: type,
        input: T,
        diags: *spore.Diagnostics,
    ) anyerror!myc.AnyValue {
        const task = try exec_spore.makeTask(io, jc.store.wo(), op, T, input);
        const id = try jc.spawn(task, jc.budget);
        try jc.start(id);
        const fut = try jc.future(id);
        const res = try fut.await(io);
        return switch (res) {
            .ok => |v| v.value,
            .err => |e| {
                try decodeFailure(jc, io, alloc, e, diags);
                return error.CompileFailed;
            },
        };
    }
};

/// RemoteEval implements the spore compiler's MVM by spawning an `mvm.eval`
/// child job for every constant fold. The task carries the program and its
/// output descriptor, so each fold is content-addressed and cached like any
/// other task: identical folds share one result across compiles. It lives
/// beside JobCompilation because it needs the job system, which spore itself
/// must not depend on.
pub const RemoteEval = struct {
    jc: sys.Ctx,

    pub fn init(jc: sys.Ctx) RemoteEval {
        return .{ .jc = jc };
    }

    /// mvm returns the erased handle bound to this instance. The instance
    /// must outlive the returned handle.
    pub fn mvm(self: *RemoteEval) spore.MVM {
        return .{ .data = @ptrCast(self), .vtable = &vtable };
    }

    const vtable = spore.MVM.VTable{ .eval = evalImpl };

    fn evalImpl(
        data: *anyopaque,
        io: std.Io,
        alloc: std.mem.Allocator,
        ro: stores.RO,
        wo: stores.WO,
        lazy: myc.AnyLazy,
    ) anyerror!myc.AnyValue {
        _ = alloc;
        const self: *RemoteEval = @ptrCast(@alignCast(data));
        const jc = &self.jc;

        // The compile job runs the compiler against the job store, so the
        // program the compiler posted (`wo`) is already where the child reads
        // it, as is the read side (`ro`). The task carries the program and
        // its output descriptor, making the eval content-addressed and
        // cacheable.
        _ = .{ ro, wo };

        const task = try exec_spore.makeTask(io, jc.store.wo(), exec_mvm.OP_EVAL, exec_mvm.EvalTask, .{
            .prog = lazy.prog,
            .output_type = lazy.out,
        });
        const id = try jc.spawn(task, jc.budget);
        try jc.start(id);
        const fut = try jc.future(id);
        const res = try fut.await(io);
        return switch (res) {
            .ok => |v| v.value,
            .err => error.EvalFailed,
        };
    }
};

// toCompileImports converts the Session's import table into the wire form,
// syncing each package from the Session's store (`ro`) into the job store
// (`dst`). The Session's store normally IS the job store, so each sync is a
// cheap existence check.
fn toCompileImports(
    io: std.Io,
    alloc: std.mem.Allocator,
    ro: stores.RO,
    dst: stores.WO,
    imports: spore.Compilation.ImportTable,
) ![]exec_spore.CompileImport {
    const out = try alloc.alloc(exec_spore.CompileImport, imports.entries.len);
    errdefer alloc.free(out);
    for (imports.entries, 0..) |e, i| {
        // spore.Package is a marshaller type, not a mycelium value, so it goes
        // through the marshaller's sync rather than Ctx.pull.
        try exec_root.task_marshaller.sync(spore.Package, io, alloc, ro, dst, e.package);
        out[i] = .{ .raw_path = e.raw_path, .package = e.package };
    }
    return out;
}

// toCompileEmbeds converts a compile's `#embedFile` table into the wire form.
// The bytes travel by value, so no store sync is needed.
fn toCompileEmbeds(alloc: std.mem.Allocator, embeds: spore.EmbedTable) ![]exec_spore.CompileEmbed {
    const out = try alloc.alloc(exec_spore.CompileEmbed, embeds.entries.len);
    errdefer alloc.free(out);
    for (embeds.entries, 0..) |e, i| out[i] = .{ .path = e.path, .contents = e.contents };
    return out;
}

// toCompileBindings converts a script compile's bindings into the wire form,
// syncing each value from the Session's store (`ro`) into the job store
// (`dst`) so the compile job can read it. The names are borrowed.
fn toCompileBindings(
    io: std.Io,
    alloc: std.mem.Allocator,
    ro: stores.RO,
    ctx: *myc.Ctx,
    bindings: []const spore.Binding,
) ![]exec_spore.CompileBinding {
    const out = try alloc.alloc(exec_spore.CompileBinding, bindings.len);
    errdefer alloc.free(out);
    for (bindings, 0..) |b, i| {
        try ctx.pull(io, ro, @TypeOf(b.value), b.value);
        out[i] = .{ .name = b.name, .value = b.value };
    }
    return out;
}

// PlainFailure is the unmarshalled shape of the spore executor's Failure: a
// product of three strings carrying the error code, a rendered diagnostic
// message, and a trace.
const PlainFailure = struct {
    code: []const u8,
    message: []const u8,
    trace: []const u8,
};

// decodeFailure reads the executor's err payload into `diags`. Spore compile
// failures carry a structured CompileFailure (source files once + positioned
// diagnostics); older or non-compile failures fall back to the plain Failure
// message.
fn decodeFailure(jc: *sys.Ctx, io: std.Io, alloc: std.mem.Allocator, err: myc.AnyValue, diags: *spore.Diagnostics) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    if (exec_root.task_marshaller.unwrapAnyValue(spore.CompileFailure, io, a, jc.store.ro(), err)) |cf| {
        const map = try a.alloc(u32, cf.files.len);
        for (cf.files, 0..) |f, i| map[i] = try diags.addFile(f.name, f.contents);
        for (cf.diagnostics) |d| {
            const file: ?u32 = if (d.file) |fi| (if (fi < map.len) map[fi] else null) else null;
            try diags.appendLocated(d.msg, file, d.line_beg, d.col_beg, d.line_end, d.col_end);
        }
        return;
    } else |_| {}
    const fail = exec_root.task_marshaller.unwrapAnyValue(PlainFailure, io, a, jc.store.ro(), err) catch {
        return;
    };
    const msg = if (fail.message.len > 0) fail.message else fail.code;
    try diags.appendUnlocated(msg);
}

test "JobCompilation compiles a package and a script through jobs" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // A package with one imported file, so the build graph has two nodes.
    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    // wantfs requires keys in ascending order.
    try w.putFile(io, "assets/a.txt", 0o100644, "ay");
    try w.putFile(io, "assets/b.txt", 0o100644, "bee");
    try w.putFile(io, "data.txt", 0o100644, "embedded in a job\n");
    try w.putFile(io, "lib/lib.sp", 0o100644, "a = (#import \"mod/a.sp\")\n.y = 2\n");
    try w.putFile(io, "mod/a.sp", 0o100644, ".x = 1\n");
    const root = try w.flush(io);

    // A parent job to own the Ctx the compilation service spawns from. It is
    // never started: a job that ends refuses new children and cancels the ones
    // it has, so the parent must stay open for the build's compile jobs.
    const parent_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 0)),
    };
    const parent = try system.alloc.create(sys.Job);
    parent.* = try sys.Job.init(&system, null, .init(parent, sys.Job.setupDir), rw.ro(), parent_task, sys.FQJobID.init(io), try sys.hostCost());
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }

    const jc = parent.ctx();
    var jobc = JobCompilation.init(jc);

    var wf = spore.WantFSSource.init(rw.ro(), root);
    var session = try spore.Session.init(alloc, &.{wf.source()}, .{
        .store = rw,
        .compilation = jobc.compilation(),
    });
    defer session.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const pkg = try session.build(io, "lib", &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    // lib exports one symbol (`.y`); its imported file compiled into the same
    // package, so the package has a populated namespace.
    try std.testing.expect(pkg.ns.len > 0);

    // Every constant a compile job folds is a RemoteEval mvm.eval child, and
    // the fold's task is cacheable, so its result is in the executor cache.
    var eval_jobs: usize = 0;
    var eval_task: ?sys.Task = null;
    for (parent.children.?.jobs.items) |child| {
        const child_name = child.task.op_name;
        if (!std.mem.eql(u8, child_name.str(), exec_spore.OP_COMPILE)) continue;
        const grandchildren = child.children orelse continue;
        for (grandchildren.jobs.items) |grandchild| {
            const grandchild_name = grandchild.task.op_name;
            if (std.mem.eql(u8, grandchild_name.str(), exec_mvm.OP_EVAL)) {
                eval_jobs += 1;
                if (eval_task == null) eval_task = grandchild.task;
            }
        }
    }
    try std.testing.expect(eval_jobs > 0);
    try std.testing.expect(eval_task != null);
    const cached = try system.execs.cache.get(std.testing.allocator, io, eval_task.?);
    try std.testing.expect(cached != null);

    // evalScript compiles the single-file package through spore.compile with
    // an expected-type map and evaluates its entry.
    const v = try session.evalScript(u8, io, alloc, ".f = \\() B8 {7}\n(f)\n");
    try std.testing.expectEqual(@as(u8, 7), v);

    // An #embedFile in a job-compiled script travels in the compile task (so
    // the job's cache key covers the bytes) and lowers to a String.
    const embedded = try session.evalScript([]const u8, io, alloc, "(#embedFile \"data.txt\")\n");
    defer alloc.free(embedded);
    try std.testing.expectEqualStrings("embedded in a job\n", embedded);

    // The #embedFiles directory blob likewise travels in the compile task's
    // EmbedTable (tagged with a sentinel key, so no new wire field is needed)
    // and survives the job boundary: the decoded pairs unmarshal as the
    // Product[String, String] elements of core:spore's Files.
    const Pair = myc.Product(&.{ myc.String, myc.String });
    const files = try session.evalScript([]const Pair, io, alloc, "(#embedFiles \"assets\")\n");
    defer alloc.free(files);
    try std.testing.expectEqual(@as(usize, 2), files.len);
    try expectEmbedString(io, alloc, rw.ro(), files[0].data.@"0", "a.txt");
    try expectEmbedString(io, alloc, rw.ro(), files[0].data.@"1", "ay");
    try expectEmbedString(io, alloc, rw.ro(), files[1].data.@"0", "b.txt");
    try expectEmbedString(io, alloc, rw.ro(), files[1].data.@"1", "bee");
}

/// expectEmbedString reads the String `s` out of the store and compares it
/// with `want`; the bytes of an #embedFiles pair live in the store, not in the
/// unmarshalled value.
fn expectEmbedString(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, s: myc.String, want: []const u8) !void {
    const run = try myc.List(u8).loadRun(s, io, alloc, ro);
    defer alloc.free(run.items);
    try std.testing.expectEqualStrings(want, run.items);
}
