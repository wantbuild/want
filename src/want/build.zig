const std = @import("std");
const sys = @import("sys");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const spore = @import("spore");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const pathset = @import("pathset.zig");

pub const MODULE_CONFIG_PATH = "WANT";
pub const WANT_EXT = ".want";
pub const WANTS_EXT = ".wants";

/// ModuleConfig is the parsed form of a module's root WANT file.
pub const ModuleConfig = struct {
    /// vcs is the version-control system the module is tracked with. It is
    /// currently informational; path filtering is configured separately by the
    /// root `.wantignore` file.
    vcs: []const u8,

    /// parse compiles `data` as a single-file spore script and evaluates its
    /// last expression into a ModuleConfig. The script's final table is
    /// name-keyed — e.g. `{.vcs = "git"}` — because ModuleConfig marshals as
    /// an annotated Distinct Struct. The result's blobs are synced into `dst`,
    /// so they outlive the private evaluation store. When `diags` is set,
    /// compile diagnostics are recorded into it (caller-owned) so an invalid
    /// config can be reported with the reason; parse returns
    /// error.CompileFailed in that case.
    pub fn parse(io: std.Io, alloc: std.mem.Allocator, dst: stores.WO, data: []const u8, diags: ?*spore.Diagnostics) !ModuleConfig {
        var builder = try spore.Builder.init(alloc, &.{});
        defer builder.deinit();
        return builder.evalScriptD(ModuleConfig, diags, io, alloc, dst, data);
    }

    /// deinit frees memory allocated during parse.
    pub fn deinit(self: *ModuleConfig, alloc: std.mem.Allocator) void {
        alloc.free(self.vcs);
    }
};

/// Module is a thing to build all at once.
pub const Module = struct {
    /// srcfs is the raw build input.
    srcfs: wantfs.Segment,
    /// cfgfs is a filtered version of the filesystem, which only contains the
    /// .want/.wants files relevant for planning.
    cfgfs: wantfs.Segment,
    /// plansrc is the subset of srcfs that the plan can actually reach: the
    /// module's spore package sources (`.sp` files). It is the source the
    /// want.plan op reads for a planning file's unqualified imports, and it
    /// keys that op's cache. Only `.sp` paths are importable (WantFSSource
    /// rejects everything else), so excluding the rest cannot change a plan —
    /// but it does stop an unrelated edit (a .zig source, a doc, a build
    /// script) from invalidating a cached plan.
    plansrc: wantfs.Segment,
    /// modcfg is the ModuleConfig, parsed from the src.
    modcfg: ModuleConfig,

    /// load parses the module config (MODULE_CONFIG_PATH at the root of
    /// `seg`) and filters the tree down to the planning files. A missing WANT
    /// file is error.NotAModule; a WANT file which does not parse as a
    /// ModuleConfig is error.InvalidModuleConfig (with the compile
    /// diagnostics recorded into `diags` when it is set).
    pub fn load(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, seg: wantfs.Segment, diags: ?*spore.Diagnostics) !Module {
        const file_data = wantfs.readFileAlloc(io, alloc, s.ro(), seg, MODULE_CONFIG_PATH) catch |err| switch (err) {
            error.FileNotFound, error.MissingInfoEntry => return error.NotAModule,
            else => return err,
        };
        defer alloc.free(file_data);

        var modcfg = ModuleConfig.parse(io, alloc, s.wo(), file_data, diags) catch |err| switch (err) {
            error.CompileFailed => return error.InvalidModuleConfig,
            else => return err,
        };
        errdefer modcfg.deinit(alloc);

        const cfgfs = try filterCfgFS(io, alloc, s, seg);
        const plansrc = try filterPlanFS(io, alloc, s, seg);
        return .{ .modcfg = modcfg, .srcfs = seg, .cfgfs = cfgfs, .plansrc = plansrc };
    }

    /// cfgFSPred selects the entries which participate in planning: every
    /// .want/.wants file, including its extents (which share the file's path).
    fn cfgFSPred(ent: wantfs.Entry) bool {
        const path = ent.key.path;
        return std.mem.endsWith(u8, path, WANT_EXT) or std.mem.endsWith(u8, path, WANTS_EXT);
    }

    /// filterCfgFS builds a fresh wantfs tree in `s` containing only the
    /// .want/.wants planning files. Each selected entry is pushed into a
    /// Writer in iteration (key) order; the file itself (its info entry) is
    /// logged as it is found, and the finished Segment is summarized. Extent
    /// blobs are content-addressed and shared by reference, so nothing is
    /// re-read or re-posted.
    fn filterCfgFS(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, seg: wantfs.Segment) !wantfs.Segment {
        var it = try wantfs.Iter.init(io, alloc, s.ro(), seg, .{});
        defer it.deinit();
        var w = wantfs.Writer.init(alloc, s.wo());
        defer w.deinit();

        var file_count: u32 = 0;
        while (try it.next(io)) |entry| {
            if (!cfgFSPred(entry)) continue;
            // The info entry is the file itself; extents share its path.
            if (entry.key.end_at == 0) {
                std.log.info("planning file: {s}", .{entry.key.path});
                file_count += 1;
            }
            try w.push(io, entry);
        }

        const cfgfs = try w.flush(io);
        std.log.info("planning tree: {d} file(s), {d} entries", .{ file_count, cfgfs.idx.item_count });
        return cfgfs;
    }

    /// planSrcPred selects the entries the plan can import: spore package
    /// sources, the only paths a planning file's imports resolve to
    /// (WantFSSource.load/isFile reject anything not ending in .sp). Extents
    /// share their file's path, so the suffix test covers them too.
    fn planSrcPred(ent: wantfs.Entry) bool {
        return std.mem.endsWith(u8, ent.key.path, ".sp");
    }

    /// filterPlanFS builds a fresh wantfs tree in `s` containing only the
    /// module's .sp sources (see plansrc). Extent blobs are content-addressed
    /// and shared by reference, so nothing is re-read or re-posted.
    fn filterPlanFS(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, seg: wantfs.Segment) !wantfs.Segment {
        const plansrc = try wantfs.filter(io, alloc, s, seg, &planSrcPred);
        std.log.info("plan source: {d} entries", .{plansrc.idx.item_count});
        return plansrc;
    }
};

