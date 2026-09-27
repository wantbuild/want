const std = @import("std");
const sys = @import("../../sys/root.zig");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const spore = @import("spore");

pub const OP_PICK = "want.pick";
pub const OP_PLACE = "want.place";
pub const OP_PLAN = "want.plan";
pub const OP_LS = "want.ls";
pub const OP_EMPTY_DIR = "want.emptyDir";
pub const OP_FILTER_PATHS = "want.filterPaths";

/// Planning file extensions (DESIGN): a unit-wantfile declares one implicit
/// target; a multi-wantfile declares a list of targets.
pub const WANT_EXT = ".want";
pub const WANTS_EXT = ".wants";

/// PickTask selects a path within a wantfs filesystem and re-roots it: the
/// entries at or below `path` are shifted to the root of a new filesystem.
/// Picking a file yields a flat single-file Segment (the shape linux.cspawn's
/// executable and wantfs.readFile expect); picking a directory yields that
/// directory's subtree at the new root.
pub const PickTask = struct {
    root: wantfs.Segment,
    path: []const u8,
};

/// PlaceEnt is one entry of a PlaceTask: a name and the single-file Segment
/// mounted at it. It is wantfs.Placement, so the field names match the want
/// stdlib's build.PlaceEnt and the spore-constructed task unwraps against it.
pub const PlaceEnt = wantfs.Placement;

/// PlaceTask is the input to the want.place operator: single-file Segments
/// mounted at names. Segment.place does the mounting and merging.
pub const PlaceTask = struct {
    ents: []const PlaceEnt,
};

/// PlanTask plans a build from a module's planning tree. `cfgfs` is the
/// module's filtered filesystem, which only contains the .want/.wants files
/// relevant for planning (Module.cfgfs). `srcfs` is the module's importable
/// source tree (Module.plansrc): a planning file's unqualified imports
/// resolve against it. It carries only the module's `.sp` package sources —
/// the only paths such an import can name — which also keys this op's task
/// cache, so an edit to a file the plan cannot reach leaves a cached plan
/// intact. `stdlib` is the embedded want standard library (stdlib/) rendered
/// as a wantfs tree: planning files import its packages as `want:build`,
/// `want:build/paths`, `want:zig`, and so on. The spore standard library is
/// appended by the Builder under `core:`.
pub const PlanTask = struct {
    cfgfs: wantfs.Segment,
    srcfs: wantfs.Segment,
    stdlib: wantfs.Segment,
};

/// PathSpec is one spec in a target's input or output list: the wire form of
/// the want stdlib's paths.Set value (`(#TaggedUnion {.unit = String
/// .prefix = String .suffix = String})`). The case order must mirror the
/// spore TaggedUnion's.
pub const PathSpec = union(enum) {
    unit: []const u8,
    prefix: []const u8,
    suffix: []const u8,

    /// contains reports whether `path` lies in the set this spec names, with
    /// the same unit/prefix/suffix semantics as the want module's
    /// pathset.PathSet and the spore stdlib's build/paths Set.
    pub fn contains(self: PathSpec, path: []const u8) bool {
        return switch (self) {
            .unit => |p| std.mem.eql(u8, p, path),
            .prefix => |p| std.mem.startsWith(u8, path, p),
            .suffix => |p| std.mem.endsWith(u8, path, p),
        };
    }
};

/// LsTask lists the immediate children of `path` within `root`. An empty path
/// names the root of the tree.
pub const LsTask = struct {
    root: wantfs.Segment,
    path: []const u8,
};

/// EmptyDirTask takes no input (a Unit-shaped task) and yields an empty
/// wantfs.Segment.
pub const EmptyDirTask = struct {};

/// FilterPathsTask is the input to the want.filterPaths operator: the FS to
/// filter and the single PathSet selecting the entries to keep. It mirrors
/// the wire FilterPathsTask in the build stdlib, whose field order is
/// `(#Struct {.root = FS .paths = Set})`.
pub const FilterPathsTask = struct {
    root: wantfs.Segment,
    paths: PathSpec,
};

/// JobPort is the typed jobs-system port a build context carries: the
/// capability to spawn/await child jobs. Its descriptor is
/// `(#Port JobReq JobResp)`, matching the spore stdlib's build.JobCtx.
pub const JobPort = exec_root.JobPort;

