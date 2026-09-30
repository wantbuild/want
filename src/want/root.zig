const std = @import("std");
pub const wantfs = @import("wantfs");
const sys = @import("sys");
const stores = @import("stores");
const myc = @import("mycelium");
const spore = @import("spore");
const zigcelium = @import("zigcelium");
const myccanon = @import("myccanon");

const models = @import("models.zig");

const pathset = @import("pathset.zig");
pub const PathSet = pathset.PathSet;

const buildm = @import("build.zig");
pub const Build = buildm.Build;
pub const Output = buildm.Output;
pub const validatePlan = buildm.validatePlan;
pub const shapeResult = buildm.shapeResult;
pub const inputTree = buildm.inputTree;
pub const placeResult = buildm.placeResult;

pub const BuildCtx = models.BuildCtx;
pub const ModuleConfig = models.ModuleConfig;
pub const Target = models.Target;
pub const Work = models.Work;

pub const Planner = @import("planner.zig");
pub const STDLIB = Planner.StdLib;
pub const STDLIB_SOURCE = Planner.stdLibSource;
pub const STDLIB_WANTFS = Planner.wantStdLibRoot;

/// buildTask is the want.build task builder: it matches
/// `pipeline.TaskBuilder` and runs a build for a worktree snapshot.
pub const buildTask = @import("build_task.zig").task;

/// Child is one immediate child of a listed directory: its name and whether it
/// is a directory.
const Child = struct { name: []const u8, is_dir: bool };

/// childOf returns the immediate child of `prefix` that `p` lives under, or
/// null when `p` is not strictly below `prefix`. An empty prefix is the root.
/// `is_dir` is true when `p` continues past the child (it has a directory
/// component), which distinguishes directory children from files.
fn childOf(prefix: []const u8, p: []const u8) ?Child {
    if (prefix.len == 0) {
        const slash = std.mem.indexOfScalar(u8, p, '/') orelse
            return .{ .name = p, .is_dir = false };
        if (slash == 0) return null;
        return .{ .name = p[0..slash], .is_dir = true };
    }
    if (p.len <= prefix.len or !std.mem.startsWith(u8, p, prefix)) return null;
    if (p[prefix.len] != '/') return null;
    const rest = p[prefix.len + 1 ..];
    if (rest.len == 0) return null;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse
        return .{ .name = rest, .is_dir = false };
    if (slash == 0) return null;
    return .{ .name = rest[0..slash], .is_dir = true };
}

/// listOutput writes the immediate children of `path` (module-root-relative)
/// in the build output tree to stdout, one name per line, directories suffixed
/// with "/". An empty path lists the root. The output is read from the store:
/// nothing is materialized on disk.
pub fn listOutput(jsys: *sys.System, out: wantfs.Segment, path: []const u8) !void {
    const io = jsys.io;
    const alloc = jsys.alloc;
    const ro = jsys.fsstore.rw().ro();

    const prefix = std.mem.trim(u8, path, "/");

    var children = std.ArrayList(Child).empty;
    defer {
        for (children.items) |c| alloc.free(c.name);
        children.deinit(alloc);
    }

    var it = try wantfs.Iter.init(io, alloc, ro, out, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        // Only info entries name a path; extents share their file's path.
        if (entry.key.end_at != 0) continue;
        const child = childOf(prefix, entry.key.path) orelse continue;
        const is_dir = child.is_dir or switch (entry.value) {
            .info => |info| (info.mode & 0o170000) == 0o040000,
            .extent => false,
        };
        // The iterator reuses its path buffer, so dupe before the next read.
        const name = try alloc.dupe(u8, child.name);
        var merged = false;
        for (children.items) |*c| {
            if (std.mem.eql(u8, c.name, name)) {
                c.is_dir = c.is_dir or is_dir;
                merged = true;
                break;
            }
        }
        if (merged) alloc.free(name) else try children.append(alloc, .{ .name = name, .is_dir = is_dir });
    }

    std.mem.sort(Child, children.items, {}, struct {
        fn lt(_: void, a: Child, b: Child) bool {
            return wantfs.comparePaths(a.name, b.name) == .lt;
        }
    }.lt);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const w = &stdout_file_writer.interface;
    for (children.items) |c| {
        try w.writeAll(c.name);
        if (c.is_dir) try w.writeByte('/');
        try w.writeByte('\n');
    }
    try w.flush();
}