/// Target is something we are trying to build.
pub const Target = struct {
    /// input is the set of module-root-relative paths the target's do proc
    /// depends on, implicitly excluding the current file's output paths
    /// (DESIGN). The list as a whole is implicitly OR'd: the target reads
    /// any path one of its specs contains.
    input: []const pathset.PathSet,
    /// output is the set of paths the build may write to, interpreted in
    /// the frame of `root` — the planning file's directory, which is also
    /// where the do proc's returned FS is re-rooted. For a unit file this
    /// is the single derived path (the filename minus .want); for a .wants
    /// file it is the declared `.output` list.
    output: []const pathset.PathSet,
    /// src is the planning file the target came from (its provenance).
    src: []const u8,
    /// root is the planning file's directory ("" at the module root).
    root: []const u8,
    /// unit marks a target from a unit-wantfile (`.want`): its output is
    /// the single derived path and its entire result FS shifts into place
    /// beneath it — no output filtering. A multi target (from `.targets`)
    /// filters its result through its declared outputs instead.
    unit: u1,
    /// do is the proc called to produce the build (DESIGN Target.do:
    /// `(#Proc build.Ctx build.FS)`): it produces a layer rooted at `root`,
    /// containing only paths in the target's outputs.
    do: sys.exec.want_exec.Work,
};

/// RootJob describes a root job spawned by a build: its identity, the job
/// itself, the planning file it came from (a literal for the plan op), and the
/// plan target it computes (null for the plan job). `src` and `target` are
/// borrowed from the plan, which must outlive any use of them.
pub const RootJob = struct {
    id: sys.FQJobID,
    job: *sys.Job,
    src: []const u8,
    target: ?*const Target = null,
};

/// JobSink observes root jobs as they are spawned, before they are awaited, so
/// a caller (the CLI's tty renderer) can watch a build live. `add` runs on the
/// spawning thread and must not block for long; it is called once per root
/// job, in spawn order.
pub const JobSink = struct {
    ctx: ?*anyopaque = null,
    add: *const fn (ctx: ?*anyopaque, job: RootJob) void = noop,

    fn noop(ctx: ?*anyopaque, job: RootJob) void {
        _ = ctx;
        _ = job;
    }
};