/// BuildCtx is the build context handed to a target's do proc: the build's
/// job port and the target's filtered input tree. It mirrors the spore
/// stdlib's build.Ctx (`(#Struct {.jobs = JobCtx .input = FS})`). By
/// convention the jobs port comes first, matching download.DownloadCtx.
pub const BuildCtx = struct {
    jobs: JobPort,
    input: wantfs.Segment,
};

/// BuildCtxM is BuildCtx mapped into its marshaled (mycelium) form: the
/// annotated Distinct the Proc type system and descriptors address. The Proc
/// in/out types must be mycelium value types, so Work uses this mapping even
/// though callers construct and consume the plain BuildCtx struct.
pub const BuildCtxM = exec_root.task_marshaller.typeOfMarshal(BuildCtx);

/// Work is something to compute: the proc called to produce a target's
/// build (DESIGN Target.do: `Proc build.Ctx build.FS`). Its declared output
/// type is permissive (AnyValue), so a planning file's `\(ctx: build.Ctx)
/// build.FS` proc conforms; the real output descriptor rides in the value.
pub const Work = myc.Proc(BuildCtxM, myc.AnyValue);

/// UnitFile is the shape a unit-wantfile (`.want`) compiles against: its
/// `.input`/`.do` exports name the fields (DESIGN unit-wantfile). The file's
/// output path is derived from its name (hello.txt.want produces hello.txt),
/// so no output is declared.
pub const UnitFile = struct {
    input: []const PathSpec,
    do: Work,
};

/// MultiTarget is one entry of a `.wants` file's `.targets` list: its
/// `.input`/`.output`/`.do` exports name the fields (DESIGN multi-wantfile).
/// output is the set of PathSets the target's build may write to, in the
/// frame of the .wants file's parent directory.
pub const MultiTarget = struct {
    input: []const PathSpec,
    output: []const PathSpec,
    do: Work,
};

/// MultiFile is the shape a multi-wantfile (`.wants`) compiles against: its
/// `.targets` export is the list of targets to build.
pub const MultiFile = struct {
    targets: []const MultiTarget,
};

/// Target is one build target in a Plan: the wire form of want.Target
/// (DESIGN). unit marks a target from a unit-wantfile (`.want`): its
/// output is the single derived path (the filename minus .want) and its
/// entire result FS shifts into place beneath it — no output filtering.
/// A multi target (from `.targets`) filters its result through its
/// declared outputs instead. src is the planning file the target came
/// from (its provenance). input is the set of module-root-relative paths
/// the target's do proc depends on (after ./ normalization). output is
/// the set of PathSets the build may write to, interpreted in the frame
/// of `root` — the planning file's directory, which is also where the do
/// proc's returned FS is re-rooted.
pub const Target = struct {
    input: []const PathSpec,
    output: []const PathSpec,
    src: []const u8,
    root: []const u8,
    unit: u1,
    do: Work,
};

/// Plan is the set of targets to build: the wire form of want.Plan, returned
/// by the want.plan op.
pub const Plan = struct {
    targets: []const Target,

    /// deinit frees memory allocated during unmarshal: every target's spec
    /// strings, src/root strings, and the targets slice itself.
    pub fn deinit(self: *Plan, alloc: std.mem.Allocator) void {
        for (self.targets) |*t| {
            freeSpecs(alloc, t.input);
            freeSpecs(alloc, t.output);
            alloc.free(t.src);
            alloc.free(t.root);
        }
        alloc.free(self.targets);
    }
};

/// freeSpecs frees a PathSpec slice's strings and the slice itself.
fn freeSpecs(alloc: std.mem.Allocator, specs: []const PathSpec) void {
    for (specs) |n| switch (n) {
        .unit, .prefix, .suffix => |p| alloc.free(p),
    };
    alloc.free(specs);
}

