//! Planner is state of one planning pass. Its spore Sessions compile spore
//! sources through `jc`: every package compile is a cached spore.compile
//! child job (the JobCompilation that exec/spore drives), so planning
//! compiles cache and render like any other job.
//!
//! Planning happens in two phases. First the root WANT is compiled alone, in
//! a bootstrap session seeded with the WANT prelude (`Ctx`, `FS`, `LATEST`)
//! over the compiled-in want stdlib; its deps are then resolved, each dep
//! proc run as an mvm.apply child job whose returned filesystem is registered
//! as a spore source under "<name>:". Then every .want/.wants planning file
//! is compiled asynchronously against those sources (shape: UnitFile or
//! MultiFile). The spore stdlib is appended automatically under "core:"; the
//! want stdlib is only visible to planning files if a dep provides it.
//!
//! The Job it wraps must outlive the Planner; deinit releases the Sessions
//! and everything they borrow.

const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");
const stores = @import("stores");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");
const spore = @import("spore");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const pathset = @import("pathset.zig");
const models = @import("models.zig");

const want_exec = exec.want_exec;

/// Plan is what run derives: the module's targets. It is re-exported from
/// models.zig so callers can name it as Planner.Plan.
pub const Plan = models.Plan;

const Self = @This();

jc: sys.Ctx,
/// system backs the planner's marshalling and its jobs/port setup; it
/// outlives every job the planner spawns.
system: *sys.System,
/// cfgfs is a filtered version of the filesystem containing only what is
/// relevant for the Plan.
cfgfs: wantfs.Segment,
/// submods names the roots of this module's submodules, relative to its root
/// (e.g. "stdlib"). Their subtrees are gaps here, owned by their own builds,
/// so a target of this module may read from them but never write into them;
/// run reports each target output that could. Borrowed for the Planner's
/// lifetime.
submods: []const []const u8,
/// alloc is where the Planner's host data comes from: the parsed planning
/// files, the derived targets, the Session, and the diagnostics. It is
/// expected to be an arena the caller releases once the Plan has been
/// marshalled (the Plan's only durable form is its marshalled value). It must
/// be safe to use from the concurrent parse tasks (a thread-safe arena).
alloc: std.mem.Allocator,
/// metadata is the build's metadata namespace; dep procs run during planning
/// against a BuildCtx carrying it (see spawnDep). Borrowed; the caller owns
/// it and must keep it alive for the Planner's lifetime.
metadata: myccanon.NS,

// Begin Derived Setup
/// compilation is the compiler service behind both sessions: a JobCompilation
/// over jc, so the WANT compile and every planning compile are cached child
/// jobs. Heap-allocated so the pointers the sessions hold into it stay valid
/// if the Planner is moved.
compilation: *exec.SporeCompilation,
/// wf backs both sessions' unnamed worktree source; heap-allocated for the
/// same reason as compilation.
wf: *spore.WantFSSource,
/// stdlib_wf backs the bootstrap "want:" source: the compiled-in want stdlib
/// the WANT file itself is compiled against. Heap-allocated for the same
/// reason as compilation.
stdlib_wf: *spore.WantFSSource,
/// cfg_srcs is the bootstrap session's source list: the worktree and the
/// compiled-in stdlib under "want:".
cfg_srcs: []spore.Source,
/// cfg_session compiles the root WANT file, seeded with the WANT prelude
/// (Ctx, FS, LATEST) so the config can name them. Heap-allocated so the
/// pointer stays valid if the Planner is moved.
cfg_session: *spore.Session,
/// prelude is the WANT preamble: the bindings cfg_session seeds into the WANT
/// compile. Owned by the Planner.
prelude: []spore.Binding,
/// srcs is the planning session's source list: the worktree plus one source
/// per resolved dep. Empty until run resolves the deps.
srcs: []spore.Source = &.{},
/// dep_roots holds one WantFSSource per resolved dep, pointed into by srcs;
/// owned by the Planner.
dep_roots: []*spore.WantFSSource = &.{},
/// session is the spore Session behind every planning file's script eval. It
/// is created once the WANT's deps have resolved; until then there is nothing
/// for a planning file to compile against.
session: ?*spore.Session = null,

// Begin Planning state
/// do_not_cache is true when a dep proc's result was marked do_not_cache (it
/// read a cache mount): the Plan, and the plan job's result, are do_not_cache
/// then.
do_not_cache: bool = false,
/// modcfg is the module config parsed from the root WANT file; null until
/// run parses it.
modcfg: ?models.ModuleConfig = null,
/// allow_grants is the root WANT's optional `.allow` export: which files may
/// access which named parameters (secrets and/or HTTP clients). Empty when the
/// WANT exports no `.allow`.
allow_grants: []const models.Allow = &.{},
/// budget is the root WANT's optional `.budget` ceiling: the total resource
/// ceiling for this module's build (see models.Plan.budget). Null when the
/// WANT exports no `.budget`.
budget: ?sys.Cost = null,
/// diagnostics is the pass's diagnostics: one rendered line per compile
/// error and per rejected path spec, in the order they were found. run
/// collects them and fails once the sweep is done; callers read them when it
/// fails (deinit frees them).
diagnostics: std.array_list.Managed([]u8),
// End Planning state

/// init builds a Planner over `cfgfs` using `alloc` for its host data.
/// `submods` names the module's direct submodules, relative to its root: the
/// Planner reports targets that write into one and derives each target's
/// need_submodules against it. The list must be in strictly ascending path
/// order (the order the build's module scan finds the roots in), since
/// targets index it; error.SubmodsNotSorted is returned otherwise. `stdlib` is
/// the compiled-in want stdlib as a filesystem: the WANT preamble's LATEST and
/// the bootstrap "want:" source. `metadata` is the build's metadata namespace,
/// carried into every dep proc's BuildCtx. The caller owns `submods`,
/// `stdlib`, and `metadata`: the Planner and the Plan it returns borrow them,
/// and must not outlive them.
pub fn init(system: *sys.System, jc: sys.Ctx, alloc: std.mem.Allocator, cfgfs: wantfs.Segment, submods: []const []const u8, stdlib: wantfs.Segment, metadata: myccanon.NS) !Self {
    var i: usize = 1;
    while (i < submods.len) : (i += 1) {
        if (std.mem.order(u8, submods[i - 1], submods[i]) != .lt) return error.SubmodsNotSorted;
    }

    // The Sessions retain pointers into their compilation service and their
    // source lists, so those live on the heap rather than inline: a Planner
    // may be moved (returned by value, copied) without dangling them.
    const jobcomp = try alloc.create(exec.SporeCompilation);
    errdefer alloc.destroy(jobcomp);
    jobcomp.* = exec.SporeCompilation.init(jc);

    const wf = try alloc.create(spore.WantFSSource);
    errdefer alloc.destroy(wf);
    wf.* = spore.WantFSSource.init(jc.store.ro(), cfgfs);

    const stdlib_wf = try alloc.create(spore.WantFSSource);
    errdefer alloc.destroy(stdlib_wf);
    stdlib_wf.* = spore.WantFSSource.init(jc.store.ro(), stdlib);

    // The unnamed source owns the module's cfgfs; the compiled-in want stdlib
    // is registered under "want:" so the WANT file itself can import its
    // packages as "want:build", "want:build/paths", and so on. Planning files
    // see only the sources the WANT's deps provide.
    const cfg_srcs = try alloc.alloc(spore.Source, 2);
    errdefer alloc.free(cfg_srcs);
    cfg_srcs[0] = wf.source();
    cfg_srcs[1] = stdlib_wf.source();
    cfg_srcs[1].prefix = "want:";

    const prelude = try buildPrelude(alloc, system, jc, stdlib);
    errdefer alloc.free(prelude);

    // The sessions allocate churn (source slices, compiler and VM scratch,
    // module caches) that they free themselves. That churn must not go through
    // the caller's plan arena: an arena only reclaims at reset, so every eval's
    // scratch would accumulate until the plan job ends. The job allocator
    // really frees.
    const work = jc.allocator;

    // The bootstrap session compiles the WANT file with the preamble seeded.
    // Its store is the job store, so the WANT's compiles and values live
    // alongside the planning files'.
    const cfg_session = try work.create(spore.Session);
    errdefer work.destroy(cfg_session);
    cfg_session.* = try spore.Session.init(work, cfg_srcs, .{
        .store = jc.store,
        .compilation = jobcomp.compilation(),
        .prelude = prelude,
    });

    return .{
        .jc = jc,
        .system = system,
        .cfgfs = cfgfs,
        .submods = submods,
        .alloc = alloc,
        .metadata = metadata,
        .compilation = jobcomp,
        .wf = wf,
        .stdlib_wf = stdlib_wf,
        .cfg_srcs = cfg_srcs,
        .cfg_session = cfg_session,
        .prelude = prelude,
        .diagnostics = std.array_list.Managed([]u8).init(alloc),
    };
}