/// Plan is the set of targets that need to be built
pub const Plan = struct {
    targets: []const Target,

    /// query finds the first index of a Target that intersects with q.
    /// query can be called repeatedly, incrementing start_at = idx + 1
    /// start_at should be 0 initially to scan the whole list.
    pub fn query(p: Plan, q: pathset.PathSet, start_at: u32) ?u32 {
        if (start_at >= p.targets.len) return null;
        for (p.targets, 0..) |target, idx| {
            for (target.input) |n| {
                if (n.intersects(q)) return idx;
            }
        }
        return null;
    }

    /// deinit frees the Plan's memory: every target's input and output
    /// PathSets, their slices, the src/root strings, and the targets slice
    /// itself. (Targets' do Proc values own no allocations.)
    pub fn deinit(self: *Plan, alloc: std.mem.Allocator) void {
        for (self.targets) |*t| {
            for (t.input) |*n| @constCast(n).destroy(alloc);
            alloc.free(t.input);
            for (t.output) |*n| @constCast(n).destroy(alloc);
            alloc.free(t.output);
            alloc.free(t.src);
            alloc.free(t.root);
        }
        alloc.free(self.targets);
    }
};

/// dupSpecs converts a wire PathSpec list into PathSets (a unit/prefix/
/// suffix spec each). The result is owned by `alloc`.
fn dupSpecs(alloc: std.mem.Allocator, specs: []const sys.exec.want_exec.PathSpec) ![]pathset.PathSet {
    const sets = try alloc.alloc(pathset.PathSet, specs.len);
    var done: usize = 0;
    errdefer {
        for (sets[0..done]) |*n| n.destroy(alloc);
        alloc.free(sets);
    }
    for (specs, 0..) |spec, j| {
        sets[j] = switch (spec) {
            .unit => |p| .{ .unit = try alloc.dupe(u8, p) },
            .prefix => |p| .{ .prefix = try alloc.dupe(u8, p) },
            .suffix => |p| .{ .suffix = try alloc.dupe(u8, p) },
        };
        done = j + 1;
    }
    return sets;
}

/// planFromWire converts the wire Plan returned by the want.plan op
/// (sys.exec.want_exec.Plan) into a Plan: each target's input and output
/// specs become PathSets and its src, root, and do Proc are carried over
/// as-is. The result is owned by `alloc`; free it with Plan.deinit.
pub fn planFromWire(alloc: std.mem.Allocator, wire: sys.exec.want_exec.Plan) !Plan {
    const targets = try alloc.alloc(Target, wire.targets.len);
    var done: usize = 0;
    errdefer {
        for (targets[0..done]) |*t| {
            for (t.input) |*n| @constCast(n).destroy(alloc);
            alloc.free(t.input);
            for (t.output) |*n| @constCast(n).destroy(alloc);
            alloc.free(t.output);
            alloc.free(t.src);
            alloc.free(t.root);
        }
        alloc.free(targets);
    }
    for (wire.targets, 0..) |wt, i| {
        targets[i] = .{
            .input = try dupSpecs(alloc, wt.input),
            .output = try dupSpecs(alloc, wt.output),
            .src = try alloc.dupe(u8, wt.src),
            .root = try alloc.dupe(u8, wt.root),
            .unit = wt.unit,
            .do = wt.do,
        };
        done = i + 1;
    }
    return .{ .targets = targets };
}

/// renderDiags renders compile diagnostics against the config source they
/// refer to, as `WANT:<line>:<col>: <msg>` lines. The result is owned by
/// `alloc`; an empty diagnostics set renders to an empty slice.
pub fn renderDiags(alloc: std.mem.Allocator, src: []const u8, diags: *const spore.Diagnostics) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    for (diags.items.items) |d| {
        if (buf.items.len > 0) try buf.append(alloc, '\n');
        const pos = lineCol(src, d.beg);
        const text = try std.fmt.allocPrint(alloc, "WANT:{d}:{d}: {s}", .{ pos.line, pos.col, d.msg });
        defer alloc.free(text);
        try buf.appendSlice(alloc, text);
    }
    return buf.toOwnedSlice(alloc);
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

