const std = @import("std");
pub const wantfs = @import("wantfs");
const sys = @import("sys");
const stores = @import("stores");
const myc = @import("mycelium");
const spore = @import("spore");
const zigcelium = @import("zigcelium");
const myccanon = @import("myccanon");
const pathset = @import("pathset.zig");

const buildm = @import("build.zig");

pub const ModuleConfig = buildm.ModuleConfig;
pub const Module = buildm.Module;
pub const Plan = buildm.Plan;
pub const Target = buildm.Target;
pub const MODULE_CONFIG_PATH = buildm.MODULE_CONFIG_PATH;
pub const renderDiags = buildm.renderDiags;
pub const planFromWire = buildm.planFromWire;
pub const plan = buildm.plan;
pub const planUnvalidated = buildm.planUnvalidated;
pub const validatePlan = buildm.validatePlan;
pub const logPlan = buildm.logPlan;
pub const filterInputTree = buildm.filterInputTree;
pub const shapeResult = buildm.shapeResult;
pub const freeBuiltFiles = buildm.freeBuiltFiles;
pub const BuiltFile = buildm.BuiltFile;
pub const PathSet = pathset.PathSet;
pub const Pipeline = @import("pipeline.zig").Pipeline;

const spore_exec = sys.exec.spore;

// StdLib is the want standard library: a JSONSource whose keys are package
// paths relative to the top-level stdlib/ (e.g. "build/build.sp") and whose
// values are the package sources. It is exposed from the want module (not
// spore_stdlib) so `run` can hand it to a spore Builder alongside the
// worktree source and the spore stdlib.
pub const StdLib = spore.JSONSource.init(@import("stdlib").json);

/// View mounts the current working directory and returns the worktree snapshot
/// along with the `_/`-prefixed target path for `path`.
const View = struct {
    snap: sys.Handle,
    target: []u8,

    fn deinit(self: *View, allocator: std.mem.Allocator) void {
        allocator.free(self.target);
        self.snap.deinit();
    }
};

fn view(io: std.Io, bsys: *sys.System, path: []const u8) !View {
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    const wt = try bsys.addDir(dir);
    var snap = try wt.view(io, null);
    errdefer snap.deinit();

    // The worktree root lives under the "_/" namespace so user files can't
    // collide with the standard library's top-level packages. The source's
    // prefix strips "_/" before the unprefixed root is queried.
    const target = try std.fmt.allocPrint(bsys.alloc, "_/{s}", .{path});
    errdefer bsys.alloc.free(target);

    return .{ .snap = snap, .target = target };
}

/// assembleCtx builds the build context namespace `run` hands to a spore
/// program's `main`: the well-known keys (`sys`, `stdin`, `stdout`, `stderr`,
/// `cwd`) mapped to their interned ports. `cwd` is a host_rw port for the
/// current working directory, so scripts can bind-mount it into containers.
/// When `net` is set, a `net/<ifname>` entry is added whose `net` port carries
/// that backend, so scripts can hand networking to a specific container task.
/// The spore side marshals the same shape (`ns.NS` is
/// `List (Product String AnyValue)`).
pub fn assembleCtx(io: std.Io, bsys: *sys.System, wo: stores.WO, net: ?NetSpec) !myccanon.NS {
    // The cwd port binds the current working directory by its absolute host
    // path, so containers can bind-mount it (the shim resolves host_ro/host_rw
    // mounts against the host filesystem before entering the container).
    var cwd_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer cwd_dir.close(io);
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPath(cwd_dir, io, &cwd_buf);
    const known = [_]struct { key: []const u8, port: sys.Resource }{
        .{ .key = "sys", .port = .sys },
        .{ .key = "stdin", .port = .{ .stdin = std.Io.File.stdin() } },
        .{ .key = "stdout", .port = .{ .stdout = std.Io.File.stdout() } },
        .{ .key = "stderr", .port = .{ .stderr = std.Io.File.stderr() } },
        .{ .key = "cwd", .port = .{ .host_rw = cwd_buf[0..cwd_len] } },
        // /dev/null so containers whose payloads spawn children with
        // ignore-stdio (e.g. zig's linker driver) can bind it at /dev/null.
        .{ .key = "devnull", .port = .{ .host_rw = "/dev/null" } },
    };
    var entries: [known.len + 1]myccanon.NSEntry = undefined;
    var n: usize = known.len;
    for (known, 0..) |k, i| {
        const token = try bsys.add_port(k.port);
        // The sys (JobCtx) port is unwrapped by build.sp as
        // `(Port JobReq JobResp)`, so annotate it with that canonical
        // descriptor; the other well-known ports are opaque `Port(Unit, Unit)`.
        const value = if (std.mem.eql(u8, k.key, "sys"))
            try sys.exec.sysPortAnyValue(io, wo, token)
        else
            try myc.AnyValue.init(myc.Port(void, void), io, wo, token);
        entries[i] = .{
            .key = try myc.String.init(io, wo, k.key),
            .value = value,
        };
    }
    if (net) |spec| {
        var key_buf: [8 + std.os.linux.IFNAMESIZE]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "net/{s}", .{spec.name});
        entries[n] = .{
            .key = try myc.String.init(io, wo, key),
            .value = try marshalNetBackend(bsys, io, wo, spec),
        };
        n += 1;
    }
    // The namespace entries marshal as myccanon's canonical NS shape so the
    // value's descriptor matches the spore stdlib's ns.NS exactly.
    return try myccanon.makeNS(io, wo, entries[0..n]);
}