pub const Executor = struct {
    state_dir: std.Io.Dir,

    pub fn init(state_dir: std.Io.Dir) Executor {
        return .{ .state_dir = state_dir };
    }

    pub const op_names = [_][]const u8{
        OP_PICK,
        OP_PLACE,
        OP_PLAN,
        OP_LS,
        OP_EMPTY_DIR,
        OP_FILTER_PATHS,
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
                .{ "pick", OP_PICK, PickTask },
                .{ "place", OP_PLACE, PlaceTask },
                .{ "plan", OP_PLAN, PlanTask },
                .{ "ls", OP_LS, LsTask },
                .{ "empty_dir", OP_EMPTY_DIR, EmptyDirTask },
                .{ "filter_paths", OP_FILTER_PATHS, FilterPathsTask },
            },
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .pick => |t| try execPick(jc, alloc, t),
            .place => |t| try execPlace(jc, alloc, t),
            .plan => |t| try execPlan(jc, alloc, t),
            .ls => |t| try execLs(jc, alloc, t),
            .empty_dir => |t| try execEmptyDir(jc, alloc, t),
            .filter_paths => |t| try execFilterPaths(jc, alloc, t),
        };
    }

    /// execPick shifts the selected path to the root of a new filesystem. It
    /// iterates the source Segment once, keeping every entry whose path is the
    /// target or lies strictly beneath it, and rewrites its path by stripping
    /// the target prefix. Extent blobs are already content-addressed in the
    /// store, so their references are reused unchanged (no data is re-read or
    /// re-posted); only the entry paths are re-encoded.
    pub fn execPick(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: PickTask) !sys.Result {
        const seg = try task.root.pick(jc.io, alloc, jc.store.ro(), jc.store.wo(), task.path);
        return .{ .ok = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, jc.io, jc.store.wo(), seg) };
    }

    /// execPlace mounts each entry's single-file Segment at its name.
    /// wantfs.Segment.place owns the fast-path/merge decision and the wire
    /// work; the op just marshals the result.
    pub fn execPlace(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: PlaceTask) !sys.Result {
        const seg = try wantfs.Segment.place(jc.io, alloc, jc.store.ro(), jc.store.wo(), task.ents);
        return .{ .ok = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, jc.io, jc.store.wo(), seg) };
    }

    /// execPlan derives the build Plan from the planning tree: every .want
    /// file evaluates as a spore Body against the UnitFile shape and every
    /// .wants file against the MultiFile shape (DESIGN step 2), and the
    /// results become the Plan's targets. A unit file's output is derived
    /// from its name (hello.txt.want produces hello.txt, in the file's
    /// directory); a multi file's targets carry their declared .output
    /// lists. Input paths are resolved against the module root, with a
    /// leading ./ making them relative to the planning file; absolute paths
    /// are rejected. A file whose compile fails produces a Failure result
    /// carrying the rendered diagnostics. (DESIGN step 3's cross-target plan
    /// validation is not here yet.)
    pub fn execPlan(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: PlanTask) !sys.Result {
        const io = jc.io;

        var targets = std.array_list.Managed(Target).init(alloc);
        defer targets.deinit();

        var it = try wantfs.Iter.init(io, alloc, jc.store.ro(), task.cfgfs, .{});
        defer it.deinit();
        while (try it.next(io)) |entry| {
            // The info entry is the file itself; extents share its path. The
            // planning tree is pre-filtered to .want/.wants files, so every
            // info entry is a planning file.
            if (entry.key.end_at != 0) continue;
            const path = try alloc.dupe(u8, entry.key.path);
            defer alloc.free(path);
            const dir = fileDir(path);

            var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
            defer diags.deinit();
            const src = try wantfs.readFileAlloc(io, alloc, jc.store.ro(), task.cfgfs, path);
            defer alloc.free(src);

            if (std.mem.endsWith(u8, path, WANTS_EXT)) {
                const file = evalPlanningFile(MultiFile, jc, alloc, task, path, src, &diags) catch |err| {
                    if (err != error.CompileFailed) return err;
                    return .{ .err = try planningFailure(jc, alloc, err, path, src, &diags) };
                };
                std.log.info("want.plan: {s}: {d} target(s)", .{ path, file.targets.len });
                for (file.targets) |mt| {
                    const pin = try plannedSpecs(jc, alloc, path, mt.input, dir, true);
                    if (pin == .fail) return .{ .err = pin.fail };
                    const pout = try plannedSpecs(jc, alloc, path, mt.output, dir, false);
                    if (pout == .fail) return .{ .err = pout.fail };
                    try targets.append(.{
                        .input = pin.specs,
                        .output = pout.specs,
                        .src = try alloc.dupe(u8, path),
                        .root = try alloc.dupe(u8, dir),
                        .unit = 0,
                        .do = mt.do,
                    });
                }
            } else {
                const file = evalPlanningFile(UnitFile, jc, alloc, task, path, src, &diags) catch |err| {
                    if (err != error.CompileFailed) return err;
                    return .{ .err = try planningFailure(jc, alloc, err, path, src, &diags) };
                };
                const pin = try plannedSpecs(jc, alloc, path, file.input, dir, true);
                if (pin == .fail) return .{ .err = pin.fail };
                // The unit file's output is its name minus the .want
                // extension, in the file's directory (DESIGN).
                const name = unitOutputName(path) orelse
                    return .{ .err = try specFailure(jc, alloc, path, .{ .unit = "" }, error.EmptyPath, false) };
                const output = try alloc.alloc(PathSpec, 1);
                output[0] = .{ .unit = try alloc.dupe(u8, name) };
                std.log.info("want.plan: {s}: 1 target", .{path});
                try targets.append(.{
                    .input = pin.specs,
                    .output = output,
                    .src = try alloc.dupe(u8, path),
                    .root = try alloc.dupe(u8, dir),
                    .unit = 1,
                    .do = file.do,
                });
            }
        }

        const plan = Plan{ .targets = try targets.toOwnedSlice() };
        std.log.info("want.plan ok: {d} target(s) for {d} planning entries", .{ plan.targets.len, task.cfgfs.idx.item_count });
        return .{ .ok = try exec_root.task_marshaller.makeAnyValue(Plan, io, jc.store.wo(), plan) };
    }

    /// execLs returns the immediate children of `task.path` within
    /// `task.root`, deduplicated and in ascending byte order. `path` itself may
    /// be recorded as an explicit entry (a directory or a file) or be implied
    /// by entries strictly beneath it. A path naming a regular file, or one
    /// with no entry at all, is an application error.
    pub fn execLs(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: LsTask) !sys.Result {
        const io = jc.io;
        const path = std.mem.trim(u8, task.path, "/");

        // Child names are duplicated out of the iterator's reused path buffer
        // into `alloc` before advancing.
        var names = std.array_list.Managed([]const u8).init(alloc);
        defer names.deinit();

        var it = try wantfs.Iter.init(io, alloc, jc.store.ro(), task.root, .{});
        defer it.deinit();

        var exists = false;
        var is_file = false;

        while (try it.next(io)) |entry| {
            const p = entry.key.path;
            if (path.len == 0) {
                if (p.len == 0) {
                    exists = true;
                    if (entryIsFile(entry)) is_file = true;
                    continue;
                }
                exists = true;
                try appendChild(alloc, &names, firstComponent(p));
                continue;
            }

            if (std.mem.eql(u8, p, path)) {
                exists = true;
                if (entryIsFile(entry)) is_file = true;
                continue;
            }
            if (p.len > path.len and std.mem.startsWith(u8, p, path) and p[path.len] == '/') {
                exists = true;
                if (p.len > path.len + 1) {
                    try appendChild(alloc, &names, firstComponent(p[path.len + 1 ..]));
                }
                continue;
            }
        }

        if (is_file) return error.NotADirectory;
        if (!exists) return error.PathNotFound;

        // Entries arrive in ascending path order but descendants of a child
        // name can sort after a sibling that extends the name (e.g. "a/x"
        // after "a.txt"), so sort before deduplicating.
        std.mem.sort([]const u8, names.items, {}, lessString);
        var n: usize = 0;
        for (names.items) |name| {
            if (n > 0 and std.mem.eql(u8, names.items[n - 1], name)) continue;
            names.items[n] = name;
            n += 1;
        }
        names.shrinkRetainingCapacity(n);

        return .{ .ok = try exec_root.task_marshaller.makeAnyValue([][]const u8, io, jc.store.wo(), names.items) };
    }

    /// execEmptyDir takes a Unit-shaped task and returns a wantfs.Segment with no
    /// entries.
    pub fn execEmptyDir(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: EmptyDirTask) !sys.Result {
        _ = task;
        const io = jc.io;
        var w = wantfs.Writer.init(alloc, jc.store.wo());
        defer w.deinit();
        const seg = try w.flush(io);
        return .{ .ok = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, io, jc.store.wo(), seg) };
    }

    /// execFilterPaths keeps only the entries of `task.root` whose path the
    /// PathSet `task.paths` contains, producing a fresh Segment. Entry paths
    /// are unchanged (the tree is filtered, not re-rooted), and extent blobs
    /// are content-addressed and shared by reference, so nothing is re-read or
    /// re-posted.
    pub fn execFilterPaths(jc: *sys.JobCtx, alloc: std.mem.Allocator, task: FilterPathsTask) !sys.Result {
        const io = jc.io;
        var it = try wantfs.Iter.init(io, alloc, jc.store.ro(), task.root, .{});
        defer it.deinit();
        var w = wantfs.Writer.init(alloc, jc.store.wo());
        defer w.deinit();

        while (try it.next(io)) |entry| {
            if (!task.paths.contains(entry.key.path)) continue;
            try w.push(io, entry);
        }

        const seg = try w.flush(io);
        return .{ .ok = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, io, jc.store.wo(), seg) };
    }
};

