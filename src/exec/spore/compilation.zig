//! JobCompilation is the spore Compilation service backed by a sys.Ctx.
//! Each compile is a `spore.compile` / `spore.compile_script` child job, so
//! compilation is cached, single-flighted, observable, and resource-limited
//! like any other job. It lives outside the spore module (which must not
//! depend on the want job system); the Session only sees the erased
//! spore.Compilation vtable.
//!
//! The Session owns the build graph and passes each package's already-loaded
//! files and already-compiled imports in the task. The job does not recurse.
const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const spore = @import("spore");
const exec_spore = @import("spore.zig");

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
        .compile = compileImpl,
        .compileScript = compileScriptImpl,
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
    // buying caching or isolation.
    fn scanImportsImpl(data: *anyopaque, io: std.Io, alloc: std.mem.Allocator, files: spore.FileSlice) anyerror![][]const u8 {
        _ = data;
        var lc = spore.LocalCompilation.init(alloc);
        return lc.compilation().scanImports(io, alloc, files);
    }

    fn compileImpl(
        data: *anyopaque,
        io: std.Io,
        alloc: std.mem.Allocator,
        ro: stores.RO,
        wo: stores.WO,
        files: spore.FileSlice,
        imports: spore.Compilation.ImportTable,
        mode: spore.Compilation.Mode,
        diags: *spore.Diagnostics,
    ) anyerror!spore.Module {
        const self: *JobCompilation = @ptrCast(@alignCast(data));
        const jc = &self.jc;

        const task_files = try alloc.alloc(exec_spore.CompileFile, files.len);
        defer alloc.free(task_files);
        for (files, 0..) |f, i| task_files[i] = .{ .name = f.name, .contents = f.contents };
        const task_imports = try toCompileImports(io, alloc, ro, jc.store.wo(), imports);
        defer alloc.free(task_imports);

        const ct = exec_spore.CompileTask{
            .files = task_files,
            .imports = task_imports,
            .script = if (mode == .script) 1 else 0,
        };
        const av = try runCompileRaw(jc, io, alloc, exec_spore.OP_COMPILE, exec_spore.CompileTask, ct, diags);
        try exec_root.task_marshaller.sync(myc.AnyValue, io, alloc, jc.store.ro(), wo, av);
        return exec_root.task_marshaller.unwrapAnyValue(spore.Module, io, alloc, ro, av);
    }

    fn compileScriptImpl(
        data: *anyopaque,
        io: std.Io,
        alloc: std.mem.Allocator,
        ro: stores.RO,
        wo: stores.WO,
        file: spore.File,
        expected: myc.AnyType,
        imports: spore.Compilation.ImportTable,
        bindings: []const spore.Binding,
        diags: *spore.Diagnostics,
    ) anyerror!myc.AnyValue {
        const self: *JobCompilation = @ptrCast(@alignCast(data));
        const jc = &self.jc;

        // The expected descriptor is read by the job from its input store.
        try expected.sync(io, alloc, ro, jc.store.wo());
        const task_imports = try toCompileImports(io, alloc, ro, jc.store.wo(), imports);
        defer alloc.free(task_imports);
        // The bindings travel with the task, so its cache key covers them:
        // each value (e.g. the stdlib FS a prelude binds) is synced into the
        // job store and referenced by content.
        const task_bindings = try toCompileBindings(io, alloc, ro, jc.store.wo(), bindings);
        defer alloc.free(task_bindings);
        const ct = exec_spore.CompileScriptTask{
            .script = file.contents,
            .expected = expected,
            .imports = task_imports,
            .bindings = task_bindings,
        };
        const av = try runCompileRaw(jc, io, alloc, exec_spore.OP_COMPILE_SCRIPT, exec_spore.CompileScriptTask, ct, diags);
        // Reconstruct the compiled Lazy in the caller's store. The job
        // compiled against `expected`, so deriving the same Lazy descriptor
        // here and re-posting the program blob (keyed by the descriptor's cid,
        // the Lazy storeKey) yields the same value in `wo`. The program's
        // code/data blobs are synced first.
        const prog = try myc.load(myc.AnyProg, io, jc.store.ro(), av.ref.cast(myc.AnyProg));
        try prog.sync(io, alloc, jc.store.ro(), wo);
        const at = try (myc.DynType{ .lazy = .{ .out = expected } }).toAnyType(io, wo);
        var p = prog;
        const cid = try wo.post(io, at.ref.cid, std.mem.asBytes(&p));
        return .{ .ref = .{ .cid = cid }, ._type = at };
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
        const id = try jc.spawn(task, jc.limits);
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

// toCompileImports converts the Session's import table into the wire form,
// syncing each module from the Session's store (`ro`) into the job store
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
        try exec_root.task_marshaller.sync(spore.Module, io, alloc, ro, dst, e.module);
        out[i] = .{ .raw_path = e.raw_path, .module = e.module };
    }
    return out;
}

// toCompileBindings converts a script compile's bindings into the wire form,
// syncing each value from the Session's store (`ro`) into the job store
// (`dst`) so the compile job can read it. The names are borrowed.
fn toCompileBindings(
    io: std.Io,
    alloc: std.mem.Allocator,
    ro: stores.RO,
    dst: stores.WO,
    bindings: []const spore.Binding,
) ![]exec_spore.CompileBinding {
    const out = try alloc.alloc(exec_spore.CompileBinding, bindings.len);
    errdefer alloc.free(out);
    for (bindings, 0..) |b, i| {
        try b.value.sync(io, alloc, ro, dst);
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

// decodeFailure reads the executor's Failure from `err` and appends its
// rendered message to `diags` as a single detail-less diagnostic (the wire
// form carries no source offsets).
fn decodeFailure(jc: *sys.Ctx, io: std.Io, alloc: std.mem.Allocator, err: myc.AnyValue, diags: *spore.Diagnostics) !void {
    // The unmarshalled strings are owned by the arena, not the caller.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const fail = exec_root.task_marshaller.unwrapAnyValue(PlainFailure, io, arena.allocator(), jc.store.ro(), err) catch {
        return;
    };
    const msg = if (fail.message.len > 0) fail.message else fail.code;
    try diags.append(msg, 0, 0);
}

test "JobCompilation compiles a module and a script through jobs" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(std.testing.io, std.testing.allocator));
    defer system.deinit();

    const rw = system.fsstore.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // A package with one imported file, so the build graph has two nodes.
    var w = wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.putFile(io, "lib/lib.sp", 0o100644, "a = (#import \"mod/a.sp\")\n.y = 2\n");
    try w.putFile(io, "mod/a.sp", 0o100644, ".x = 1\n");
    const root = try w.flush(io);

    // A parent job to own the Ctx the compilation service spawns from.
    const parent_task = sys.Task{
        .op_name = try zigcelium.marshal([]const u8, io, rw.wo(), "mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, rw.wo(), @as(u8, 0)),
    };
    const parent = (try system.spawn(rw.ro(), parent_task, try sys.systemLimit()))[1];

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
    const mod = try session.build(io, "lib", &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    // lib exports one symbol (`.y`); its imported file compiled into the same
    // module, so the module has a populated namespace.
    try std.testing.expect(mod.ns.len > 0);

    // evalScript routes through compile_script with an expected result type.
    const v = try session.evalScript(u8, io, alloc, ".f = \\() B8 {7}\n(f)\n");
    try std.testing.expectEqual(@as(u8, 7), v);
}