/// wantStdLibRoot renders the embedded want stdlib (StdLib) into a wantfs.Segment
/// in `wo`, so `run`/`build` can hand it to the spore runner alongside the
/// worktree source. The spore stdlib is appended automatically by the Builder.
pub fn wantStdLibRoot(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO) !wantfs.Segment {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, StdLib.data, .{});
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.NotJSONObject,
    };

    var keys = std.ArrayList([]const u8).empty;
    defer keys.deinit(allocator);
    var it = obj.iterator();
    while (it.next()) |kv| {
        if (!std.mem.endsWith(u8, kv.key_ptr.*, ".sp")) continue;
        try keys.append(allocator, kv.key_ptr.*);
    }
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    // The Writer requires paths in strictly increasing byte order, so the
    // sorted key list is written in order.
    var writer = wantfs.Writer.init(allocator, wo);
    defer writer.deinit();
    for (keys.items) |path| {
        try writer.putFile(io, path, 0o100644, obj.get(path).?.string);
    }
    return try writer.flush(io);
}

/// NetBackend is the `want run --net <name>:<backend>` choice.
pub const NetBackend = enum { internet, private, stdout, loopback };

/// NetSpec is a parsed `--net <name>:<backend>` argument.
pub const NetSpec = struct {
    name: []const u8,
    backend: NetBackend,
};

/// marshalNetBackend turns a CLI net choice into the annotated backend value
/// bound at `net/<name>` in the context. `internet` and `stdout` each intern a
/// capability port (`.internet` and `.stdout` respectively); `private` and
/// `loopback` need none.
fn marshalNetBackend(bsys: *sys.System, io: std.Io, wo: stores.WO, spec: NetSpec) !myc.AnyValue {
    const Backend = sys.exec.linux.CSpawnTask.NetBackend;
    const backend: Backend = switch (spec.backend) {
        .internet => .{ .internet = try bsys.add_port(.{ .internet = {} }) },
        .private => .private,
        .loopback => .loopback,
        .stdout => .{ .log = try bsys.add_port(.{ .stdout = std.Io.File.stdout() }) },
    };
    return try sys.exec.task_marshaller.makeAnyValue(Backend, io, wo, backend);
}

