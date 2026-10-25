const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const want = @import("want");
const Arena = @import("arena.zig").Arena;

pub const OP_BUILD = "want.build";
pub const OP_PLAN = "want.plan";

pub const OP_PICK = "want.pick";
pub const OP_PLACE = "want.place";
pub const OP_ASSEMBLEFS = "want.assemblefs";
pub const OP_LS = "want.ls";
pub const OP_EMPTY_DIR = "want.emptyDir";
pub const OP_FILTER_PATHS = "want.filterPaths";
pub const OP_FILE = "want.file";
pub const OP_SINK = "want.sink";

/// build_epoch is bumped by hand whenever executor or build semantics change
/// in a way that could change a build's result without changing the embedded
/// stdlib. It keys the build cache along with the stdlib sources (see
/// buildEnvID), so a stale cached build is never returned for a new binary.
const build_epoch: u32 = 4;

/// env_id caches buildEnvID's digest for the process: it is constant for a
/// given binary.
var env_id: ?stores.CID = null;
var env_id_lock: std.Io.Mutex = .init;

/// buildEnvID identifies the compiled-in environment that can affect a
/// build's result: the executor/build-semantics epoch and the embedded want
/// stdlib sources (the default dep's LATEST, and the `want:` source every
/// planning file compiles against). The build task carries it so a cached
/// build is not reused by a different want binary. Bump `build_epoch` when
/// build semantics change without a stdlib change.
pub fn buildEnvID(io: std.Io) stores.CID {
    env_id_lock.lockUncancelable(io);
    defer env_id_lock.unlock(io);
    if (env_id) |id| return id;
    var h = std.crypto.hash.Blake3.init(.{});
    var epoch_le: [@sizeOf(u32)]u8 = undefined;
    std.mem.writeInt(u32, &epoch_le, build_epoch, .little);
    h.update(&epoch_le);
    h.update(@tagName(builtin.os.tag));
    h.update(@tagName(builtin.cpu.arch));
    h.update(builtin.zig_version_string);
    h.update(want.Planner.StdLib.data);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    const id: stores.CID = @bitCast(digest);
    env_id = id;
    return id;
}

/// NamedSecret is one secret supplied on the command line: the name a WANT's
/// `.secrets` grant refers to, and the port that resolves to its value. Ports
/// are process-local tokens; they travel only through publish build tasks,
/// which are never cached, and never through the plan or the content store.
pub const NamedSecret = struct {
    name: []const u8,
    port: myc.Port(void, void),
};

/// BuildTask builds the module rooted at `srcfs`: the whole tree is the build
/// input (planning files, module sources, and everything the plan reaches).
/// `srcfs` is a Segment, not a Root: a submodule's srcfs is picked out of its
/// parent's tree, so its first key need not be the empty path. `env` is the
/// compiled-in build environment (see buildEnvID); it keys the task so a
/// cached build from a different want binary is never reused. `query` selects
/// the targets to build: the OR'd PathSet specs, in module-frame paths. An
/// empty list selects every target (the default whole-module build); a
/// submodule's query is its parent's restricted to the submodule's subtree
/// (see planner.submoduleQuery), so a build that names paths in one submodule
/// does not build the others.
pub const BuildTask = struct {
    srcfs: wantfs.Segment,
    env: stores.CID,
    query: []const want.PathSet = &.{},
    /// publish runs the plan's sinks (see Build.publish). A u1 rather than a
    /// bool so the task stays marshallable stream-free; 0 is a plain build.
    publish: u1 = 0,
    /// secrets are the named secrets supplied for a publish build, in command
    /// line order. Empty for a plain build, which keeps the task (and so the
    /// whole-build cache key) deterministic.
    secrets: []const NamedSecret = &.{},
    /// metadata is the build's metadata namespace, carried into every
    /// BuildCtx and SinkCtx this build hands out (see want.BuildCtx). It is
    /// empty for a workspace build; `build-git` fills it with the source
    /// revision (see want.gitMetadata).
    metadata: myccanon.NS,
};