/// buildPrelude builds the WANT preamble: the bindings every WANT compile is
/// seeded with. Ctx and FS name the build context and FS types, so a WANT can
/// write `\(_: Ctx) FS LATEST` without imports; LATEST is the compiled-in want
/// stdlib as an FS value, the filesystem the default "want" dep returns.
fn buildPrelude(alloc: std.mem.Allocator, system: *sys.System, jc: sys.Ctx, stdlib: wantfs.Segment) ![]spore.Binding {
    const io = jc.io;
    const prelude = try alloc.alloc(spore.Binding, 3);
    errdefer alloc.free(prelude);
    prelude[0] = try anyTypeBinding(io, jc.store.wo(), "Ctx", models.MycBuildCtx);
    prelude[1] = try anyTypeBinding(io, jc.store.wo(), "FS", models.MycFS);
    prelude[2] = .{
        .name = "LATEST",
        .value = try system.makeAnyValue(wantfs.Segment, io, stdlib),
    };
    return prelude;
}

/// anyTypeBinding builds one type-alias binding: an AnyValue whose dynamic
/// type is an AnyType, the shape the compiler unwraps for a type name in a
/// scope it did not compile.
fn anyTypeBinding(io: std.Io, wo: stores.WO, name: []const u8, comptime T: type) !spore.Binding {
    const at = try zigcelium.deriveAnyType(T, io, wo);
    return .{ .name = name, .value = try zigcelium.makeAnyValue(myc.AnyType, io, wo, at) };
}

/// deinit releases both Sessions, the compiler service, the source lists, the
/// dep filesystem sources, and the collected diagnostics. The Ctx is copied
/// into the Planner and is left untouched.
pub fn deinit(self: *Self) void {
    const alloc = self.alloc;
    if (self.session) |s| {
        s.deinit();
        self.jc.allocator.destroy(s);
    }
    self.cfg_session.deinit();
    self.jc.allocator.destroy(self.cfg_session);
    for (self.dep_roots) |root| alloc.destroy(root);
    if (self.dep_roots.len > 0) alloc.free(self.dep_roots);
    if (self.srcs.len > 0) alloc.free(self.srcs);
    alloc.free(self.cfg_srcs);
    alloc.free(self.prelude);
    alloc.destroy(self.stdlib_wf);
    alloc.destroy(self.wf);
    alloc.destroy(self.compilation);
    if (self.modcfg) |*cfg| cfg.deinit(alloc);
    for (self.allow_grants) |s| s.deinit(alloc);
    alloc.free(self.allow_grants);
    for (self.diagnostics.items) |diag| alloc.free(diag);
    self.diagnostics.deinit();
}

/// report appends one rendered diagnostic to the pass's diagnostics. The
/// message is owned by the pass; deinit frees it.
fn report(self: *Self, comptime fmt: []const u8, args: anytype) !void {
    const alloc = self.alloc;
    const msg = try std.fmt.allocPrint(alloc, fmt, args);
    errdefer alloc.free(msg);
    try self.diagnostics.append(msg);
}

/// reportSpec renders a rejected path spec into the pass's diagnostics: the
/// planning file, whether the spec was read as an input or an output, the
/// spec itself, and why it was rejected.
fn reportSpec(self: *Self, path: []const u8, spec: pathset.PathSet, err: anyerror, input_frame: bool) !void {
    const reason: []const u8 = switch (err) {
        error.AbsolutePath => "may not start with '/' (paths are module-root relative, or ./-relative to the planning file)",
        error.EmptyPath => "must not be empty",
        error.DotDotPath => "may not contain '..'",
        else => @errorName(err),
    };
    try self.report("{s}: {s} path \"{s}\" {s}", .{
        path,
        if (input_frame) "input" else "output",
        specPath(spec) orelse "",
        reason,
    });
}

/// Parsed is one planning input's shape once compiled: the root WANT file
/// parses into a ModuleConfig, a .want file into a UnitFile, and a .wants file
/// into a MultiFile. A file that does not compile parses into a `fail`
/// carrying its rendered compile diagnostics; run takes ownership of that
/// string.
const Parsed = union(enum) {
    unit: models.UnitFile,
    multi: models.MultiFile,
    fail: []u8,
};

/// Future is the in-flight compile of one planning file.
const Future = std.Io.Future(anyerror!Parsed);

/// isPlanningFile reports whether `path` names a planning input: the module
/// config at the root, or a .want/.wants file.
fn isPlanningFile(path: []const u8) bool {
    return std.mem.eql(u8, path, models.MODULE_CONFIG_PATH) or
        std.mem.endsWith(u8, path, models.WANT_EXT) or
        std.mem.endsWith(u8, path, models.WANTS_EXT);
}

/// Config is parseConfig's result: the parsed module config, the root WANT's
/// optional `.allow` grants, and its optional `.budget` ceiling.
const Config = struct {
    modcfg: models.ModuleConfig,
    allow: []const models.Allow,
    budget: ?sys.Cost = null,
};

/// parseConfig compiles the root WANT file alone, through the bootstrap
/// session seeded with the WANT preamble. A compile failure collects the
/// rendered diagnostics and returns error.CompileFailed; a missing WANT is
/// error.NotAModule (the tree is not a module).
fn parseConfig(self: *Self) anyerror!Config {
    const io = self.jc.io;
    const alloc = self.alloc;
    // Per-parse scratch: freed for real as the compile unwinds (see
    // Session.buildScript).
    const scratch = self.jc.allocator;
    const path = models.MODULE_CONFIG_PATH;

    const src = wantfs.readFileAlloc(io, scratch, self.jc.store.ro(), self.cfgfs, path) catch |err| switch (err) {
        error.PathNotFound, error.FileNotFound => return error.NotAModule,
        else => return err,
    };
    defer scratch.free(src);

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(scratch));
    defer diags.deinit();
    return self.evalConfig(io, scratch, alloc, src, &diags) catch |err| switch (err) {
        error.CompileFailed => {
            // The rendered diagnostics are the plan's failure message; run
            // owns the string once appended.
            const rendered = try renderDiags(alloc, path, src, &diags);
            try self.diagnostics.append(rendered);
            return error.CompileFailed;
        },
        else => return err,
    };
}

/// evalConfig compiles and assembles the root WANT into its config, its
/// `.allow` grants, and its budget ceiling. The `.allow` and `.budget` exports
/// are seeded with expected types and read back from the package namespace as
/// plain exports (like the config directory's `.budget`, see cmd/config.zig),
/// never as ModuleConfig fields: the WANT may be a struct literal, whose body
/// must name every declared field, so separate exports leave existing WANTs
/// valid. `result_alloc` (the plan arena) owns the assembled config, grants,
/// and budget; the package lives in the session's store.
fn evalConfig(self: *Self, io: std.Io, scratch: std.mem.Allocator, result_alloc: std.mem.Allocator, src: []const u8, diags: *spore.Diagnostics) !Config {
    const session = self.cfg_session;
    const ro = session.ro();
    const M = comptime zigcelium.marshallerOf(models.ModuleConfig);
    const AllowWire = M.typeOfMarshal([]const models.Allow);
    const extra = [_]spore.Expected.Entry{
        .{
            .name = "allow",
            .ty = try zigcelium.deriveAnyType(AllowWire, io, session.wo()),
        },
        .{
            .name = "budget",
            .ty = try zigcelium.deriveAnyType(M.typeOfMarshal(sys.Cost), io, session.wo()),
        },
    };

    const pkg = try session.buildScriptExtra(models.ModuleConfig, diags, io, scratch, src, &extra);
    const modcfg = if (try pkg.hasMain(io, scratch, ro))
        try spore.packageMain(models.ModuleConfig, diags, io, scratch, result_alloc, ro, session.wo(), pkg)
    else
        try spore.packageAsStruct(models.ModuleConfig, diags, io, scratch, result_alloc, ro, pkg);

    var allow: []const models.Allow = &.{};
    if (try myccanon.nsGet(io, scratch, ro, pkg.ns, "allow")) |av| {
        allow = M.unwrapAnyValue([]const models.Allow, io, result_alloc, ro, av) catch |err| {
            const msg = try std.fmt.allocPrint(scratch, "invalid .allow: {s}", .{@errorName(err)});
            defer scratch.free(msg);
            try diags.appendUnlocated(msg);
            return error.CompileFailed;
        };
    }
    var budget: ?sys.Cost = null;
    if (try myccanon.nsGet(io, scratch, ro, pkg.ns, "budget")) |av| {
        budget = M.unwrapAnyValue(sys.Cost, io, result_alloc, ro, av) catch |err| {
            const msg = try std.fmt.allocPrint(scratch, "invalid .budget: {s}", .{@errorName(err)});
            defer scratch.free(msg);
            try diags.appendUnlocated(msg);
            return error.CompileFailed;
        };
    }
    return .{ .modcfg = modcfg, .allow = allow, .budget = budget };
}