/// run compiles and runs the spore program at `path` (in the current working
/// directory), handing its `main` a build context namespace (`assembleCtx`)
/// populated with the sys, stdin, stdout, and stderr ports. When `net` is set,
/// a `net/<ifname>` entry carries that backend so scripts can attach it to a
/// specific container. Imports resolve against the worktree (under `_/`), the
/// embedded want stdlib, and the spore stdlib. It mirrors `view`/`run` in
/// src/cmd/spore.zig.
pub fn run(io: std.Io, bsys: *sys.System, path: []const u8, net: ?NetSpec) !void {
    const allocator = bsys.alloc;
    var v = try view(io, bsys, path);
    defer v.deinit(allocator);

    const ro = v.snap.ro;
    const wo = v.snap.wo();

    const stdlib_seg = try wantStdLibRoot(allocator, io, wo);
    const task = spore_exec.RunTask{
        .srcs = &.{
            .{ .prefix = "_/", .root = v.snap.segment() },
            .{ .prefix = "", .root = stdlib_seg },
        },
        .path = v.target,
        .ns = try assembleCtx(io, bsys, wo, net),
    };
    const spawned = try spore_exec.spawnRun(io, bsys, ro, wo, task);
    const job = spawned[1];
    const result = try job.await();

    // Printing the returned value is a CLI concern; the ops never write to the
    // shared stdout. The value's blobs live in the system store.
    const store = bsys.fsstore.rw().ro();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;
    switch (result) {
        .ok => |value| try myc.print.AnyValue(w, io, allocator, store, value),
        .err => |value| {
            try w.writeAll("error: ");
            try myc.print.AnyValue(w, io, allocator, store, value);
        },
    }
    try w.writeAll("\n");
    try stdout_writer.flush();
}

/// buildWorkspace is the `want build`/`want ls`/`want cat` entrypoint. It
/// snapshots the current working directory into a wantfs tree and loads the
/// module: the root WANT file is parsed into a ModuleConfig through spore's
/// Builder.evalScript, and the tree is filtered down to the .want/.wants
/// planning files. It then plans the build (DESIGN steps 2-3): every planning
/// file is evaluated into targets by the want.plan op, and the resulting Plan
/// is validated against the source tree and across targets. Finally it runs
/// the build (DESIGN step 4) and returns the merged output tree.
///
/// The output is never written to disk: it lives in the system's content
/// store, so `want ls`/`want cat` read it back by path. The caller must keep
/// `jsys` alive while using the returned Root.
pub fn buildWorkspace(jsys: *sys.System) !wantfs.Segment {
    const io = jsys.io;
    const alloc = jsys.alloc;

    var v = try view(io, jsys, "");
    defer v.deinit(alloc);

    // The snapshot's blobs live in its own store, so reads and writes (the
    // parsed config and the filtered planning tree) go through that store's
    // RW handle.
    const rw = v.snap.rw();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();

    var mod = buildm.Module.load(io, alloc, rw, v.snap.segment(), &diags) catch |err| {
        if (err != error.NotAModule and err != error.InvalidModuleConfig) return err;
        switch (err) {
            error.NotAModule => std.log.err("not a module: no WANT file at the root of the current directory", .{}),
            error.InvalidModuleConfig => std.log.err("not a module: the WANT file is not a valid module config", .{}),
            else => unreachable,
        }
        if (diags.count() > 0) {
            // Re-read the WANT source so the diagnostics carry line/column
            // positions. If the re-read fails, fall back to the bare
            // diagnostics render (byte offsets only).
            const rendered = if (wantfs.readFileAlloc(io, alloc, rw.ro(), v.snap.segment(), buildm.MODULE_CONFIG_PATH)) |src| blk: {
                defer alloc.free(src);
                break :blk try buildm.renderDiags(alloc, src, &diags);
            } else |_| try diags.render(alloc);
            defer alloc.free(rendered);
            std.log.err("{s}", .{rendered});
        }
        return err;
    };
    defer mod.modcfg.deinit(alloc);

    std.log.info("parsed module config: {d} ignore prefixes", .{mod.modcfg.ignore.len});
    for (mod.modcfg.ignore) |prefix| {
        std.log.info("ignore: {s}", .{prefix});
    }

    // Plan the build (DESIGN steps 2-3): the want.plan job evaluates every
    // .want/.wants file into targets, and the result is validated against
    // the source tree and across targets before anything runs. The embedded
    // want stdlib is rendered as a wantfs tree in the snapshot store (the
    // store cfgfs lives in) so the plan op can import the .want files'
    // build/paths/zig packages.
    const stdlib_root = try wantStdLibRoot(alloc, io, v.snap.wo());
    var planned = try buildm.plan(jsys, rw, mod, stdlib_root);
    defer planned.deinit(alloc);
    std.log.info("plan ready: {d} target(s)", .{planned.targets.len});
    try buildm.logPlan(alloc, planned);

    // Run the build (DESIGN step 4): every target's do proc executes as an
    // mvm.run job against its own build context, and the shaped results are
    // merged into the build's output tree, which is returned.
    return try build(jsys, rw, mod, planned);
}