/// fileDir returns the directory component of `path` (everything up to the
/// last slash), or "" when the path has none.
fn fileDir(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[0..i] else "";
}

/// planningFailure marshals a planning compile failure into a Failure
/// AnyValue whose message carries the diagnostics rendered against the
/// file's source, as `<path>:<line>:<col>: <msg>` lines.
fn planningFailure(jc: *sys.JobCtx, alloc: std.mem.Allocator, err: anyerror, path: []const u8, src: []const u8, diags: *spore.Diagnostics) !myc.AnyValue {
    const io = jc.io;
    const wo = jc.store.wo();
    var msg: std.Io.Writer.Allocating = .init(alloc);
    defer msg.deinit();
    var wrote = false;
    for (diags.items.items) |d| {
        if (wrote) try msg.writer.writeByte('\n');
        wrote = true;
        const pos = lineCol(src, d.beg);
        try msg.writer.print("{s}:{d}:{d}: {s}", .{ path, pos.line, pos.col, d.msg });
    }
    if (!wrote) {
        try msg.writer.print("{s}: {s}", .{ path, @errorName(err) });
    }
    const message = try msg.toOwnedSlice();
    defer alloc.free(message);
    const f = exec_root.Failure{
        .code = try zigcelium.marshal([]const u8, io, wo, @errorName(err)),
        .message = try zigcelium.marshal([]const u8, io, wo, message),
        .trace = try zigcelium.marshal([]const u8, io, wo, ""),
    };
    return try exec_root.task_marshaller.makeAnyValue(exec_root.Failure, io, wo, f);
}