/// parseScript is the plan-time evaluation of one planning input: the file's
/// source is first compiled into a spore Package through `session` (with T's
/// expected export types), then T is assembled from the package. A package
/// with a main entry (e.g. a WANT written as a struct literal) evaluates it as
/// T through packageMain; one whose value is its exports (e.g. a `.want` body
/// of `.input`/`.do`) is assembled by packageAsStruct. The package is built
/// first so the compile and the assembly fail separately, each with its own
/// diagnostics. `result_alloc` (the plan arena) owns the assembled value,
/// whose Procs live in the session's store.
fn parseScript(session: *spore.Session, comptime T: type, src: []const u8, io: std.Io, scratch: std.mem.Allocator, result_alloc: std.mem.Allocator, diags: *spore.Diagnostics) !T {
    const pkg = try session.buildScript(T, diags, io, scratch, src);
    if (try pkg.hasMain(io, scratch, session.ro())) {
        return spore.packageMain(T, diags, io, scratch, result_alloc, session.ro(), session.wo(), pkg);
    }
    return spore.packageAsStruct(T, diags, io, scratch, result_alloc, session.ro(), pkg);
}

/// parseFile compiles the planning file at `path` through the Planner's
/// planning session: a .wants file against MultiFile and a .want file against
/// UnitFile. The file's source is read from cfgfs. `path` is borrowed from
/// run, which owns the copy and keeps it alive until the parse is awaited.
/// The result's blobs are synced into the job store, so the parsed Procs
/// outlive the compile. A file that does not compile yields a `fail` with its
/// rendered diagnostics: compile failures are collected by run, not raised
/// here.
fn parseFile(self: *Self, path: []const u8) anyerror!Parsed {
    const io = self.jc.io;
    const alloc = self.alloc;
    // Per-parse scratch: freed for real as the compile unwinds (see
    // Session.buildScript).
    const scratch = self.jc.allocator;
    const session = self.session orelse return error.NoPlanningSession;

    const src = try wantfs.readFileAlloc(io, scratch, self.jc.store.ro(), self.cfgfs, path);
    defer scratch.free(src);

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(scratch));
    defer diags.deinit();
    if (std.mem.endsWith(u8, path, models.WANTS_EXT)) {
        const file = parseScript(session, models.MultiFile, src, io, scratch, alloc, &diags) catch |err| switch (err) {
            error.CompileFailed => return .{ .fail = try renderDiags(alloc, path, src, &diags) },
            else => return err,
        };
        return .{ .multi = file };
    }
    const file = parseScript(session, models.UnitFile, src, io, scratch, alloc, &diags) catch |err| switch (err) {
        error.CompileFailed => return .{ .fail = try renderDiags(alloc, path, src, &diags) },
        else => return err,
    };
    return .{ .unit = file };
}

/// renderDiags renders a planning file's compile diagnostics through the
/// spore renderer, using `path` when a diagnostic belongs to the unnamed
/// script file. The result is owned by `alloc`.
fn renderDiags(alloc: std.mem.Allocator, path: []const u8, src: []const u8, diags: *const spore.Diagnostics) ![]u8 {
    _ = src;
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    try diags.renderTo(&buf.writer, .{ .fallback_file = path });
    if (diags.count() == 0) try buf.writer.print("{s}: {s}", .{ path, @errorName(error.CompileFailed) });
    return buf.toOwnedSlice();
}

/// run derives the build Plan from the module's planning tree. The root WANT
/// is compiled first, alone: its deps define the sources the planning files
/// compile against, so every dep's proc is run (as a child job) and its
/// returned filesystem registered as a spore source named "<name>:" before
/// anything else is evaluated. Then the wantfs.Iter walk is serial: each
/// .want/.wants file is started with io.async through the planning session,
/// and the futures are then awaited together. Merging happens in file order —
/// the order the files were started — so the Plan's targets are
/// deterministic: one target per unit file, one per entry of a multi file's
/// .targets list. Each target carries its provenance (defined_at), its inputs
/// normalized to module-root-relative paths, and its outputs in the frame of
/// its planning file's directory. A unit file that exports `.sink` adds one
/// Sink to the plan, referring to that file's target.
///
/// A file whose compile or target conversion fails is reported into
/// `diagnostics` and skipped; the sweep continues, so one run surfaces every
/// planning problem it can. If any diagnostics were collected, run fails with
/// the first error it saw and leaves the diagnostics for the caller to read.
pub fn run(self: *Self) !models.Plan {
    const io = self.jc.io;
    const alloc = self.alloc;

    // Phase 1: the root WANT alone. Its compile failure is already in the
    // diagnostics; a missing WANT is not a module.
    const cfg = self.parseConfig() catch |err| switch (err) {
        error.NotAModule => return error.NotAModule,
        error.CompileFailed => return err,
        else => {
            try self.report("plan: {s}: {s}", .{ models.MODULE_CONFIG_PATH, @errorName(err) });
            return error.InvalidPlan;
        },
    };
    self.modcfg = cfg.modcfg;
    self.allow_grants = cfg.allow;
    self.budget = cfg.budget;

    // Phase 2: run the deps and create the planning session over their
    // sources. Nothing else can compile until they have resolved.
    try self.resolveDeps();

    // Phase 3: sweep the .want/.wants files. The iterator reuses its path
    // buffer across entries and the async tasks outlive the loop, so each
    // file's path is copied out. run owns the copies (parseFile borrows its
    // path) until the merge below is done.
    var paths = std.array_list.Managed([]const u8).init(alloc);
    defer {
        for (paths.items) |path| alloc.free(path);
        paths.deinit();
    }

    var futures = std.array_list.Managed(Future).init(alloc);
    defer futures.deinit();

    var it = try wantfs.Iter.init(io, alloc, self.jc.store.ro(), self.cfgfs, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        // The info entry is the file itself; extents share its path.
        if (entry.key.end_at != 0) continue;
        const path = try alloc.dupe(u8, entry.key.path);
        // The module config was parsed in phase 1; the planning session's
        // sources do not include the bootstrap stdlib.
        if (!isPlanningFile(path) or std.mem.eql(u8, path, models.MODULE_CONFIG_PATH)) {
            alloc.free(path);
            continue;
        }
        try paths.append(path);
        try futures.append(io.async(parseFile, .{ self, path }));
    }

    // Every planning input has been started; wait for them all to finish and
    // merge their targets in the same order, so the Plan mirrors the path
    // order of the planning tree. Failures are collected rather than raised:
    // the sweep continues, and run fails at the end with the first error seen.
    var first_err: ?anyerror = null;
    var targets = std.array_list.Managed(models.Target).init(alloc);
    errdefer {
        for (targets.items) |t| freeTarget(alloc, t);
        targets.deinit();
    }
    // sinks collects one entry per unit target that exported a .sink, in the
    // same order the targets are appended; each entry's target indexes
    // `targets` (the topological sort below remaps it).
    var sinks = std.array_list.Managed(models.Sink).init(alloc);
    errdefer sinks.deinit();
    for (futures.items, 0..) |*future, i| {
        const path = paths.items[i];
        // Every parse task is awaited even after an earlier failure: a task
        // still running when run returns would touch the Planner (its Session,
        // its store, its allocator) after the caller released it. The first
        // error is kept and fails the plan below.
        const parsed = future.await(io) catch |err| {
            if (first_err == null) first_err = err;
            continue;
        };
        switch (parsed) {
            .fail => |diags| {
                // A file that did not compile: keep its rendered diagnostics
                // (run owns the string once appended).
                errdefer alloc.free(diags);
                try self.diagnostics.append(diags);
                if (first_err == null) first_err = error.CompileFailed;
            },
            .unit => |file| {
                if (unitTarget(self, path, file)) |t| {
                    const idx: u32 = @intCast(targets.items.len);
                    try targets.append(t);
                    if (file.sink) |work| try sinks.append(.{ .target = idx, .work = work });
                } else |err| {
                    if (first_err == null) first_err = err;
                }
            },
            .multi => |file| for (file.targets, 0..) |item, n| {
                if (multiTarget(self, path, @intCast(n), item)) |t| {
                    try targets.append(t);
                } else |err| {
                    if (first_err == null) first_err = err;
                }
            },
        }
    }

    // Any error seen fails the plan: a spec error with diagnostics is
    // reported by the caller (which reads them); a system error keeps
    // propagating as itself.
    if (first_err) |err| return err;
    if (self.diagnostics.items.len > 0) return error.InvalidPlan;

    const owned = try targets.toOwnedSlice();
    errdefer {
        for (owned) |t| freeTarget(alloc, t);
        alloc.free(owned);
    }
    const owned_sinks = try sinks.toOwnedSlice();
    errdefer alloc.free(owned_sinks);
    // A target may not write into a submodule: a submodule's subtree is a gap
    // in this module, built by its own build, which the parent may only read.
    // Violations are reported like any other plan problem.
    var writes_submodule = false;
    for (owned) |t| {
        if (try self.checkSubmoduleWrites(alloc, t)) writes_submodule = true;
    }
    if (writes_submodule) return error.InvalidPlan;
    // needs is derived from the targets themselves: a target needs every
    // other target whose outputs could produce a path it reads. Computed
    // before sorting so the order below satisfies them (and cycles surface
    // as diagnostics).
    try computeNeeds(alloc, owned);
    // need_submodules is derived the same way against the module's
    // submodules: the ones whose files a target reads, by index into
    // `submods`.
    try computeNeedSubmodules(alloc, owned, self.submods);
    // The plan is always topologically sorted: every target lands after the
    // targets it needs, its needs indexes are rewritten to the new order, and
    // the sinks' target indexes follow their targets.
    try self.topologize(alloc, owned, owned_sinks);

    // A module without a parsed root WANT is not a module (DESIGN): the plan
    // has no config to carry.
    const modcfg = self.modcfg orelse return error.NotAModule;
    const plan = models.Plan{
        .modcfg = modcfg,
        .allow_grants = self.allow_grants,
        .budget = self.budget,
        .targets = owned,
        .sinks = owned_sinks,
        .submods = self.submods,
    };
    std.log.info("plan: {d} target(s) from {d} planning file(s)", .{ plan.targets.len, futures.items.len });
    return plan;
}