/// plan derives and validates the build Plan for `mod` (DESIGN steps 2-3):
/// planUnvalidated runs the want.plan op over the module's planning files,
/// then validatePlan checks the result against the source tree and across
/// targets. Violations are logged and fail the build with error.InvalidPlan;
/// a failed plan op fails with error.PlanFailed (its Failure value is logged
/// first). `s` is the store the module's cfgfs/srcfs blobs live in (the
/// snapshot store); `stdlib` is the embedded want stdlib tree, which the
/// planning files import from.
pub fn plan(jsys: *sys.System, s: stores.RW, mod: Module, stdlib: wantfs.Segment) !Plan {
    const alloc = jsys.alloc;
    var planned = try planUnvalidated(jsys, s, mod, stdlib);
    errdefer planned.deinit(alloc);
    if (try validatePlan(jsys.io, alloc, s.ro(), mod, planned)) |issues| {
        defer alloc.free(issues);
        std.log.err("{s}", .{issues});
        return error.InvalidPlan;
    }
    return planned;
}

/// planUnvalidated derives the build Plan for `mod` (DESIGN step 2): the
/// want.plan op evaluates the module's planning files (`mod.cfgfs`) into a
/// wire Plan, each target carrying its provenance (the planning file), its
/// module-root-relative inputs, and its outputs in the frame of the
/// planning file's directory. The op reads a planning file's unqualified
/// imports from `mod.plansrc` (the importable `.sp` subset), so its task
/// cache — and therefore the plan — survives edits to files the plan cannot
/// reach. The wire Plan is converted with planFromWire and returned
/// unvalidated; `plan` wraps this with validation (DESIGN step 3).
pub fn planUnvalidated(jsys: *sys.System, s: stores.RW, mod: Module, stdlib: wantfs.Segment) !Plan {
    return planUnvalidatedSink(jsys, s, mod, stdlib, .{});
}

/// planUnvalidatedSink is planUnvalidated, additionally reporting the spawned
/// plan root job to `sink` before awaiting it, so callers tracking a build's
/// jobs can observe the plan phase as it runs. Without the sink it is exactly
/// planUnvalidated.
pub fn planUnvalidatedSink(jsys: *sys.System, s: stores.RW, mod: Module, stdlib: wantfs.Segment, sink: JobSink) !Plan {
    const io = jsys.io;
    const alloc = jsys.alloc;

    // The plan is keyed on the planning files and only the importable module
    // sources (plansrc), not the whole tree, so edits a planning file cannot
    // reach leave the cached plan (and its target list and do Procs) intact.
    const task = sys.exec.want_exec.PlanTask{ .cfgfs = mod.cfgfs, .srcfs = mod.plansrc, .stdlib = stdlib };
    const op_name = try zigcelium.marshal([]const u8, io, s.wo(), sys.exec.want_exec.OP_PLAN);
    const input = try sys.exec.task_marshaller.makeAnyValue(sys.exec.want_exec.PlanTask, io, s.wo(), task);
    const spawned = try jsys.spawn(s.ro(), .{ .op_name = op_name, .input = input }, try sys.systemLimit());
    std.log.info("spawned want.plan job {s}", .{spawned[0].toString()});
    sink.add(sink.ctx, .{ .id = spawned[0], .job = spawned[1], .src = "want.plan" });

    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |val| val,
        .err => |val| {
            // Surface the op's Failure (a compile error, a rejected spec,
            // ...) before failing the build.
            const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
            if (sys.exec.task_marshaller.unwrapAnyValue(PlainFailure, io, alloc, jsys.fsstore.rw().ro(), val)) |f| {
                defer alloc.free(f.code);
                defer alloc.free(f.message);
                defer alloc.free(f.trace);
                std.log.err("want.plan failed: {s}: {s}", .{ f.code, f.message });
            } else |_| {}
            return error.PlanFailed;
        },
    };

    // The wire Plan's blobs live in the job's (system) store; its spec
    // strings are then converted into the rich PathSet form.
    var wire = try sys.exec.task_marshaller.unwrapAnyValue(
        sys.exec.want_exec.Plan,
        io,
        alloc,
        jsys.fsstore.rw().ro(),
        got,
    );
    defer wire.deinit(alloc);

    return planFromWire(alloc, wire);
}