/// lineCol converts a byte offset into a 1-based line/column pair.
fn lineCol(src: []const u8, offset: u32) struct { line: usize, col: usize } {
    var line: usize = 1;
    var col: usize = 1;
    for (src, 0..) |c, i| {
        if (i >= offset) break;
        if (c == '\n') {
            line += 1;
            col = 1;
        } else {
            col += 1;
        }
    }
    return .{ .line = line, .col = col };
}

/// evalPlanningFile evaluates one .want/.wants file against the shape `T`
/// (UnitFile or MultiFile). The file compiles as a spore Body: import
/// bindings and type defs lower compile-time, and its exports name T's
/// fields. A planning file is an ordinary member of the module source, so its
/// unqualified imports resolve against `task.srcfs`; stdlib packages are named
/// explicitly (`want:build`, `core:ns`). The result's blobs are synced into the
/// job store (evalScriptD's dst), so the do Procs outlive the evaluation.
fn evalPlanningFile(comptime T: type, jc: *sys.JobCtx, alloc: std.mem.Allocator, task: PlanTask, path: []const u8, src: []const u8, diags: *spore.Diagnostics) !T {
    _ = path;
    const io = jc.io;

    // The module source is unnamed, so module-relative imports work. The want
    // stdlib is namespaced under "want:"; the spore stdlib is appended under
    // "core:" by the Builder.
    var mod_wf = spore.WantFSSource.init(jc.store.ro(), task.srcfs);
    var want_wf = spore.WantFSSource.init(jc.store.ro(), task.stdlib);
    var want_src = want_wf.source();
    want_src.prefix = "want:";
    const srcs = [_]spore.Source{ mod_wf.source(), want_src };

    var builder = try spore.Builder.init(alloc, srcs[0..]);
    defer builder.deinit();
    return try builder.evalScriptD(T, diags, io, alloc, jc.store.wo(), src);
}

/// PlannedSpecs is the result of normalizing one spec list: either the
/// normalized specs, or a Failure AnyValue describing the rejected spec.
const PlannedSpecs = union(enum) {
    specs: []PathSpec,
    fail: myc.AnyValue,
};

/// plannedSpecs normalizes one target's wire spec list (see normalizeSpec),
/// reporting a rejected spec as a Failure value.
fn plannedSpecs(jc: *sys.JobCtx, alloc: std.mem.Allocator, path: []const u8, specs: []const PathSpec, dir: []const u8, input_frame: bool) !PlannedSpecs {
    const out = try alloc.alloc(PathSpec, specs.len);
    for (specs, 0..) |spec, i| {
        out[i] = normalizeSpec(alloc, spec, dir, input_frame) catch |err| switch (err) {
            error.AbsolutePath, error.EmptyPath, error.DotDotPath => {
                return .{ .fail = try specFailure(jc, alloc, path, spec, err, input_frame) };
            },
            else => return err,
        };
    }
    return .{ .specs = out };
}