/// resolveDeps runs every parsed dep's proc as a child mvm.apply job and
/// registers the returned filesystem as a planning source under "<name>:".
/// The dep procs see a build context whose jobs port is this plan job's and
/// whose input tree is the module's cfgfs, so a dep can spawn build jobs
/// (downloads, &c) while reading planning-relevant sources only. Finally the
/// planning session is created over the worktree and the dep sources.
///
/// Dep names must be usable as source prefixes: non-empty, without a ':',
/// unique, and not "core" (the spore stdlib's reserved name). A dep whose proc
/// fails or returns something other than an FS is reported into diagnostics
/// and fails the plan with error.InvalidDep.
fn resolveDeps(self: *Self) !void {
    const alloc = self.alloc;
    const deps = (self.modcfg orelse return error.NotAModule).deps;

    for (deps, 0..) |dep, i| try self.checkDepName(dep.name, deps[0..i]);

    // srcs[0] is the unnamed worktree; one dep source follows per dep.
    const srcs = try alloc.alloc(spore.Source, deps.len + 1);
    errdefer alloc.free(srcs);
    const dep_roots = try alloc.alloc(*spore.WantFSSource, deps.len);
    var roots_done: usize = 0;
    errdefer {
        for (dep_roots[0..roots_done]) |root| alloc.destroy(root);
        alloc.free(dep_roots);
    }

    // Spawn every dep first so they resolve concurrently; the ids are awaited
    // in declaration order below.
    const ids = try alloc.alloc(sys.Ctx.JobHandle, deps.len);
    defer alloc.free(ids);
    for (deps, 0..) |dep, i| ids[i] = try self.spawnDep(dep);

    var first_err: ?anyerror = null;
    for (deps, 0..) |dep, i| {
        const fs = self.awaitDep(dep, ids[i]) catch |err| {
            if (first_err == null) first_err = err;
            continue;
        };
        const root = try alloc.create(spore.WantFSSource);
        root.* = spore.WantFSSource.init(self.jc.store.ro(), fs);
        dep_roots[i] = root;
        roots_done = i + 1;
        var src = root.source();
        src.prefix = try std.fmt.allocPrint(alloc, "{s}:", .{dep.name});
        srcs[i + 1] = src;
    }
    if (first_err) |err| return err;
    srcs[0] = self.wf.source();

    const session = try self.jc.allocator.create(spore.Session);
    errdefer self.jc.allocator.destroy(session);
    session.* = try spore.Session.init(self.jc.allocator, srcs, .{
        .store = self.jc.store,
        .compilation = self.compilation.compilation(),
    });

    self.session = session;
    self.srcs = srcs;
    self.dep_roots = dep_roots;
}

/// checkDepName rejects a dep name that cannot be a source prefix: empty, a
/// duplicate of an earlier dep, containing ':', or "core" (the spore stdlib's
/// reserved namespace). Each rejection is reported as a diagnostic.
fn checkDepName(self: *Self, name: []const u8, prior: []const models.Dep) !void {
    if (name.len == 0) {
        try self.report("plan: dep name must not be empty", .{});
        return error.InvalidDep;
    }
    if (std.mem.eql(u8, name, "core")) {
        try self.report("plan: dep name \"{s}\" is reserved for the spore stdlib", .{name});
        return error.InvalidDep;
    }
    if (std.mem.indexOfScalar(u8, name, ':') != null) {
        try self.report("plan: dep name \"{s}\" must not contain ':'", .{name});
        return error.InvalidDep;
    }
    for (prior) |p| {
        if (std.mem.eql(u8, p.name, name)) {
            try self.report("plan: dep name \"{s}\" is declared twice", .{name});
            return error.InvalidDep;
        }
    }
}

/// spawnDep schedules one dep's proc as an mvm.apply child job of the plan job:
/// the proc is applied to a BuildCtx carrying the plan job's sys (jobs) port,
/// the module's cfgfs as its input, and the build's metadata namespace. The
/// job's ok value is the dep's FS. The apply opts into ALLOW_NON_HERMETIC
/// because the plan job caches its result (see exec_root.ALLOW_NON_HERMETIC).
fn spawnDep(self: *Self, dep: models.Dep) !sys.Ctx.JobHandle {
    const io = self.jc.io;
    const sys_port = sys.System.MycPort{ .token = 0 };
    const ctx = models.BuildCtx{
        .jobs = .{ .token = sys_port.token },
        .input = self.cfgfs,
        .metadata = self.metadata,
    };
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(exec.mvm.OP_APPLY),
        .input = try self.system.makeAnyValue(exec.mvm.ApplyTask, io, .{
            .main = try self.system.makeAnyValue(models.DepWork, io, dep.build),
            .input = try self.system.makeAnyValue(models.BuildCtx, io, ctx),
            // A dep proc is a plan composite: cache its result even when a
            // child read a cache mount, matching the plan job itself. See
            // exec_root.ALLOW_NON_HERMETIC.
            .allow_non_hermetic = 1,
        }),
    };
    const id = try self.jc.spawn(task, self.jc.budget);
    try self.jc.start(id);
    std.log.info("plan: dep \"{s}\": spawned mvm.apply job {d}", .{ dep.name, id });
    return id;
}

/// awaitDep waits for one dep job and unwraps its result as the dep's FS. A
/// failed job (or an unreadable result) is reported into diagnostics and
/// surfaces as error.InvalidDep.
fn awaitDep(self: *Self, dep: models.Dep, id: sys.Ctx.JobHandle) !wantfs.Segment {
    const io = self.jc.io;
    const alloc = self.alloc;
    const fut = self.jc.future(id) catch |err| {
        try self.report("plan: dep \"{s}\": no such job: {s}", .{ dep.name, @errorName(err) });
        return error.InvalidDep;
    };
    // A job-level fault (the op errored rather than returning a Failure) is
    // this dep's failure too: report it instead of letting it fail the plan
    // as a raw system error.
    const res = fut.await(io) catch |err| {
        try self.report("plan: dep \"{s}\" failed: {s}", .{ dep.name, @errorName(err) });
        return error.InvalidDep;
    };
    switch (res) {
        .ok => |ok| {
            if (ok.do_not_cache) self.do_not_cache = true;
            return self.system.unwrapAnyValue(wantfs.Segment, io, alloc, ok.value) catch |err| {
                try self.report("plan: dep \"{s}\": result is not a filesystem: {s}", .{ dep.name, @errorName(err) });
                return error.InvalidDep;
            };
        },
        .err => |val| {
            try self.reportDepFailure(dep, val);
            return error.InvalidDep;
        },
    }
}