/// spawnBuild marshals a want.build task into `wo` and schedules it as a root
/// job, returning its id and handle. The entire build (module load, plan, and
/// every selected target) runs inside the job through want.Build, so callers
/// watch it like any other root job. `srcfs` is the build's source tree;
/// `query` is the build query (empty selects every target); `publish` makes
/// the build run its sinks; `secrets` are the named secrets a publish build
/// may grant; `metadata` is the build's metadata namespace (empty for a
/// workspace build); the compiled-in build environment is filled in here.
pub fn spawnBuild(io: std.Io, bsys: *sys.System, ro: stores.RO, wo: stores.WO, srcfs: wantfs.Segment, query: []const want.PathSet, publish: bool, secrets: []const NamedSecret, metadata: myccanon.NS) !struct { sys.FQJobID, *sys.Job } {
    _ = wo;
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_BUILD),
        .input = try bsys.makeAnyValue(BuildTask, io, .{
            .srcfs = srcfs,
            .env = buildEnvID(io),
            .query = query,
            .publish = @intFromBool(publish),
            .secrets = if (publish) secrets else &.{},
            .metadata = metadata,
        }),
    };
    return try bsys.spawn(ro, task);
}

/// PlanTask plans a build from a module's planning tree. `cfgfs` is the
/// module's filtered filesystem: the module config at the root, the
/// .want/.wants files relevant for planning, plus the .sp package sources
/// their imports resolve against. `submods` names the roots of this module's
/// submodules, relative to its root: the Planner rejects targets that write
/// into one, since a submodule's subtree belongs to its own build. `stdlib` is
/// the compiled-in want stdlib as a filesystem: the WANT preamble's LATEST
/// and the bootstrap "want:" source, so its content keys this op's cache
/// along with the module's own tree. The spore stdlib is appended by the
/// session automatically under "core:".
pub const PlanTask = struct {
    cfgfs: wantfs.Segment,
    submods: myc.List(myc.String),
    stdlib: wantfs.Segment,
    /// metadata is the build's metadata namespace, handed to every dep proc
    /// the planner runs (dep procs take a BuildCtx).
    metadata: myccanon.NS,
};

/// PickTask selects a path within a wantfs filesystem and re-roots it: the
/// entries at or below `path` are shifted to the root of a new filesystem.
/// Picking a file yields a flat single-file Segment (the shape linux.cspawn's
/// executable and wantfs.readFile expect); picking a directory yields that
/// directory's subtree at the new root.
pub const PickTask = struct {
    root: wantfs.Segment,
    path: []const u8,
};

/// PlaceTask is the input to the want.place operator: the single-file Segment
/// `segment` placed at `path`, the exact inverse of PickTask. Every entry's
/// path gains the `path` prefix (Segment.addPrefix), so placing is O(1) in the
/// number of entries.
pub const PlaceTask = struct {
    segment: wantfs.Segment,
    path: []const u8,
};

/// AssembleEnt is one entry of an AssembleFSTask: a name and the single-file
/// Segment mounted at it. It is wantfs.AssembleEnt, so the field names match
/// the want stdlib's build.AssembleEnt and the spore-constructed task unwraps
/// against it.
pub const AssembleEnt = wantfs.AssembleEnt;

/// AssembleFSTask is the input to the want.assemblefs operator: single-file
/// Segments mounted at names. Segment.assemble does the mounting and merging.
pub const AssembleFSTask = struct {
    ents: []const AssembleEnt,
};

/// LsTask lists the immediate children of `path` within `root`. An empty path
/// names the root of the tree.
pub const LsTask = struct {
    root: wantfs.Segment,
    path: []const u8,
};

/// EmptyDirTask takes no input (a Unit-shaped task) and yields an empty
/// wantfs.Segment. Its type is `void`: an empty `struct {}` would marshal as
/// an annotated empty Struct, which spore cannot construct (a struct literal
/// needs at least one field), while void marshals to the Unit that
/// build.emptyDir sends.
pub const EmptyDirTask = void;

/// FilterPathsTask is the input to the want.filterPaths operator: the FS to
/// filter and the single PathSet selecting the entries to keep. It mirrors
/// the wire FilterPathsTask in the build stdlib, whose field order is
/// `(#Struct {.root = FS .paths = Set})`.
pub const FilterPathsTask = struct {
    root: wantfs.Segment,
    paths: want.PathSet,
};

/// FileTask is the input to the want.file operator: the bytes and mode of a
/// single-file filesystem. The op yields the flat single-file shape
/// want.pick produces for a file: an info entry and its extents at the root,
/// so the result can be a unit target's whole output. It mirrors the wire
/// FileTask in the build stdlib, whose field order is
/// `(#Struct {.data = String .mode = B32})`.
pub const FileTask = struct {
    data: []const u8,
    mode: u32,
};