/// validatePlan checks the planned targets against each other and the
/// module's source tree (DESIGN step 3): every unit output path must not
/// already exist in the source tree, and no two targets may claim
/// overlapping outputs. Returns null when the plan is valid; otherwise a
/// newline-separated list of the violations (owned by `alloc`). No logging
/// happens here; `plan` logs the violations and fails the build.
pub fn validatePlan(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, mod: Module, p: Plan) !?[]u8 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    var wrote = false;

    // A unit output must not already exist in the source tree (DESIGN).
    // Source paths are collected once and membership-checked per output.
    var src_paths = try collectPaths(io, alloc, ro, mod.srcfs);
    defer {
        var kit = src_paths.keyIterator();
        while (kit.next()) |k| alloc.free(k.*);
        src_paths.deinit();
    }
    for (p.targets) |t| {
        for (t.output) |o| switch (o) {
            .unit => |out| {
                const full = try joinPath(alloc, t.root, out);
                defer alloc.free(full);
                if (src_paths.contains(full)) {
                    if (wrote) try buf.writer.writeByte('\n');
                    try buf.writer.print("plan: {s}: output '{s}' already exists in the source tree", .{ t.src, full });
                    wrote = true;
                }
            },
            .prefix, .suffix, .empty => {},
        };
    }

    // No two targets may claim overlapping outputs: the build's results
    // would otherwise depend on the order they are merged in.
    for (p.targets, 0..) |ta, i| {
        for (p.targets[i + 1 ..]) |tb| {
            for (ta.output) |oa| {
                for (tb.output) |ob| {
                    if (try outputsCollide(alloc, ta.root, oa, tb.root, ob)) {
                        const da = try describeSpec(alloc, ta.root, oa);
                        defer alloc.free(da);
                        const db = try describeSpec(alloc, tb.root, ob);
                        defer alloc.free(db);
                        if (wrote) try buf.writer.writeByte('\n');
                        try buf.writer.print("plan: {s} ({s}) and {s} ({s}) claim overlapping outputs", .{ ta.src, da, tb.src, db });
                        wrote = true;
                    }
                }
            }
        }
    }

    const issues = try buf.toOwnedSlice();
    if (issues.len == 0) {
        alloc.free(issues);
        return null;
    }
    return issues;
}

/// collectPaths indexes every file path in `root` into a set. The result is
/// owned by `alloc`: free each key and then deinit (the iterator reuses its
/// path buffer across entries, so keys are duped).
fn collectPaths(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, root: wantfs.Segment) !std.StringHashMap(void) {
    var map = std.StringHashMap(void).init(alloc);
    errdefer {
        var kit = map.keyIterator();
        while (kit.next()) |k| alloc.free(k.*);
        map.deinit();
    }

    var it = try wantfs.Iter.init(io, alloc, ro, root, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        // The info entry is the file itself; extents share its path.
        if (entry.key.end_at != 0) continue;
        const owned = try alloc.dupe(u8, entry.key.path);
        try map.put(owned, {});
    }
    return map;
}

/// SpecKind classifies an output spec for the collision check: unit and
/// prefix specs resolve to a module-frame path (by joining their target's
/// root); a suffix spec matches any depth under its root and does not
/// resolve to a single path.
const SpecKind = enum { unit, prefix, suffix };

fn specKind(spec: pathset.PathSet) SpecKind {
    return switch (spec) {
        .unit => .unit,
        .prefix => .prefix,
        .suffix => .suffix,
        .empty => .suffix,
    };
}

/// specStr returns the string a spec carries (an empty spec reads as "").
fn specStr(spec: pathset.PathSet) []const u8 {
    return switch (spec) {
        .unit, .prefix, .suffix => |p| p,
        .empty => "",
    };
}

/// joinPath joins a target's root with a frame-relative path: "a/b" ++
/// "c.txt" is "a/b/c.txt"; an empty root is the module root, so the path is
/// unchanged. The result is owned by `alloc`.
fn joinPath(alloc: std.mem.Allocator, root: []const u8, p: []const u8) ![]u8 {
    if (root.len == 0) return alloc.dupe(u8, p);
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, p });
}