/// catOutput writes the bytes of the file at `path` (module-root-relative) in
/// the build output tree to stdout. The bytes are read from the store; nothing
/// is materialized on disk.
pub fn catOutput(jsys: *sys.System, out: wantfs.Segment, path: []const u8) !void {
    const io = jsys.io;
    const alloc = jsys.alloc;
    const ro = jsys.fsstore.rw().ro();

    const trimmed = std.mem.trim(u8, path, "/");
    if (trimmed.len == 0) return error.IsDirectory;

    const data = try wantfs.readFileAlloc(io, alloc, ro, out, trimmed);
    defer alloc.free(data);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const w = &stdout_file_writer.interface;
    try w.writeAll(data);
    try w.flush();
}

/// assembleBuildCtx builds the context one target's do proc runs against: the
/// build's job port (`jobs`) and the target's filtered input tree (`input`),
/// so `build.input`/`ctx.input` recovers the view of the source it may read
/// and `ctx.jobs` the capability to spawn build ops. Its shape matches the
/// spore stdlib's build.Ctx (`(#Struct {.jobs = JobCtx .input = FS})`).
///
/// Unlike `want run`'s assembleCtx, a build context deliberately exposes no
/// ambient host resources: no stdin/stdout/stderr, no working-directory port,
/// and no /dev/null port. A build must be hermetic and reproducible, so its
/// context carries content (the input tree) and the job capability only — not
/// handles into the host's streams or filesystem.
fn assembleBuildCtx(bsys: *sys.System, input_tree: wantfs.Segment) !models.BuildCtx {
    const token = try bsys.add_port(.sys);
    return .{
        .jobs = .{ .token = token.token },
        .input = input_tree,
    };
}

/// build runs the plan (DESIGN step 4): every target's input tree is
/// filtered from the module's source, the build context is assembled around
/// it, and the target's do proc runs as an mvm.run job — all targets
/// concurrently, each an opportunity for caching. Finished results are
/// shaped into module-frame output files (an undeclared output path fails
/// its target) and merged into one output tree, which is returned. Any
/// target failure is logged with its Failure value; after all targets
/// finish, any failure yields error.BuildFailed.
pub fn build(jsys: *sys.System, s: stores.RW, mod: buildm.Module, p: buildm.Plan) !wantfs.Segment {
    return buildSink(jsys, s, mod, p, .{});
}