/// spawnBuild is the `want build` entrypoint: it runs the workspace build and
/// discards the returned output tree (the build's only on-disk effect is
/// through the store; outputs are not materialized).
pub fn spawnBuild(jsys: *sys.System) !void {
    _ = try buildWorkspace(jsys);
}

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
            return std.mem.order(u8, a.name, b.name) == .lt;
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
/// build's job port (`sys`, so the do proc can spawn build ops) and the
/// target's filtered input tree bound at "input", so `build.input` recovers
/// the view of the source it may read.
///
/// Unlike `want run`'s assembleCtx, a build context deliberately exposes no
/// ambient host resources: no stdin/stdout/stderr, no working-directory port,
/// and no /dev/null port. A build must be hermetic and reproducible, so its
/// context carries content (the input tree) and the job capability only — not
/// handles into the host's streams or filesystem. Entries marshal as
/// myccanon's canonical NS shape (see assembleCtx).
fn assembleBuildCtx(io: std.Io, bsys: *sys.System, wo: stores.WO, input_tree: wantfs.Segment) !myccanon.NS {
    var entries: [2]myccanon.NSEntry = undefined;
    entries[0] = .{
        .key = try myc.String.init(io, wo, "sys"),
        .value = try sys.exec.sysPortAnyValue(io, wo, try bsys.add_port(.sys)),
    };
    // The input tree marshals as an AnyValue with the annotated wantfs.Segment
    // descriptor — the shape the spore stdlib's build.FS unwraps.
    entries[1] = .{
        .key = try myc.String.init(io, wo, "input"),
        .value = try sys.exec.task_marshaller.makeAnyValue(wantfs.Segment, io, wo, input_tree),
    };
    return try myccanon.makeNS(io, wo, entries[0..]);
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
    const io = jsys.io;
    const alloc = jsys.alloc;

    const Running = struct { t: buildm.Target, job: *sys.Job };
    var running = std.array_list.Managed(Running).init(alloc);
    defer running.deinit();

    for (p.targets) |t| {
        const input_tree = try buildm.filterInputTree(io, alloc, s, mod.srcfs, t);
        const ns = try assembleBuildCtx(io, jsys, s.wo(), input_tree);
        const run_task = sys.Task{
            .op_name = try zigcelium.marshal([]const u8, io, s.wo(), sys.exec.mvm.OP_RUN),
            .input = try sys.exec.task_marshaller.makeAnyValue(sys.exec.mvm.RunTask, io, s.wo(), .{
                .main = try sys.exec.task_marshaller.makeAnyValue(sys.exec.want_exec.Work, io, s.wo(), t.do),
                .env = try zigcelium.makeAnyValue(myccanon.NS, io, s.wo(), ns),
            }),
        };
        const spawned = try jsys.spawn(s.ro(), run_task);
        try running.append(.{ .t = t, .job = spawned[1] });
        std.log.info("build: spawned job for target from {s}", .{t.src});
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
            std.log.err("build: {s}: job failed: {s}", .{ r.t.src, @errorName(err) });
            failures += 1;
            continue;
        };
        switch (res) {
            .ok => |val| {
                const ro = jsys.fsstore.rw().ro();
                const produced = sys.exec.task_marshaller.unwrapAnyValue(wantfs.Segment, io, alloc, ro, val) catch |err| {
                    std.log.err("build: {s}: unreadable result: {s}", .{ r.t.src, @errorName(err) });
                    failures += 1;
                    continue;
                };
                var undeclared: ?[]u8 = null;
                defer if (undeclared) |u| alloc.free(u);
                const shaped = buildm.shapeResult(alloc, io, ro, r.t, produced, &undeclared) catch |err| {
                    if (err == error.UndeclaredOutput) {
                        std.log.err("build: {s}: wrote to undeclared output path '{s}'", .{ r.t.src, undeclared orelse "?" });
                    } else {
                        std.log.err("build: {s}: {s}", .{ r.t.src, @errorName(err) });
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
                    std.log.err("build: {s} failed: {s}: {s}", .{ r.t.src, f.code, f.message });
                } else |_| {
                    std.log.err("build: {s} failed", .{r.t.src});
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
            return std.mem.order(u8, a.path, b.path) == .lt;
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