/// related reports whether `path` is `dir` itself or lies beneath it,
/// respecting path boundaries ("a/bc" is not under "a/b").
fn related(path: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, path, dir)) return true;
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

/// resolveSpec resolves a unit/prefix output spec to its module-frame path
/// (its target's root joined with the spec); a suffix spec matches any
/// depth under its root and resolves to null. The result is owned by
/// `alloc`.
fn resolveSpec(alloc: std.mem.Allocator, root: []const u8, spec: pathset.PathSet) !?[]u8 {
    return switch (specKind(spec)) {
        .unit, .prefix => try joinPath(alloc, root, specStr(spec)),
        .suffix => null,
    };
}

/// unitUnderSuffix reports whether the module-frame file `full` lies in a
/// suffix spec's extent: beneath the spec's root, with a frame-relative
/// path ending in the suffix.
fn unitUnderSuffix(root: []const u8, suffix: []const u8, full: []const u8) bool {
    if (!related(full, root)) return false;
    // Strip the root (and its separator) to get the frame-relative path.
    const rel = if (full.len > root.len) full[root.len + 1 ..] else "";
    return std.mem.endsWith(u8, rel, suffix);
}

/// outputsCollide conservatively reports whether two targets' output specs
/// could produce the same module-frame path. The unit/prefix checks mirror
/// PathSet's contains/intersects semantics on the joined paths; suffix
/// extents are checked by root relatedness (a suffix matches any depth
/// under its root, so related roots with compatible suffixes overlap).
/// A conservative yes may over-approximate a disjoint pair; a no is exact.
fn outputsCollide(alloc: std.mem.Allocator, root_a: []const u8, oa: pathset.PathSet, root_b: []const u8, ob: pathset.PathSet) !bool {
    const ra = try resolveSpec(alloc, root_a, oa);
    defer if (ra) |r| alloc.free(r);
    const rb = try resolveSpec(alloc, root_b, ob);
    defer if (rb) |r| alloc.free(r);
    const sa = specStr(oa);
    const sb = specStr(ob);
    return switch (specKind(oa)) {
        .unit => switch (specKind(ob)) {
            .unit => std.mem.eql(u8, ra.?, rb.?),
            .prefix => std.mem.startsWith(u8, ra.?, rb.?),
            .suffix => unitUnderSuffix(root_b, sb, ra.?),
        },
        .prefix => switch (specKind(ob)) {
            .unit => std.mem.startsWith(u8, rb.?, ra.?),
            .prefix => std.mem.startsWith(u8, ra.?, rb.?) or std.mem.startsWith(u8, rb.?, ra.?),
            .suffix => related(ra.?, root_b),
        },
        .suffix => switch (specKind(ob)) {
            .unit => unitUnderSuffix(root_a, sa, rb.?),
            .prefix => related(rb.?, root_a),
            .suffix => (related(root_a, root_b) or related(root_b, root_a)) and
                (std.mem.endsWith(u8, sa, sb) or std.mem.endsWith(u8, sb, sa)),
        },
    };
}

/// describeSpec renders one output spec for logging, framed by its target's
/// root: e.g. `build/unit "app"` or `a/b/suffix ".pb.go"`. The result is
/// owned by `alloc`.
fn describeSpec(alloc: std.mem.Allocator, root: []const u8, spec: pathset.PathSet) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    if (root.len > 0) try buf.writer.print("{s}/", .{root});
    switch (spec) {
        .unit => |p| try buf.writer.print("unit \"{s}\"", .{p}),
        .prefix => |p| try buf.writer.print("prefix \"{s}\"", .{p}),
        .suffix => |p| try buf.writer.print("suffix \"{s}\"", .{p}),
        .empty => try buf.writer.writeAll("empty"),
    }
    return buf.toOwnedSlice();
}