/// reportDepFailure logs one failed dep job's Failure value into the pass's
/// diagnostics in human-readable form: spore compile failures render as source
/// diagnostics, plain Failures and string payloads as their message. Unknown
/// structured payloads are not pretty-printed.
fn reportDepFailure(self: *Self, dep: models.Dep, val: myc.AnyValue) !void {
    const io = self.jc.io;
    var arena = std.heap.ArenaAllocator.init(self.jc.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    if (spore.renderTaskFailure(io, self.jc.allocator, self.jc.store.ro(), val, &out.writer, .{}) catch false) {
        const text = std.mem.trim(u8, out.written(), " \t\r\n");
        if (text.len == 0) {
            try self.report("plan: dep \"{s}\" failed", .{dep.name});
        } else {
            try self.report("plan: dep \"{s}\" failed: {s}", .{ dep.name, text });
        }
    } else {
        try self.report("plan: dep \"{s}\" failed", .{dep.name});
    }
}

/// topologize reorders `targets` so every target follows the targets it needs
/// (`needs`, indexes into `targets`), rewriting each needs list to the new
/// indexes. Ties keep path order: among the targets whose needs are all
/// placed, the earliest stays earliest. Sinks index targets too, so their
/// target indexes are rewritten with the same permutation. A need that names
/// no planned target and a cycle of needs are reported as diagnostics and fail
/// the plan.
fn topologize(self: *Self, alloc: std.mem.Allocator, targets: []models.Target, sinks: []models.Sink) !void {
    const n = targets.len;
    if (n == 0) return;

    const placed = try alloc.alloc(bool, n);
    defer alloc.free(placed);
    @memset(placed, false);
    const order = try alloc.alloc(u32, n);
    defer alloc.free(order);
    const new_index = try alloc.alloc(u32, n);
    defer alloc.free(new_index);

    var count: usize = 0;
    while (count < n) {
        // Pick the first target whose needs are all placed, keeping the
        // planning tree's path order among the ready targets.
        var picked: ?usize = null;
        scan: for (targets, 0..) |t, i| {
            if (placed[i]) continue;
            for (t.needs) |need| {
                if (need == i) {
                    try self.report("plan: {s}: target needs itself", .{t.defined_at.path});
                    return error.NeedCycle;
                }
                if (need >= n) {
                    try self.report("plan: {s}: need {d} is not a planned target", .{ t.defined_at.path, need });
                    return error.InvalidNeed;
                }
                if (!placed[need]) continue :scan;
            }
            picked = i;
            break;
        }
        const i = picked orelse {
            var listed = std.array_list.Managed(u8).init(alloc);
            defer listed.deinit();
            for (targets, 0..) |t, k| {
                if (placed[k]) continue;
                if (listed.items.len > 0) try listed.appendSlice(", ");
                try listed.appendSlice(t.defined_at.path);
            }
            try self.report("plan: needs form a cycle among {s}", .{listed.items});
            return error.NeedCycle;
        };
        new_index[i] = @intCast(count);
        order[count] = @intCast(i);
        placed[i] = true;
        count += 1;
    }

    // Reorder the targets and rewrite every needs and sink-target index into
    // the new order.
    const sorted = try alloc.alloc(models.Target, n);
    defer alloc.free(sorted);
    for (order, 0..) |old, k| sorted[k] = targets[old];
    for (sorted) |*t| {
        for (t.needs) |*need| need.* = new_index[need.*];
    }
    for (sinks) |*s| s.target = new_index[s.target];
    @memcpy(targets, sorted);
}

/// Region is the set of module-frame paths one path spec covers once resolved
/// against the frame it was written in: a single file, a directory subtree,
/// a raw path prefix, the paths under a root that end in a suffix, or a
/// general PathSet expression (for AND/NOT). Needs are computed by intersecting
/// one target's input regions with another's output regions.
const Region = union(enum) {
    none,
    file: []const u8,
    subtree: []const u8,
    /// prefix is a PathSet.prefix's byte prefix, which need not end in a
    /// slash (e.g. "build/" or "build"): membership is startsWith.
    prefix: []const u8,
    suffix: Suffix,
    /// expr is a frame-resolved PathSet expression for AND/NOT.
    expr: pathset.PathSet,

    const Suffix = struct {
        root: []const u8,
        suf: []const u8,
    };

    fn deinit(self: Region, alloc: std.mem.Allocator) void {
        switch (self) {
            .none => {},
            .file, .subtree, .prefix => |p| alloc.free(p),
            .suffix => |s| {
                alloc.free(s.root);
                alloc.free(s.suf);
            },
            .expr => |ps| {
                var p = ps;
                p.destroy(alloc);
            },
        }
    }
};

/// frameUniverse is the set of all module-frame paths within a target frame.
fn frameUniverse(alloc: std.mem.Allocator, frame: []const u8) !pathset.PathSet {
    if (frame.len == 0) return .all;
    return .{ .prefix = try alloc.dupe(u8, frame) };
}

/// specToModule resolves a frame-relative PathSet into an owned module-frame
/// expression. A unit target's single output covers the subtree beneath it.
fn specToModule(alloc: std.mem.Allocator, frame: []const u8, unit_target: bool, spec: pathset.PathSet) !pathset.PathSet {
    return switch (spec) {
        .empty => .empty,
        .all => frameUniverse(alloc, frame),
        .unit => |p| blk: {
            const full = try joinedPath(alloc, frame, p);
            if (unit_target) return .{ .prefix = full };
            break :blk .{ .unit = full };
        },
        .prefix => |p| .{ .prefix = try joinedPath(alloc, frame, p) },
        .suffix => |suf| blk: {
            const s = try alloc.dupe(u8, suf);
            errdefer alloc.free(s);
            if (frame.len == 0) break :blk .{ .suffix = s };
            const children = try alloc.alloc(pathset.PathSet, 2);
            errdefer alloc.free(children);
            children[0] = try frameUniverse(alloc, frame);
            children[1] = .{ .suffix = s };
            break :blk .{ .AND = children };
        },
        .NOT => |child| blk: {
            const inner = try specToModule(alloc, frame, unit_target, child.*);
            if (inner.isEmpty()) {
                var tmp = inner;
                tmp.destroy(alloc);
                return .all;
            }
            if (inner.isAll()) {
                var tmp = inner;
                tmp.destroy(alloc);
                return .empty;
            }
            const ptr = alloc.create(pathset.PathSet) catch |err| {
                var tmp = inner;
                tmp.destroy(alloc);
                return err;
            };
            ptr.* = inner;
            errdefer {
                var tmp = ptr.*;
                tmp.destroy(alloc);
                alloc.destroy(ptr);
            }
            if (frame.len == 0) break :blk .{ .NOT = ptr };
            const children = try alloc.alloc(pathset.PathSet, 2);
            errdefer alloc.free(children);
            children[0] = try frameUniverse(alloc, frame);
            children[1] = .{ .NOT = ptr };
            break :blk .{ .AND = children };
        },
        .AND => |children| blk: {
            for (children) |child| {
                if (child.isEmpty()) return .empty;
            }
            if (children.len == 0) return .all;
            const out = try alloc.alloc(pathset.PathSet, children.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |*c| c.destroy(alloc);
                alloc.free(out);
            }
            for (children, 0..) |child, i| {
                out[i] = try specToModule(alloc, frame, unit_target, child);
                done = i + 1;
            }
            break :blk .{ .AND = out };
        },
    };
}

/// specRegion resolves one spec into the module-frame paths it covers:
/// `frame` is the directory the spec was written in (empty for a spec that
/// already is module-frame), and `unit_target` marks a unit target, whose
/// produced FS shifts beneath its single output path, so its output covers
/// that whole subtree rather than one file.
fn specRegion(alloc: std.mem.Allocator, frame: []const u8, unit_target: bool, spec: pathset.PathSet) !Region {
    return switch (spec) {
        .empty => .none,
        .all => .{ .subtree = try alloc.dupe(u8, frame) },
        .unit => |p| blk: {
            const full = try joinedPath(alloc, frame, p);
            break :blk if (unit_target) Region{ .subtree = full } else Region{ .file = full };
        },
        .prefix => |p| .{ .prefix = try joinedPath(alloc, frame, p) },
        .suffix => |s| blk: {
            const root = try alloc.dupe(u8, frame);
            errdefer alloc.free(root);
            break :blk .{ .suffix = .{ .root = root, .suf = try alloc.dupe(u8, s) } };
        },
        .NOT, .AND => .{ .expr = try specToModule(alloc, frame, unit_target, spec) },
    };
}

/// joinedPath joins a frame with a spec's path: "a/b" ++ "c.txt" is
/// "a/b/c.txt"; an empty frame leaves the path unchanged. The result is owned
/// by `alloc`.
fn joinedPath(alloc: std.mem.Allocator, frame: []const u8, p: []const u8) ![]u8 {
    if (frame.len == 0) return alloc.dupe(u8, p);
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ frame, p });
}

/// regionPathSet returns a borrowed PathSet view of a basic Region. `buf`
/// supplies backing storage for the suffix case (which becomes an AND); the
/// returned value must not outlive `buf`.
fn regionPathSet(r: Region, buf: *[2]pathset.PathSet) pathset.PathSet {
    return switch (r) {
        .none => .empty,
        .file => |p| .{ .unit = p },
        .subtree => |p| if (p.len == 0) .all else .{ .prefix = p },
        .prefix => |p| .{ .prefix = p },
        .suffix => |s| blk: {
            if (s.root.len == 0) break :blk .{ .suffix = s.suf };
            buf[0] = .{ .prefix = s.root };
            buf[1] = .{ .suffix = s.suf };
            break :blk .{ .AND = buf[0..2] };
        },
        .expr => |ps| ps,
    };
}

/// regionsMeet reports whether two regions can name a common path. It is
/// conservative in the same way as the plan's other spec checks: a true may
/// over-approximate, a false is exact.
fn regionsMeet(a: Region, b: Region) bool {
    if (a == .expr or b == .expr) {
        var ba: [2]pathset.PathSet = undefined;
        var bb: [2]pathset.PathSet = undefined;
        return regionPathSet(a, &ba).intersects(regionPathSet(b, &bb));
    }
    return switch (a) {
        .none => false,
        .file => |q| switch (b) {
            .none => false,
            .file => |p| std.mem.eql(u8, q, p),
            .subtree => |r| within(r, q),
            .prefix => |p| std.mem.startsWith(u8, q, p),
            .suffix => |s| unitUnderSuffix(s.root, s.suf, q),
            .expr => unreachable,
        },
        .subtree => |q| switch (b) {
            .none => false,
            .file => |p| within(q, p),
            .subtree => |r| prefixRelated(q, r),
            .prefix => |p| prefixRelated(q, p),
            .suffix => |s| subtreeMeetsSuffix(q, s.root),
            .expr => unreachable,
        },
        .prefix => |q| switch (b) {
            .none => false,
            .file => |p| std.mem.startsWith(u8, p, q),
            .subtree => |r| prefixRelated(q, r),
            .prefix => |p| prefixRelated(q, p),
            .suffix => |s| subtreeMeetsSuffix(q, s.root),
            .expr => unreachable,
        },
        .suffix => |s| switch (b) {
            .none => false,
            .file => |p| unitUnderSuffix(s.root, s.suf, p),
            .subtree => |r| subtreeMeetsSuffix(r, s.root),
            .prefix => |p| subtreeMeetsSuffix(p, s.root),
            // Two suffix regions share a path only when their roots can name
            // the same directory and one suffix ends in the other.
            .suffix => |t| prefixRelated(s.root, t.root) and
                (std.mem.endsWith(u8, s.suf, t.suf) or std.mem.endsWith(u8, t.suf, s.suf)),
            .expr => unreachable,
        },
        .expr => unreachable,
    };
}