/// buildSink is build, additionally reporting each target's root job to
/// `sink` as it is spawned (before it is awaited), so callers tracking a
/// build's jobs can watch the target phase live.
pub fn buildSink(jsys: *sys.System, s: stores.RW, mod: buildm.Module, p: buildm.Plan, sink: buildm.JobSink) !wantfs.Segment {
    const io = jsys.io;
    const alloc = jsys.alloc;

    const Running = struct { t: buildm.Target, job: *sys.Job };
    var running = std.array_list.Managed(Running).init(alloc);
    defer running.deinit();

    for (p.targets, 0..) |t, i| {
        const input_tree = try buildm.filterInputTree(io, alloc, s, mod.srcfs, t);
        const ctx = try assembleBuildCtx(jsys, input_tree);
        const run_task = sys.Task{
            .op_name = try zigcelium.marshal([]const u8, io, s.wo(), sys.exec.mvm.OP_RUN),
            .input = try sys.exec.task_marshaller.makeAnyValue(sys.exec.mvm.RunTask, io, s.wo(), .{
                .main = try sys.exec.task_marshaller.makeAnyValue(sys.exec.want_exec.Work, io, s.wo(), t.work),
                .env = try sys.exec.task_marshaller.makeAnyValue(sys.exec.want_exec.BuildCtx, io, s.wo(), ctx),
            }),
        };
        const spawned = try jsys.spawn(s.ro(), run_task, try sys.systemLimit());
        sink.add(sink.ctx, .{
            .id = spawned[0],
            .job = spawned[1],
            .src = t.defined_in,
            .target = &p.targets[i],
        });
        try running.append(.{ .t = t, .job = spawned[1] });
        std.log.info("build: spawned job for target from {s}", .{t.defined_in});
    }

    // Await every target (all run concurrently), shape each result into
    // module-frame output files, and collect failures per target.
    var shaped_all = std.array_list.Managed([]buildm.BuiltFile).init(alloc);
    defer {
        for (shaped_all.items) |fs| buildm.freeBuiltFiles(alloc, fs);
        shaped_all.deinit();
    }
    var failures: usize = 0;
    for (running.items) |r| {
        const res = r.job.await() catch |err| {
            // A job-level failure (the op errored rather than returning a
            // Failure result) is this target's failure, not the build's.
            std.log.err("build: {s}: job failed: {s}", .{ r.t.defined_in, @errorName(err) });
            failures += 1;
            continue;
        };
        switch (res) {
            .ok => |ok| {
                const ro = jsys.fsstore.rw().ro();
                const produced = sys.exec.task_marshaller.unwrapAnyValue(wantfs.Segment, io, alloc, ro, ok.value) catch |err| {
                    std.log.err("build: {s}: unreadable result: {s}", .{ r.t.defined_in, @errorName(err) });
                    failures += 1;
                    continue;
                };
                var undeclared: ?[]u8 = null;
                defer if (undeclared) |u| alloc.free(u);
                const shaped = buildm.shapeResult(alloc, io, ro, r.t, produced, &undeclared) catch |err| {
                    if (err == error.UndeclaredOutput) {
                        std.log.err("build: {s}: wrote to undeclared output path '{s}'", .{ r.t.defined_in, undeclared orelse "?" });
                    } else {
                        std.log.err("build: {s}: {s}", .{ r.t.defined_in, @errorName(err) });
                    }
                    failures += 1;
                    continue;
                };
                try shaped_all.append(shaped);
            },
            .err => |val| {
                failures += 1;
                const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
                if (sys.exec.task_marshaller.unwrapAnyValue(PlainFailure, io, alloc, jsys.fsstore.rw().ro(), val)) |f| {
                    defer alloc.free(f.code);
                    defer alloc.free(f.message);
                    defer alloc.free(f.trace);
                    std.log.err("build: {s} failed: {s}: {s}", .{ r.t.defined_in, f.code, f.message });
                } else |_| {
                    std.log.err("build: {s} failed", .{r.t.defined_in});
                }
            },
        }
    }
    if (failures > 0) return error.BuildFailed;

    // Merge the shaped files into one output tree, in path order (the
    // Writer requires strictly increasing paths); two targets landing on
    // the same final path fail the build.
    var total: usize = 0;
    for (shaped_all.items) |fs| total += fs.len;
    var files = try alloc.alloc(buildm.BuiltFile, total);
    defer alloc.free(files);
    var n: usize = 0;
    for (shaped_all.items) |fs| {
        @memcpy(files[n .. n + fs.len], fs);
        n += fs.len;
    }
    std.mem.sort(buildm.BuiltFile, files, {}, struct {
        fn lt(_: void, a: buildm.BuiltFile, b: buildm.BuiltFile) bool {
            return wantfs.comparePaths(a.path, b.path) == .lt;
        }
    }.lt);
    var w = wantfs.Writer.init(alloc, s.wo());
    defer w.deinit();
    for (files, 0..) |f, i| {
        if (i > 0 and std.mem.eql(u8, files[i - 1].path, f.path)) {
            std.log.err("build: two targets produced '{s}'", .{f.path});
            return error.DuplicateOutput;
        }
        try w.putFile(io, f.path, f.mode, f.data);
    }
    const out = try w.flush(io);
    std.log.info("build ok: {d} file(s) from {d} target(s)", .{ files.len, p.targets.len });
    return out;
}