/// describeSpecs renders a spec list for logging: `none`, or
/// comma-separated `unit "x"` / `prefix "x"` / `suffix "x"` entries. The
/// result is owned by `alloc`.
fn describeSpecs(alloc: std.mem.Allocator, specs: []const pathset.PathSet) ![]u8 {
    if (specs.len == 0) return alloc.dupe(u8, "none");
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    for (specs, 0..) |spec, i| {
        if (i > 0) try buf.writer.writeAll(", ");
        switch (spec) {
            .unit => |p| try buf.writer.print("unit \"{s}\"", .{p}),
            .prefix => |p| try buf.writer.print("prefix \"{s}\"", .{p}),
            .suffix => |p| try buf.writer.print("suffix \"{s}\"", .{p}),
            .empty => try buf.writer.writeAll("empty"),
        }
    }
    return buf.toOwnedSlice();
}

/// filterInputTree builds the tree of `srcfs` files the target may read: every
/// file whose path one of the target's input specs contains, minus the paths
/// the target's own outputs claim (DESIGN: a target's inputs implicitly
/// exclude its output paths). Extent entries follow their file's info entry.
/// The result is built in `s` (the store srcfs lives in).
pub fn filterInputTree(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, srcfs: wantfs.Segment, t: Target) !wantfs.Segment {
    var it = try wantfs.Iter.init(io, alloc, s.ro(), srcfs, .{});
    defer it.deinit();
    var w = wantfs.Writer.init(alloc, s.wo());
    defer w.deinit();
    while (try it.next(io)) |entry| {
        if (!inputContains(t, entry.key.path)) continue;
        if (try outputContains(alloc, t, entry.key.path)) continue;
        try w.push(io, entry);
    }
    return w.flush(io);
}

/// inputContains reports whether any of the target's input specs contains
/// `path` (module-root-relative; the spec list is implicitly OR'd).
fn inputContains(t: Target, path: []const u8) bool {
    for (t.input) |spec| {
        if (spec.contains(path)) return true;
    }
    return false;
}

/// outputContains reports whether `path` lies in the target's output extent
/// (module frame): unit and prefix specs match from the target's root; a
/// suffix spec matches any depth under its root ending in the suffix.
fn outputContains(alloc: std.mem.Allocator, t: Target, path: []const u8) !bool {
    for (t.output) |o| switch (o) {
        .empty => {},
        .unit => |p| {
            const full = try joinPath(alloc, t.root, p);
            defer alloc.free(full);
            if (std.mem.eql(u8, path, full)) return true;
        },
        .prefix => |p| {
            const full = try joinPath(alloc, t.root, p);
            defer alloc.free(full);
            if (std.mem.startsWith(u8, path, full)) return true;
        },
        .suffix => |suf| {
            if (!related(path, t.root)) continue;
            const rel = if (path.len > t.root.len) path[t.root.len + 1 ..] else "";
            if (std.mem.endsWith(u8, rel, suf)) return true;
        },
    };
    return false;
}

/// BuiltFile is one shaped output file: its final module-frame path, mode,
/// and bytes. Strings and data are allocated from the shaping allocator;
/// free the list with freeBuiltFiles.
pub const BuiltFile = struct {
    path: []const u8,
    mode: u32,
    data: []const u8,
};

/// freeBuiltFiles frees a shaped file list's paths, data, and the slice
/// itself.
pub fn freeBuiltFiles(alloc: std.mem.Allocator, files: []BuiltFile) void {
    for (files) |f| {
        alloc.free(f.path);
        alloc.free(f.data);
    }
    alloc.free(files);
}

/// frameContains reports whether a frame-relative file path is contained by
/// a target output spec (specs are frame-relative; no root join here).
fn frameContains(spec: pathset.PathSet, rel: []const u8) bool {
    return switch (spec) {
        .empty => false,
        .unit => |p| std.mem.eql(u8, p, rel),
        .prefix => |p| std.mem.startsWith(u8, rel, p),
        .suffix => |p| std.mem.endsWith(u8, rel, p),
    };
}