/// normalizeSpec resolves one spec against its frame. Inputs are
/// module-root-relative: a leading ./ makes the path relative to the
/// planning file, so it joins the file's directory (DESIGN). Outputs live
/// in the target's result frame (the planning file's directory), so a
/// leading ./ is redundant and simply stripped. Absolute paths are rejected
/// in both frames (DESIGN: paths may not start with a /), as are empty
/// paths, bare ".", and any path containing a ".." segment (a ".." input
/// could escape the module root; a ".." output would write outside the
/// planning file's directory, which DESIGN forbids).
fn normalizeSpec(alloc: std.mem.Allocator, spec: PathSpec, dir: []const u8, input_frame: bool) !PathSpec {
    const p = specPath(spec);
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

/// specPath returns the string a spec carries.
fn specPath(spec: PathSpec) []const u8 {
    return switch (spec) {
        .unit => |p| p,
        .prefix => |p| p,
        .suffix => |p| p,
    };
}

/// taggedSpec rebuilds spec with the same case around the string `p`.
fn taggedSpec(spec: PathSpec, p: []const u8) PathSpec {
    return switch (spec) {
        .unit => .{ .unit = p },
        .prefix => .{ .prefix = p },
        .suffix => .{ .suffix = p },
    };
}

/// unitOutputName derives a unit-wantfile's output name from the file path:
/// the filename minus the .want extension (DESIGN: hello.txt.want produces
/// hello.txt), relative to the file's directory. Null when the derived name
/// would be empty.
fn unitOutputName(path: []const u8) ?[]const u8 {
    const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
    if (!std.mem.endsWith(u8, name, WANT_EXT)) return null;
    const out = name[0 .. name.len - WANT_EXT.len];
    if (out.len == 0) return null;
    return out;
}

/// specFailure marshals a plan-stage spec rejection into a Failure AnyValue
/// whose message names the planning file and the offending spec.
fn specFailure(jc: *sys.JobCtx, alloc: std.mem.Allocator, path: []const u8, spec: PathSpec, err: anyerror, input_frame: bool) !myc.AnyValue {
    const io = jc.io;
    const wo = jc.store.wo();
    const reason: []const u8 = switch (err) {
        error.AbsolutePath => "may not start with '/' (paths are module-root relative, or ./-relative to the planning file)",
        error.EmptyPath => "must not be empty",
        error.DotDotPath => "may not contain '..'",
        else => @errorName(err),
    };
    const message = try std.fmt.allocPrint(alloc, "{s}: {s} \"{s}\" {s}", .{ path, if (input_frame) "input path" else "output path", specPath(spec), reason });
    defer alloc.free(message);
    const f = exec_root.Failure{
        .code = try zigcelium.marshal([]const u8, io, wo, @errorName(err)),
        .message = try zigcelium.marshal([]const u8, io, wo, message),
        .trace = try zigcelium.marshal([]const u8, io, wo, ""),
    };
    return try exec_root.task_marshaller.makeAnyValue(exec_root.Failure, io, wo, f);
}

/// entryIsFile reports whether an entry at a queried path is a non-directory.
/// A regular file is recorded as an info entry with file type bits (or none,
/// tar-style) followed by extents; a directory is an info entry with
/// directory type bits or a tar-style trailing slash.
fn entryIsFile(entry: wantfs.Entry) bool {
    return switch (entry.value) {
        .extent => true,
        .info => |info| blk: {
            const type_bits = info.mode & 0o170000;
            if (type_bits == 0o040000) break :blk false;
            if (type_bits == 0 and std.mem.endsWith(u8, entry.key.path, "/")) break :blk false;
            break :blk true;
        },
    };
}

/// firstComponent returns the first path component of `p`, excluding the '/'
/// separator and any suffix.
fn firstComponent(p: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, p, '/')) |i| return p[0..i];
    return p;
}

/// appendChild duplicates `name` into `alloc` and appends it to `names`.
fn appendChild(alloc: std.mem.Allocator, names: *std.array_list.Managed([]const u8), name: []const u8) !void {
    if (name.len == 0) return;
    try names.append(try alloc.dupe(u8, name));
}

fn lessString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("want_test.zig");
}