/// within reports whether `path` is `dir` itself or lies beneath it,
/// respecting path boundaries ("a/bc" is not within "a/b"). An empty dir is
/// the module root, so every path is within it.
fn within(dir: []const u8, path: []const u8) bool {
    if (dir.len == 0) return true;
    if (std.mem.eql(u8, path, dir)) return true;
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

/// prefixRelated reports whether two roots/prefixes can share a path: one is
/// a byte prefix of the other (PathSet.prefix's semantics). It is
/// conservative for directory subtrees, where only a path-boundary prefix
/// shares paths, which is fine: a true may over-approximate.
fn prefixRelated(a: []const u8, b: []const u8) bool {
    return std.mem.startsWith(u8, a, b) or std.mem.startsWith(u8, b, a);
}

/// unitUnderSuffix reports whether the file `path` lies under `root` with a
/// root-relative part ending in `suf` — membership in a suffix region.
fn unitUnderSuffix(root: []const u8, suf: []const u8, path: []const u8) bool {
    if (!within(root, path)) return false;
    const rel = if (root.len == 0) path else if (path.len > root.len) path[root.len + 1 ..] else "";
    return std.mem.endsWith(u8, rel, suf);
}

/// subtreeMeetsSuffix reports whether a subtree and a suffix region can share
/// a path: any suffix can be written under the deeper of two related roots.
fn subtreeMeetsSuffix(subtree: []const u8, root: []const u8) bool {
    return prefixRelated(subtree, root);
}

/// outputsReachInput reports whether `producer` could write a path that
/// `consumer` reads: the check behind a target's needs.
fn outputsReachInput(alloc: std.mem.Allocator, consumer: models.Target, producer: models.Target) !bool {
    const frame = fileDir(producer.defined_at.path);
    for (consumer.input) |i| {
        const ir = try specRegion(alloc, "", false, i);
        defer ir.deinit(alloc);
        for (producer.output) |o| {
            const oreg = try specRegion(alloc, frame, producer.unit == 1, o);
            defer oreg.deinit(alloc);
            if (regionsMeet(ir, oreg)) return true;
        }
    }
    return false;
}

/// computeNeeds fills every target's `needs` with the indexes (in `targets`)
/// of the other targets whose outputs could produce a path it reads. A target
/// never needs itself: its inputs implicitly exclude its own outputs, and its
/// own index is skipped. The topological sort that follows orders the targets
/// and rejects cycles; freeTarget frees each needs list.
fn computeNeeds(alloc: std.mem.Allocator, targets: []models.Target) !void {
    for (targets, 0..) |*t, i| {
        var needs = std.array_list.Managed(u32).init(alloc);
        errdefer needs.deinit();
        for (targets, 0..) |other, j| {
            if (i == j) continue;
            if (try outputsReachInput(alloc, t.*, other)) try needs.append(@intCast(j));
        }
        t.needs = try needs.toOwnedSlice();
    }
}

/// computeNeedSubmodules fills every target's `need_submodules` with the
/// indexes (in `submods`) of the submodules whose files it reads. A submodule
/// supplies both its original files and its built files, so either matches.
/// The build waits for each named submodule before assembling the target's
/// input tree; freeTarget frees the list.
fn computeNeedSubmodules(alloc: std.mem.Allocator, targets: []models.Target, submods: []const []const u8) !void {
    if (submods.len == 0) return;
    for (targets) |*t| {
        var list = std.array_list.Managed(u32).init(alloc);
        errdefer list.deinit();
        for (submods, 0..) |submod, i| {
            if (try inputsReachSubmodule(alloc, t.*, submod)) try list.append(@intCast(i));
        }
        t.need_submodules = try list.toOwnedSlice();
    }
}

/// targetOutputMeets reports whether any of `t`'s output specs could produce
/// a path that `spec` (a module-frame PathSet) contains. A unit target's
/// single output covers the whole subtree beneath its derived path, so a
/// query naming a file under it still matches (see specRegion). The check is
/// conservative like the plan's other region checks: a true may
/// over-approximate, a false is exact.
pub fn targetOutputMeets(alloc: std.mem.Allocator, t: models.Target, spec: pathset.PathSet) !bool {
    const qreg = try specRegion(alloc, "", false, spec);
    defer qreg.deinit(alloc);
    const frame = fileDir(t.defined_at.path);
    for (t.output) |o| {
        const oreg = try specRegion(alloc, frame, t.unit == 1, o);
        defer oreg.deinit(alloc);
        if (regionsMeet(qreg, oreg)) return true;
    }
    return false;
}

/// selectDirect marks the targets a build query names directly: every target
/// whose outputs could produce a path one of the query's specs contains. An
/// empty query selects every target (the default whole-module build), as does
/// a query containing `all`. Needs are not propagated here; see selectTargets
/// for the full selection the build runs. The result is owned by `alloc`.
pub fn selectDirect(alloc: std.mem.Allocator, targets: []const models.Target, query: []const pathset.PathSet) ![]bool {
    const selected = try alloc.alloc(bool, targets.len);
    errdefer alloc.free(selected);
    @memset(selected, false);

    if (query.len == 0) {
        @memset(selected, true);
        return selected;
    }
    for (query) |q| {
        if (q.isAll()) {
            @memset(selected, true);
            return selected;
        }
    }

    for (targets, 0..) |t, i| {
        for (query) |q| {
            if (try targetOutputMeets(alloc, t, q)) {
                selected[i] = true;
                break;
            }
        }
    }
    return selected;
}

/// queryIsAll reports whether `query` selects every target: an empty query, or
/// one containing `all`.
pub fn queryIsAll(query: []const pathset.PathSet) bool {
    if (query.len == 0) return true;
    for (query) |q| {
        if (q.isAll()) return true;
    }
    return false;
}

/// submoduleQueryExpr transforms one module-frame PathSet into the equivalent
/// PathSet over paths relative to the submodule `root`. Specs that can name
/// nothing inside the submodule become `.empty`.
fn submoduleQueryExpr(alloc: std.mem.Allocator, spec: pathset.PathSet, root: []const u8) !pathset.PathSet {
    return switch (spec) {
        .empty => .empty,
        .all => .all,
        .suffix => |s| .{ .suffix = try alloc.dupe(u8, s) },
        .unit => |p| blk: {
            const rel = stripRoot(root, p) orelse break :blk .empty;
            // A unit spec naming the submodule's own root has no file target
            // inside the submodule to name.
            if (rel.len == 0) break :blk .empty;
            break :blk .{ .unit = try alloc.dupe(u8, rel) };
        },
        .prefix => |p| blk: {
            if (std.mem.startsWith(u8, root, p)) {
                // Every path under the root starts with the prefix.
                break :blk .all;
            }
            if (stripRoot(root, p)) |rel| {
                break :blk if (rel.len == 0) .all else .{ .prefix = try alloc.dupe(u8, rel) };
            }
            break :blk .empty;
        },
        .NOT => |child| blk: {
            const inner = try submoduleQueryExpr(alloc, child.*, root);
            errdefer {
                var tmp = inner;
                tmp.destroy(alloc);
            }
            if (inner.isEmpty()) {
                var tmp = inner;
                tmp.destroy(alloc);
                break :blk .all;
            }
            if (inner.isAll()) {
                var tmp = inner;
                tmp.destroy(alloc);
                break :blk .empty;
            }
            const out = try alloc.create(pathset.PathSet);
            out.* = inner;
            break :blk .{ .NOT = out };
        },
        .AND => |children| blk: {
            if (children.len == 0) break :blk .all;
            const out = try alloc.alloc(pathset.PathSet, children.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |*c| c.destroy(alloc);
                alloc.free(out);
            }
            for (children, 0..) |child, i| {
                out[i] = try submoduleQueryExpr(alloc, child, root);
                done = i + 1;
                if (out[i].isEmpty()) {
                    for (out[0..done]) |*c| c.destroy(alloc);
                    alloc.free(out);
                    break :blk .empty;
                }
            }
            break :blk .{ .AND = out };
        },
    };
}

/// submoduleQuery transforms a module-frame build query into the query the
/// submodule rooted at `root` runs with: each spec is restricted and re-rooted
/// to the submodule's subtree (see submoduleQueryExpr). Specs that cannot name
/// anything inside the submodule are dropped, so an empty result means the
/// submodule has nothing the query asks for. An empty `query` (the whole-module
/// build) selects everything. The result is owned by `alloc`.
pub fn submoduleQuery(alloc: std.mem.Allocator, query: []const pathset.PathSet, root: []const u8) ![]pathset.PathSet {
    if (query.len == 0) {
        const out = try alloc.alloc(pathset.PathSet, 1);
        out[0] = .all;
        return out;
    }
    var out = std.array_list.Managed(pathset.PathSet).init(alloc);
    errdefer {
        for (out.items) |*spec| spec.destroy(alloc);
        out.deinit();
    }
    for (query) |spec| {
        const transformed = try submoduleQueryExpr(alloc, spec, root);
        if (transformed.isEmpty()) {
            var tmp = transformed;
            tmp.destroy(alloc);
            continue;
        }
        out.append(transformed) catch |err| {
            var tmp = transformed;
            tmp.destroy(alloc);
            return err;
        };
    }
    return out.toOwnedSlice();
}

/// stripRoot returns `path` relative to the submodule `root` when it names the
/// root or lies beneath it (the root itself yields ""), else null. A prefix
/// spec may carry the separator the root ends at ("sub/" for the root "sub"),
/// which names the whole subtree too.
fn stripRoot(root: []const u8, path: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, path, root)) return "";
    if (path.len == root.len + 1 and std.mem.startsWith(u8, path, root) and path[root.len] == '/') return "";
    if (path.len > root.len and std.mem.startsWith(u8, path, root) and path[root.len] == '/') return path[root.len + 1 ..];
    return null;
}