/// SinkTask is the input to the want.sink operator: a unit wantfile's .sink
/// proc, the FS its target's do proc produced, and the secrets granted to the
/// unit file. The op sets up a SinkCtx (its own jobs port, a fresh internet
/// capability, `input`, and `secrets`) and applies the proc to it on this
/// executor's VM, in-process. Because a sink has side effects, the op's
/// successful result is marked do_not_cache, so a task cache never serves it.
pub const SinkTask = struct {
    /// sink is the unit wantfile's sink proc: `Proc[build.SinkCtx] Unit`.
    sink: want.SinkWork,
    /// input is the FS the target's do proc produced, handed to the sink as
    /// SinkCtx.input.
    input: wantfs.Segment,
    /// secrets are the named secret ports granted to the unit file, in WANT
    /// declaration order. Empty for a plain build.
    secrets: []const myc.Port(void, void) = &.{},
    /// metadata is the build's metadata namespace, handed to the sink as
    /// SinkCtx.metadata.
    metadata: myccanon.NS,
};

/// JobPort is the typed jobs-system port a build context carries: the
/// capability to spawn/await child jobs. Its descriptor is
/// `(#Port JobReq JobResp)`, matching the spore stdlib's build.JobCtx.
pub const JobPort = exec_root.JobPort;

pub const Work = want.Work;