/// shapeResult folds one finished target's produced FS into module-frame
/// output files. A unit target's entire produced FS shifts into place
/// beneath its single derived output path (DESIGN: the returned value from
/// do is rooted at the file's name — a flat single-file FS lands exactly
/// there, a tree becomes the subtree beneath it), so no output filtering
/// happens and no path can be undeclared. A multi target's files are
/// filtered to its declared outputs (in the target's frame — a file
/// written to an undeclared path fails the target); on
/// error.UndeclaredOutput the offending frame-relative path is rendered
/// into `undeclared` (owned by `alloc`). The file list is owned by
/// `alloc`; free it with freeBuiltFiles.
pub fn shapeResult(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, t: Target, produced: wantfs.Segment, undeclared: *?[]u8) ![]BuiltFile {
    if (t.unit == 1 and t.output.len == 1) {
        return shapeUnit(alloc, io, ro, t, produced);
    }
    var files = std.array_list.Managed(BuiltFile).init(alloc);
    errdefer {
        for (files.items) |f| {
            alloc.free(f.path);
            alloc.free(f.data);
        }
        files.deinit();
    }

    var it = try wantfs.Iter.init(io, alloc, ro, produced, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        // The info entry is the file itself; extents share its path.
        if (entry.key.end_at != 0) continue;
        const rel = entry.key.path;
        var kept = false;
        for (t.output) |o| {
            if (frameContains(o, rel)) {
                kept = true;
                break;
            }
        }
        if (!kept) {
            undeclared.* = try alloc.dupe(u8, rel);
            return error.UndeclaredOutput;
        }
        const data = try wantfs.readFileAlloc(io, alloc, ro, produced, rel);
        errdefer alloc.free(data);
        try files.append(.{
            .path = try joinPath(alloc, t.root, rel),
            .mode = switch (entry.value) {
                .info => |i| i.mode,
                else => 0o100644,
            },
            .data = data,
        });
    }
    return files.toOwnedSlice();
}

/// shapeUnit shifts a unit target's entire produced FS under its single
/// derived output path: entry "" (a flat single-file FS) lands exactly at
/// the output path; any other entry lands beneath it. File data is
/// accumulated from the same iteration pass (info entry, then its
/// extents).
fn shapeUnit(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, t: Target, produced: wantfs.Segment) ![]BuiltFile {
    const loc = try joinPath(alloc, t.root, specStr(t.output[0]));
    defer alloc.free(loc);

    var files = std.array_list.Managed(BuiltFile).init(alloc);
    errdefer {
        for (files.items) |f| {
            alloc.free(f.path);
            alloc.free(f.data);
        }
        files.deinit();
    }

    var it = try wantfs.Iter.init(io, alloc, ro, produced, .{});
    defer it.deinit();
    var path: ?[]u8 = null;
    var mode: u32 = 0o100644;
    var data: std.ArrayListUnmanaged(u8) = .empty;
    defer data.deinit(alloc);
    defer if (path) |p| alloc.free(p);

    while (try it.next(io)) |entry| {
        switch (entry.value) {
            .info => |info| {
                // Flush the previous file; its extents have all arrived.
                if (path) |p| {
                    try files.append(.{ .path = p, .mode = mode, .data = try alloc.dupe(u8, data.items) });
                    path = null;
                    data.clearRetainingCapacity();
                }
                // The unit output shifts the FS's root entry to the output
                // path itself; deeper entries land beneath it.
                const rel = entry.key.path;
                path = if (rel.len == 0)
                    try alloc.dupe(u8, loc)
                else
                    try std.fmt.allocPrint(alloc, "{s}/{s}", .{ loc, rel });
                mode = info.mode;
            },
            .extent => |ext| {
                const start = data.items.len;
                try data.resize(alloc, start + ext.len);
                const got = try ro.get(io, ext.ref.cid, data.items[start..]);
                if (got != ext.len) return error.ShortRead;
            },
        }
    }
    if (path) |p| {
        try files.append(.{ .path = p, .mode = mode, .data = try alloc.dupe(u8, data.items) });
        path = null;
    }
    return files.toOwnedSlice();
}

/// logPlan writes one line per target: where the target came from (its
/// planning file), where its build lands (its root and outputs), and what
/// it reads (its input specs) — the full picture of what the build will do
/// before anything runs.
pub fn logPlan(alloc: std.mem.Allocator, p: Plan) !void {
    for (p.targets, 0..) |t, i| {
        const inputs = try describeSpecs(alloc, t.input);
        defer alloc.free(inputs);
        const outputs = try describeSpecs(alloc, t.output);
        defer alloc.free(outputs);
        std.log.info("target[{d}] from {s}: root \"{s}\" writes {s} reads {s}", .{ i, t.src, t.root, outputs, inputs });
    }
}