/// selectTargets marks the targets a build with `query` should run: every
/// target whose outputs could produce a path one of the query's specs
/// contains, plus every target those targets need, transitively. An empty
/// query selects every target (the default whole-module build), as does a
/// query containing `all`. Targets are topologically sorted (a target always
/// follows the targets it needs), so one reverse pass propagates selection
/// through the needs graph: a need selected from a later dependent is
/// processed when the scan reaches it. The result is owned by `alloc`.
pub fn selectTargets(alloc: std.mem.Allocator, targets: []const models.Target, query: []const pathset.PathSet) ![]bool {
    const selected = try selectDirect(alloc, targets, query);
    errdefer alloc.free(selected);

    var i = targets.len;
    while (i > 0) {
        i -= 1;
        if (!selected[i]) continue;
        for (targets[i].needs) |need| selected[need] = true;
    }
    return selected;
}

/// inputsReachSubmodule reports whether any of `t`'s input specs could name a
/// path at or under the submodule root `submod`.
fn inputsReachSubmodule(alloc: std.mem.Allocator, t: models.Target, submod: []const u8) !bool {
    const subreg = Region{ .subtree = submod };
    for (t.input) |i| {
        const ireg = try specRegion(alloc, "", false, i);
        defer ireg.deinit(alloc);
        if (regionsMeet(subreg, ireg)) return true;
    }
    return false;
}

/// appendReadSpecsInSubmodule appends to `out` every input spec of `t` that
/// could name a path at or under the submodule root `submod`. Input specs are
/// module-relative (see models.Target), so no frame applies; transformed with
/// submoduleQuery, these specs name exactly what `t` reads inside the
/// submodule, which is what the submodule's build is narrowed to. The specs
/// are borrowed from the plan: `out` owns only its own buffer.
pub fn appendReadSpecsInSubmodule(alloc: std.mem.Allocator, t: models.Target, submod: []const u8, out: *std.array_list.Managed(pathset.PathSet)) !void {
    const subreg = Region{ .subtree = submod };
    for (t.input) |spec| {
        const ireg = try specRegion(alloc, "", false, spec);
        defer ireg.deinit(alloc);
        if (regionsMeet(subreg, ireg)) try out.append(spec);
    }
}

/// checkSubmoduleWrites reports every one of `t`'s output specs that could
/// write a path at or under one of the module's submodules, and returns true
/// when anything was reported. A submodule's subtree is a gap in this module:
/// its own build produces it, and this module's targets may only read it.
fn checkSubmoduleWrites(self: *Self, alloc: std.mem.Allocator, t: models.Target) !bool {
    if (self.submods.len == 0) return false;
    const frame = fileDir(t.defined_at.path);
    var invalid = false;
    for (t.output) |spec| {
        const oreg = try specRegion(alloc, frame, t.unit == 1, spec);
        defer oreg.deinit(alloc);
        for (self.submods) |submod| {
            if (!regionsMeet(.{ .subtree = submod }, oreg)) continue;
            const desc = try describeSpec(alloc, frame, spec);
            defer alloc.free(desc);
            try self.report("plan: {s}: output {s} writes into submodule \"{s}\"", .{ t.defined_at.path, desc, submod });
            invalid = true;
        }
    }
    return invalid;
}

/// writeSpec renders one PathSet expression for diagnostics.
fn writeSpec(w: *std.Io.Writer, spec: pathset.PathSet) !void {
    switch (spec) {
        .unit => |p| try w.print("unit \"{s}\"", .{p}),
        .prefix => |p| try w.print("prefix \"{s}\"", .{p}),
        .suffix => |p| try w.print("suffix \"{s}\"", .{p}),
        .empty => try w.writeAll("empty"),
        .all => try w.writeAll("all"),
        .NOT => |child| {
            try w.writeAll("not ");
            try writeSpec(w, child.*);
        },
        .AND => |children| {
            try w.writeAll("and [");
            for (children, 0..) |child, i| {
                if (i > 0) try w.writeAll(", ");
                try writeSpec(w, child);
            }
            try w.writeAll("]");
        },
    }
}

/// describeSpec renders one output spec for diagnostics, framed by its
/// target's root: e.g. `build/unit "app"`. The result is owned by `alloc`.
fn describeSpec(alloc: std.mem.Allocator, frame: []const u8, spec: pathset.PathSet) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    if (frame.len > 0 and spec != .AND and spec != .NOT) try buf.writer.print("{s}/", .{frame});
    try writeSpec(&buf.writer, spec);
    return buf.toOwnedSlice();
}

/// unitTarget derives the target for the unit file at `path`: its .input
/// specs are normalized to module-root-relative paths, and its single output
/// is the path derived from the file's name (DESIGN: hello.txt.want produces
/// hello.txt), interpreted in the target's frame — the planning file's
/// directory.
fn unitTarget(self: *Self, path: []const u8, file: models.UnitFile) !models.Target {
    const alloc = self.alloc;
    const name = unitOutputName(path) orelse {
        // Nothing can be derived for this file name: report it like any other
        // rejected output path.
        try self.reportSpec(path, .{ .unit = "" }, error.EmptyPath, false);
        return error.EmptyPath;
    };
    const output = try alloc.alloc(pathset.PathSet, 1);
    errdefer alloc.free(output);
    output[0] = .{ .unit = try alloc.dupe(u8, name) };
    errdefer alloc.free(output[0].unit);

    const input = try self.normalizedSpecs(path, file.input, true);
    errdefer freeSpecs(alloc, input);

    const defined = try alloc.dupe(u8, path);
    errdefer alloc.free(defined);

    return .{
        .input = input,
        .output = output,
        .defined_at = .{ .path = defined, .n = 0 },
        .unit = 1,
        .work = file.do,
        // computeNeeds fills this in once every target is planned.
        .needs = &.{},
    };
}

/// multiTarget derives one target of the multi file at `path`: the `n`-th
/// entry of its .targets list. Its declared inputs are normalized to
/// module-root-relative paths and its declared outputs stay in the target's
/// frame — the planning file's directory.
fn multiTarget(self: *Self, path: []const u8, n: u32, item: models.MultiFile.Item) !models.Target {
    const alloc = self.alloc;
    const input = try self.normalizedSpecs(path, item.input, true);
    errdefer freeSpecs(alloc, input);
    const output = try self.normalizedSpecs(path, item.output, false);
    errdefer freeSpecs(alloc, output);

    const defined = try alloc.dupe(u8, path);
    errdefer alloc.free(defined);

    return .{
        .input = input,
        .output = output,
        .defined_at = .{ .path = defined, .n = n },
        .unit = 0,
        .work = item.do,
        // computeNeeds fills this in once every target is planned.
        .needs = &.{},
    };
}

/// normalizedSpecs normalizes one target's spec list against its planning
/// file at `path` (see normalizeSpec). A rejected spec is reported into the
/// pass's diagnostics before its error is returned. The result and its
/// strings are owned by the allocator; free it with freeSpecs.
fn normalizedSpecs(self: *Self, path: []const u8, specs: []const pathset.PathSet, input_frame: bool) ![]pathset.PathSet {
    const alloc = self.alloc;
    const dir = fileDir(path);
    const out = try alloc.alloc(pathset.PathSet, specs.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |spec| freeSpec(alloc, spec);
        alloc.free(out);
    }
    for (specs, 0..) |spec, i| {
        if (normalizeSpec(alloc, dir, spec, input_frame)) |ok| {
            out[i] = ok;
        } else |err| {
            try self.reportSpec(path, spec, err, input_frame);
            return err;
        }
        done = i + 1;
    }
    return out;
}