pub const Executor = struct {
    state_dir: std.Io.Dir,
    /// mvm is the shared mvm executor, borrowed from the root executor: want
    /// ops that apply procs in-process (want.sink) go through it rather than
    /// spawning an mvm.apply child.
    mvm: *exec_root.mvm.Executor,

    pub fn init(state_dir: std.Io.Dir, mvm: *exec_root.mvm.Executor) Executor {
        return .{ .state_dir = state_dir, .mvm = mvm };
    }

    pub const op_names = [_][]const u8{
        OP_PICK,
        OP_PLACE,
        OP_ASSEMBLEFS,
        OP_PLAN,
        OP_LS,
        OP_EMPTY_DIR,
        OP_FILTER_PATHS,
        OP_SINK,
        OP_BUILD,
        OP_FILE,
    };

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myccanon.SmallString)) !void {
        _ = io;
        _ = s;
        for (op_names) |name| {
            try out.append(try myccanon.SmallString.init(name));
        }
    }

    pub fn exec(self: *Executor, system: *sys.System, jc: *sys.Ctx, task: sys.Task) !sys.Result {
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{
                .{ "pick", OP_PICK, PickTask },
                .{ "place", OP_PLACE, PlaceTask },
                .{ "assemblefs", OP_ASSEMBLEFS, AssembleFSTask },
                .{ "plan", OP_PLAN, PlanTask },
                .{ "ls", OP_LS, LsTask },
                .{ "empty_dir", OP_EMPTY_DIR, EmptyDirTask },
                .{ "filter_paths", OP_FILTER_PATHS, FilterPathsTask },
                .{ "sink", OP_SINK, SinkTask },
                .{ "build", OP_BUILD, BuildTask },
                .{ "file", OP_FILE, FileTask },
            },
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .pick => |t| try execPick(system, jc, alloc, t),
            .place => |t| try execPlace(system, jc, alloc, t),
            .assemblefs => |t| try execAssembleFS(system, jc, alloc, t),
            .plan => |t| try execPlan(system, jc, alloc, t),
            .ls => |t| try execLs(system, jc, alloc, t),
            .empty_dir => |t| try execEmptyDir(system, jc, alloc, t),
            .filter_paths => |t| try execFilterPaths(system, jc, alloc, t),
            .sink => |t| try self.execSink(system, jc, alloc, t),
            .build => |t| try execBuild(system, jc, alloc, t),
            .file => |t| try execFile(system, jc, alloc, t),
        };
    }

    /// execBuild runs the whole build of the module rooted at `task.srcfs`
    /// inside the job: want.Build owns the build state (module config, plan,
    /// and the spore Session) and its run returns the build output. A build
    /// whose targets failed (all_ok false) passes the Output as the job's err
    /// value, so the failure propagates while the per-target results stay
    /// readable from the payload. The build's compiles go through the
    /// Session's JobCompilation, so they are cached spore.compile child jobs
    /// of `jc`. A publish build (publish=1) runs the plan's sinks, so its
    /// successful result is marked do_not_cache: the task cache must never
    /// serve a publish run, or a repeated publish would skip its sinks.
    pub fn execBuild(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: BuildTask) !sys.Result {
        _ = alloc;
        // The Build's state (module trees, target states, results, unwrapped
        // plans and outputs) lives in one arena, released when the job
        // finishes: the Output is marshalled into the store before then.
        // Per-target working data stays on the job allocator and is freed as
        // it is produced.
        var state = Arena.init(jc.io, jc.allocator);
        defer state.deinit();
        var b = want.Build.init(system, jc.*, state.allocator(), task.srcfs, task.query, task.publish == 1, task.secrets, task.metadata);
        const out = try b.run();
        const av = try system.makeAnyValue(want.Output, jc.io, out);
        if (!out.all_ok) return .{ .err = av };
        return .{ .ok = .{ .value = av, .do_not_cache = task.publish == 1 or out.do_not_cache } };
    }

    /// execSink runs one unit wantfile's sink: it interns this job's jobs
    /// port and a fresh internet capability, builds the SinkCtx carrying the
    /// target's do output as `input` and the file's secret ports as `secrets`,
    /// and applies the sink proc to it on the shared mvm executor, in-process
    /// (no mvm.apply child). The internet port is dropped as soon as the proc
    /// returns, so the capability cannot leak past this op. The successful
    /// result is marked do_not_cache: a sink has side effects, so the cache
    /// must never serve it.
    pub fn execSink(self: *Executor, system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: SinkTask) !sys.Result {
        _ = alloc;
        const io = jc.io;
        const wo = jc.store.wo();

        const internet = try system.add_port(.{ .internet = {} });
        defer system.drop_port(internet);
        const sys_port = try system.add_port(.sys);
        const ctx = want.SinkCtx{
            .jobs = .{ .token = sys_port.token },
            .input = task.input,
            .internet = internet,
            .secrets = task.secrets,
            .metadata = task.metadata,
        };

        const main = try exec_root.task_marshaller.makeAnyValue(want.SinkWork, io, wo, task.sink);
        const input = try exec_root.task_marshaller.makeAnyValue(want.SinkCtx, io, wo, ctx);
        const res = try self.mvm.applyInline(jc, main, input, 0);
        return switch (res) {
            .ok => |ok| .{ .ok = .{ .value = ok.value, .do_not_cache = true } },
            .err => res,
        };
    }

    /// execPick shifts the selected path to the root of a new filesystem. It
    /// iterates the source Segment once, keeping every entry whose path is the
    /// target or lies strictly beneath it, and rewrites its path by stripping
    /// the target prefix. Extent blobs are already content-addressed in the
    /// store, so their references are reused unchanged (no data is re-read or
    /// re-posted); only the entry paths are re-encoded.
    pub fn execPick(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: PickTask) !sys.Result {
        const seg = try task.root.pick(jc.io, alloc, jc.store.ro(), jc.store.wo(), task.path);
        return .{ .ok = .{ .value = try system.makeAnyValue(wantfs.Segment, jc.io, seg) } };
    }

    /// execPlace prepends `path` to every entry's path in the Segment, the
    /// exact inverse of execPick: pick re-roots a subtree, place re-mounts one
    /// under a path. wantfs.Segment.addPrefix changes only the index's first
    /// key, so no entry or extent blob is read or re-posted.
    pub fn execPlace(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: PlaceTask) !sys.Result {
        _ = alloc;
        const seg = try task.segment.addPrefix(jc.io, jc.store.ro(), jc.store.wo(), task.path);
        return .{ .ok = .{ .value = try system.makeAnyValue(wantfs.Segment, jc.io, seg) } };
    }

    /// execAssembleFS mounts each entry's single-file Segment at its name.
    /// wantfs.Segment.assemble owns the fast-path/merge decision and the wire
    /// work; the op just marshals the result.
    pub fn execAssembleFS(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: AssembleFSTask) !sys.Result {
        const seg = try wantfs.Segment.assemble(jc.io, alloc, jc.store.ro(), jc.store.wo(), task.ents);
        return .{ .ok = .{ .value = try system.makeAnyValue(wantfs.Segment, jc.io, seg) } };
    }

    /// execPlan derives the build Plan from the module's planning tree through
    /// the want module's Planner: the Planner is bound to this job's Ctx
    /// (so its compiles can spawn as child jobs) and to the filtered cfgfs,
    /// and its run evaluates every planning file into the Plan returned here.
    /// A failed run carries its diagnostics (compile errors and rejected path
    /// specs) in the Planner, which become the Failure's message here.
    pub fn execPlan(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: PlanTask) !sys.Result {
        // The Planner's host data (decoded submodule roots, parsed planning
        // files, the derived targets, the Session) lives in one arena,
        // released when the job finishes: the Plan is marshalled into the
        // store before then. The parse tasks run concurrently, so the arena
        // must be thread-safe.
        var state = Arena.init(jc.io, jc.allocator);
        defer state.deinit();
        const salloc = state.allocator();
        const submods = try zigcelium.unmarshal([]const []const u8, salloc, jc.io, jc.store.ro(), task.submods);
        var planner = try want.Planner.init(system, jc.*, salloc, task.cfgfs, submods, task.stdlib, task.metadata);
        defer planner.deinit();
        const plan = planner.run() catch |err| {
            // A failure that reported diagnostics is surfaced as the job's
            // Failure; one without is a system error, which keeps propagating.
            if (planner.diagnostics.items.len == 0) return err;
            return .{ .err = try planFailure(jc, alloc, &planner, err) };
        };
        return .{ .ok = .{ .value = try system.makeAnyValue(want.Planner.Plan, jc.io, plan), .do_not_cache = planner.do_not_cache } };
    }

    /// planFailure marshals a failed want.plan into the Failure carried by a
    /// job's err result: the code is `err` and the message is the Planner's
    /// collected diagnostics, one per line. The trace is empty.
    fn planFailure(jc: *sys.Ctx, alloc: std.mem.Allocator, planner: *const want.Planner, err: anyerror) !myc.AnyValue {
        const io = jc.io;
        const wo = jc.store.wo();
        var msg: std.Io.Writer.Allocating = .init(alloc);
        defer msg.deinit();
        for (planner.diagnostics.items, 0..) |diag, i| {
            if (i > 0) try msg.writer.writeByte('\n');
            try msg.writer.writeAll(diag);
        }
        const text = try msg.toOwnedSlice();
        defer alloc.free(text);
        const f = exec_root.Failure{
            .code = try zigcelium.marshal([]const u8, io, wo, @errorName(err)),
            .message = try zigcelium.marshal([]const u8, io, wo, text),
            .trace = try zigcelium.marshal([]const u8, io, wo, ""),
        };
        return try exec_root.task_marshaller.makeAnyValue(exec_root.Failure, io, wo, f);
    }

    /// execLs returns the immediate children of `task.path` within
    /// `task.root`, deduplicated and in ascending byte order. `path` itself may
    /// be recorded as an explicit entry (a directory or a file) or be implied
    /// by entries strictly beneath it. A path naming a regular file, or one
    /// with no entry at all, is an application error.
    pub fn execLs(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: LsTask) !sys.Result {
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

        return .{ .ok = .{ .value = try system.makeAnyValue([][]const u8, jc.io, names.items) } };
    }

    /// execEmptyDir takes a Unit-shaped task and returns a wantfs.Segment with no
    /// entries.
    pub fn execEmptyDir(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: EmptyDirTask) !sys.Result {
        _ = task;
        const io = jc.io;
        var w = wantfs.Writer.init(alloc, jc.store.wo());
        defer w.deinit();
        const seg = try w.flush(io);
        return .{ .ok = .{ .value = try system.makeAnyValue(wantfs.Segment, jc.io, seg) } };
    }

    /// execFilterPaths keeps only the entries of `task.root` whose path the
    /// PathSet `task.paths` contains, producing a fresh Segment. Entry paths
    /// are unchanged (the tree is filtered, not re-rooted), and extent blobs
    /// are content-addressed and shared by reference, so nothing is re-read or
    /// re-posted.
    pub fn execFilterPaths(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: FilterPathsTask) !sys.Result {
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
        return .{ .ok = .{ .value = try system.makeAnyValue(wantfs.Segment, jc.io, seg) } };
    }

    /// execFile returns a single-file filesystem holding `task.data` with
    /// `task.mode`: one info entry plus the data's extents at the root, the
    /// flat single-file shape want.pick yields for a file and the shape a
    /// .want target's whole result takes. The data is posted as extents, so
    /// nothing is copied once it is in the store.
    pub fn execFile(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: FileTask) !sys.Result {
        var w = wantfs.Writer.init(alloc, jc.store.wo());
        defer w.deinit();
        try w.putFile(jc.io, "", task.mode, task.data);
        const seg = try w.flush(jc.io);
        return .{ .ok = .{ .value = try system.makeAnyValue(wantfs.Segment, jc.io, seg) } };
    }
};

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
    _ = @import("arena.zig");
    _ = @import("want_test.zig");
}