/// normalizeSpec resolves one spec against its frame. Inputs are
/// module-root-relative: a leading ./ makes the path relative to the
/// planning file, so it joins the file's directory (DESIGN). Outputs live in
/// the target's result frame (the planning file's directory), so a leading
/// ./ is redundant and simply stripped. Absolute paths are rejected in both
/// frames (DESIGN: paths may not start with a /), as are empty paths, bare
/// ".", and any path containing a ".." segment (a ".." input could escape
/// the module root; a ".." output would write outside the planning file's
/// directory, which DESIGN forbids). AND/NOT normalize their children
/// recursively.
fn normalizeSpec(alloc: std.mem.Allocator, dir: []const u8, spec: pathset.PathSet, input_frame: bool) !pathset.PathSet {
    return switch (spec) {
        .empty, .all => spec,
        .unit, .prefix, .suffix => try normalizeLeafSpec(alloc, dir, spec, input_frame),
        .NOT => |child| blk: {
            const inner = try normalizeSpec(alloc, dir, child.*, input_frame);
            errdefer {
                var tmp = inner;
                tmp.destroy(alloc);
            }
            const out = try alloc.create(pathset.PathSet);
            out.* = inner;
            break :blk .{ .NOT = out };
        },
        .AND => |children| blk: {
            const out = try alloc.alloc(pathset.PathSet, children.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |*c| c.destroy(alloc);
                alloc.free(out);
            }
            for (children, 0..) |child, i| {
                out[i] = try normalizeSpec(alloc, dir, child, input_frame);
                done = i + 1;
            }
            break :blk .{ .AND = out };
        },
    };
}

fn normalizeLeafSpec(alloc: std.mem.Allocator, dir: []const u8, spec: pathset.PathSet, input_frame: bool) !pathset.PathSet {
    const p = specPath(spec) orelse return spec;
    if (p.len == 0 or (p.len == 1 and p[0] == '.')) return error.EmptyPath;
    if (p[0] == '/') return error.AbsolutePath;
    if (hasDotDotSegment(p)) return error.DotDotPath;
    var rest: []const u8 = p;
    var rel = false;
    if (std.mem.startsWith(u8, p, "./")) {
        rel = true;
        rest = p[2..];
        if (rest.len == 0 or rest[0] == '/') return error.EmptyPath;
    }
    if (rel and input_frame) {
        const joined = if (dir.len == 0)
            try alloc.dupe(u8, rest)
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, rest });
        return taggedSpec(spec, joined);
    }
    return taggedSpec(spec, try alloc.dupe(u8, rest));
}

/// hasDotDotSegment reports whether any '/'-separated segment of `p` is
/// exactly "..".
fn hasDotDotSegment(p: []const u8) bool {
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

/// specPath returns the string a spec carries, or null for the pathless
/// empty and all cases.
fn specPath(spec: pathset.PathSet) ?[]const u8 {
    return switch (spec) {
        .unit, .prefix, .suffix => |p| p,
        .empty, .all => null,
        .NOT => |child| specPath(child.*),
        .AND => |children| blk: {
            for (children) |child| {
                if (specPath(child)) |p| break :blk p;
            }
            break :blk null;
        },
    };
}

/// taggedSpec rebuilds spec with the same case around the string `p`.
fn taggedSpec(spec: pathset.PathSet, p: []const u8) pathset.PathSet {
    return switch (spec) {
        .unit => .{ .unit = p },
        .prefix => .{ .prefix = p },
        .suffix => .{ .suffix = p },
        .empty => .empty,
        .all => .all,
        .NOT, .AND => spec,
    };
}

/// unitOutputName derives a unit file's output name from its path: the
/// filename minus the .want extension (DESIGN: hello.txt.want produces
/// hello.txt). Null when the derived name would be empty.
fn unitOutputName(path: []const u8) ?[]const u8 {
    const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
    if (!std.mem.endsWith(u8, name, models.WANT_EXT)) return null;
    const out = name[0 .. name.len - models.WANT_EXT.len];
    if (out.len == 0) return null;
    return out;
}

/// fileDir returns the directory component of `path` (everything up to the
/// last slash), or "" when the path has none.
fn fileDir(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[0..i] else "";
}

/// freeTarget frees a merged target's spec lists and its provenance path.
/// The do Proc is a parsed value and is not freed here.
fn freeTarget(alloc: std.mem.Allocator, t: models.Target) void {
    freeSpecs(alloc, t.input);
    freeSpecs(alloc, t.output);
    alloc.free(t.defined_at.path);
    alloc.free(t.needs);
    alloc.free(t.need_submodules);
}

/// freeSpec frees one PathSet's owned parts.
fn freeSpec(alloc: std.mem.Allocator, spec: pathset.PathSet) void {
    var s = spec;
    s.destroy(alloc);
}

/// freeSpecs frees a PathSet slice's strings and the slice itself.
fn freeSpecs(alloc: std.mem.Allocator, specs: []const pathset.PathSet) void {
    for (specs) |spec| freeSpec(alloc, spec);
    alloc.free(specs);
}

/// StdLib is the want standard library: a JSONSource whose keys are package
/// paths relative to the top-level stdlib/ (e.g. "build/build.sp") and whose
/// values are the package sources. It is embedded in the want module so a
/// Planner can hand it to its spore Session (and render it into a store).
pub const StdLib = @import("stdlib_source.zig");

/// stdLibSource returns the embedded want standard library as a spore Source
/// namespaced under "want:", so callers import its packages as "want:build",
/// "want:os/linux", and so on.
pub fn stdLibSource() spore.Source {
    var s = StdLib.source();
    s.prefix = "want:";
    return s;
}

/// wantStdLibRoot renders the embedded want stdlib (StdLib) into a
/// wantfs.Segment in `wo`, so callers can hand it to a want.plan job as a
/// wantfs tree. The spore stdlib is appended automatically by the spore
/// Session.
pub fn wantStdLibRoot(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO) !wantfs.Segment {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, StdLib.data, .{});
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.NotJSONObject,
    };

    // The embedded tree carries the package sources (.sp) and the Zig and
    // linker sources a package builds its guest programs from. Render both:
    // `LATEST` is a filesystem, so a proc that takes it can hand the guest
    // sources to `zig.build` as well as import the packages.
    const Entry = struct { path: []const u8, mode: u32 };
    var entries = std.ArrayList(Entry).empty;
    defer entries.deinit(allocator);
    var it = obj.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, StdLib.extra_path)) continue;
        try entries.append(allocator, .{ .path = kv.key_ptr.*, .mode = 0o100644 });
    }
    try entries.append(allocator, .{ .path = StdLib.extra_path, .mode = 0o100755 });
    std.mem.sort(Entry, entries.items, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lt);

    // The Writer requires paths in strictly increasing byte order, so the
    // sorted key list is written in order.
    var writer = try wantfs.Writer.init(allocator, wo);
    defer writer.deinit();
    for (entries.items) |e| {
        if (std.mem.eql(u8, e.path, StdLib.extra_path)) {
            try writer.putFile(io, e.path, e.mode, StdLib.extra_data);
            continue;
        }
        const value = obj.get(e.path).?;
        const decoded = try stdlibValueBytes(allocator, value);
        defer if (decoded.owned) allocator.free(decoded.bytes);
        try writer.putFile(io, e.path, e.mode, decoded.bytes);
    }
    return try (try writer.flush(io)).clone(allocator);
}

/// stdlibValueBytes decodes one embedded stdlib entry: text sources are JSON
/// strings, while binary payloads (non-UTF-8, such as the wasm shim ELF) are
/// JSON arrays of byte values. `owned` reports whether the caller must free
/// the returned bytes.
fn stdlibValueBytes(allocator: std.mem.Allocator, value: std.json.Value) !struct { bytes: []const u8, owned: bool } {
    return switch (value) {
        .string => |s| .{ .bytes = s, .owned = false },
        .object => |obj| blk: {
            const b64_val = obj.get("base64") orelse return error.InvalidStdlibValue;
            if (b64_val != .string) return error.InvalidStdlibValue;
            const b64 = b64_val.string;
            const size = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidStdlibValue;
            const out = try allocator.alloc(u8, size);
            errdefer allocator.free(out);
            std.base64.standard.Decoder.decode(out, b64) catch return error.InvalidStdlibValue;
            break :blk .{ .bytes = out, .owned = true };
        },
        .array => |arr| blk: {
            const out = try allocator.alloc(u8, arr.items.len);
            errdefer allocator.free(out);
            for (arr.items, 0..) |item, i| {
                const n = switch (item) {
                    .integer => |x| x,
                    else => return error.InvalidStdlibValue,
                };
                if (n < 0 or n > 255) return error.InvalidStdlibValue;
                out[i] = @intCast(n);
            }
            break :blk .{ .bytes = out, .owned = true };
        },
        else => return error.InvalidStdlibValue,
    };
}
