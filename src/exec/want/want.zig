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
const publish_lib = @import("publish");
const cpio = @import("cpio");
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
pub const OP_CPIO = "want.cpio";
pub const OP_UNCPIO = "want.uncpio";
pub const OP_MERGE = "want.merge";
pub const OP_SINK = "want.sink";
pub const OP_AS_FS = "want.as_fs";

/// build_epoch is bumped by hand whenever executor or build semantics change
/// in a way that could change a build's result without changing the embedded
/// stdlib. It keys the build cache along with the stdlib sources (see
/// buildEnvID), so a stale cached build is never returned for a new binary.
const build_epoch: u32 = 5;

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
    h.update(want.Planner.StdLib.extra_path);
    h.update(want.Planner.StdLib.extra_data);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    const id: stores.CID = @bitCast(digest);
    env_id = id;
    return id;
}

/// Param is one named capability supplied for a publish build: the name a
/// WANT's `.allow` grant refers to and its resolved value, either a secret
/// port or an HTTP client spec. Names are unique across both kinds; port
/// tokens travel only through publish build tasks, which are never cached,
/// and HTTP specs carry plain strings copied into the task and each sink.
pub const Param = struct {
    name: []const u8,
    value: union(enum) {
        secret: myc.Port(void, void),
        http: sys.http.ClientSpec,
    },
};

/// validateParams rejects duplicate parameter names in a combined env list.
/// The CLI catches collisions while parsing flags (the earliest point), and
/// the build entry points check again so a hand-built list cannot make one
/// name ambiguous.
pub fn validateParams(params: []const Param) !void {
    for (params, 0..) |param, i| {
        for (params[0..i]) |prior| {
            if (std.mem.eql(u8, prior.name, param.name)) return error.DuplicateParamName;
        }
    }
}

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
    /// params are the named capabilities supplied for a publish build, in
    /// command line order, with unique names across secrets and HTTP clients.
    /// Empty for a plain build, which keeps the task (and so the whole-build
    /// cache key) deterministic.
    params: []const Param = &.{},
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
/// the build run its sinks; `params` are the named capabilities a publish
/// build may grant; `metadata` is the build's metadata namespace (empty for a
/// workspace build); the compiled-in build environment is filled in here.
pub fn spawnBuild(io: std.Io, bsys: *sys.System, ro: stores.RO, wo: stores.WO, srcfs: wantfs.Segment, query: []const want.PathSet, publish: bool, params: []const Param, metadata: myccanon.NS) !struct { sys.FQJobID, *sys.Job } {
    _ = wo;
    try validateParams(params);
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(OP_BUILD),
        .input = try bsys.makeAnyValue(BuildTask, io, .{
            .srcfs = srcfs,
            .env = buildEnvID(io),
            .query = query,
            .publish = @intFromBool(publish),
            .params = if (publish) params else &.{},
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
/// Picking a file yields a flat single-file Segment (the shape a VM task's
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

/// CpioTask is the input to the want.cpio operator: the tree-shaped Segment to
/// serialize as an uncompressed `newc` CPIO archive, the Linux initramfs
/// format. The op yields a flat single-file Segment holding the archive bytes,
/// the same shape want.file produces. It mirrors the wire CpioTask in the
/// build stdlib, whose field order is `(#Struct {.root = FS})`.
pub const CpioTask = struct {
    root: wantfs.Segment,
};

/// UncpioTask is the input to the want.uncpio operator: the flat single-file
/// Segment holding an uncompressed `newc` CPIO archive to expand. The op
/// yields a tree-shaped Segment, the inverse of CpioTask. It mirrors the wire
/// UncpioTask in the build stdlib, whose field order is
/// `(#Struct {.root = FS})`.
pub const UncpioTask = struct {
    root: wantfs.Segment,
};

/// MergeTask is the input to the want.merge operator: tree Segments to overlay
/// in order. The result contains every path of every root; where a path
/// appears in more than one root, the last root's copy wins whole (its info
/// and all of its extents), so a later root cleanly replaces an earlier file
/// rather than splicing into it. It mirrors the wire MergeTask in the build
/// stdlib, whose field order is `(#Struct {.roots = (#List FS)})`.
pub const MergeTask = struct {
    roots: []const wantfs.Segment,
};

/// AsFSTask is the input to the want.as_fs operator: an arbitrary AnyValue to
/// interpret as a filesystem. The op yields the FS manifest FSWriter builds:
/// the value's canonical bytes at "0" and every blob it references at
/// "b/<hex-cid>". It mirrors the wire AsFSTask in the build stdlib, whose field
/// order is `(#Struct {.value = AnyValue})`.
pub const AsFSTask = struct {
    value: myc.AnyValue,
};

/// SinkTask is the input to the want.sink operator: a unit wantfile's .sink
/// proc, the FS its target's do proc produced, and the named parameters
/// granted to the unit file in an `env` namespace. Each env entry is keyed by
/// its `.allow` name: a secret value is a typed `(#Port Unit Unit)` AnyValue,
/// and an HTTP client value is a `sys.http.ClientSpec` AnyValue the op turns
/// into a typed `http.Client` port. The op sets up a SinkCtx (its own jobs
/// port, a fresh internet capability, `input`, the built `env` namespace, and
/// `metadata`) and applies the proc to it on this executor's VM, in-process.
/// Because a sink has side effects, the op's successful result is marked
/// do_not_cache, so a task cache never serves it.
pub const SinkTask = struct {
    /// sink is the unit wantfile's sink proc: `Proc[build.SinkCtx] Unit`.
    sink: want.SinkWork,
    /// input is the FS the target's do proc produced, handed to the sink as
    /// SinkCtx.input.
    input: wantfs.Segment,
    /// env holds the granted parameters, keyed by `.allow` name: secret ports
    /// as typed `(#Port Unit Unit)` AnyValues and HTTP client specs as
    /// `ClientSpec` AnyValues. Empty for a plain build.
    env: myccanon.NS,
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
        OP_CPIO,
        OP_UNCPIO,
        OP_MERGE,
        OP_AS_FS,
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
                .{ "cpio", OP_CPIO, CpioTask },
                .{ "uncpio", OP_UNCPIO, UncpioTask },
                .{ "merge", OP_MERGE, MergeTask },
                .{ "as_fs", OP_AS_FS, AsFSTask },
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
            .cpio => |t| try execCpio(system, jc, alloc, t),
            .uncpio => |t| try execUncpio(system, jc, alloc, t),
            .merge => |t| try execMerge(system, jc, alloc, t),
            .as_fs => |t| try execAsFS(system, jc, alloc, t),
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
        try validateParams(task.params);
        var b = want.Build.init(system, jc.*, state.allocator(), task.srcfs, task.query, task.publish == 1, task.params, task.metadata);
        const out = try b.run();
        const av = try system.makeAnyValue(want.Output, jc.io, out);
        if (!out.all_ok) return .{ .err = av };
        // A publish build's sinks have side effects, so it is never cached.
        // Otherwise a non-hermetic subtree normally marks the build
        // do_not_cache; ALLOW_NON_HERMETIC drops that mark so the build result
        // stays cacheable even when a child read a cache mount.
        return .{ .ok = .{ .value = av, .do_not_cache = task.publish == 1 or (out.do_not_cache and !exec_root.ALLOW_NON_HERMETIC) } };
    }

    /// execSink runs one unit wantfile's sink: it interns this job's jobs
    /// port, a fresh internet capability, and one HTTP client per granted HTTP
    /// spec; builds the SinkCtx carrying the target's do output as `input` and
    /// the granted parameters as `env`; and applies the sink proc to it on the
    /// shared mvm executor, in-process (no mvm.apply child). The internet and
    /// HTTP ports are dropped as soon as the proc returns, so the capabilities
    /// cannot leak past this op. The successful result is marked do_not_cache:
    /// a sink has side effects, so the cache must never serve it.
    pub fn execSink(self: *Executor, system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: SinkTask) !sys.Result {
        const io = jc.io;
        const ro = jc.store.ro();
        const wo = jc.store.wo();

        const internet = try system.add_port(.{ .internet = {} });
        defer system.drop_port(internet);
        const sys_port = sys.System.MycPort{ .token = 0 };

        // Read the granted parameters. Secret entries are already typed port
        // AnyValues; HTTP entries carry a ClientSpec that becomes a typed
        // http.Client port below.
        const task_entries = try myccanon.nsList(io, ro, alloc, task.env);
        defer alloc.free(task_entries);
        var http_count: usize = 0;
        for (task_entries) |e| {
            if (e.value._type.type2.code != .PORT) http_count += 1;
        }

        // One HTTP client capability per granted spec. The clients borrow the
        // single std.http.Client below (the connection pool is keyed by host,
        // so one client serves them all) and each allows a set of URL
        // prefixes, so a sink can only reach the hosts it was granted.
        var client = std.http.Client{ .allocator = jc.allocator, .io = io };
        defer client.deinit();
        const clients = try alloc.alloc(sys.HTTPClient, http_count);
        var http_tokens = try alloc.alloc(sys.System.MycPort, http_count);
        var started: usize = 0;
        errdefer for (http_tokens[0..started]) |t| system.drop_port(t);
        const env_entries = try alloc.alloc(myccanon.NSEntry, task_entries.len);
        var http_i: usize = 0;
        for (task_entries, 0..) |entry, i| {
            if (entry.value._type.type2.code == .PORT) {
                env_entries[i] = entry;
                continue;
            }
            const spec = try system.unwrapAnyValue(sys.http.ClientSpec, io, alloc, entry.value);
            const prefixes = try resolvePrefixes(alloc, spec.allowed_prefixes, spec.parameters);
            clients[http_i] = .{ .client = &client, .prefixes = prefixes, .headers = spec.headers, .parameters = spec.parameters };
            http_tokens[http_i] = try system.add_port(.{ .http_client = &clients[http_i] });
            started = http_i + 1;
            const http_port = exec_root.HttpPort{ .token = http_tokens[http_i].token };
            env_entries[i] = .{
                .key = entry.key,
                .value = try system.makeAnyValue(exec_root.HttpPort, io, http_port),
            };
            http_i += 1;
        }
        defer for (http_tokens) |t| system.drop_port(t);
        const env = try myccanon.makeNS(io, wo, env_entries);

        const ctx = want.SinkCtx{
            .jobs = .{ .token = sys_port.token },
            .input = task.input,
            .internet = internet,
            .env = env,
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

    /// resolvePrefixes applies the spec's parameters to each allowed prefix,
    /// so a prefix may name a placeholder the request URL also names. The
    /// resolved prefixes are allocated from `alloc` (the sink's arena) and
    /// live as long as the client.
    fn resolvePrefixes(
        alloc: std.mem.Allocator,
        prefixes: []const []const u8,
        params: []const sys.http.Parameter,
    ) ![]const []const u8 {
        if (params.len == 0) return prefixes;
        var out = std.array_list.Managed([]const u8).init(alloc);
        errdefer out.deinit();
        for (prefixes) |prefix| {
            try out.append(try sys.http.applyParameters(alloc, prefix, params));
        }
        return out.toOwnedSlice();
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
        const seg = try task.segment.addPrefix(alloc, task.path);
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
        return .{ .ok = .{ .value = try system.makeAnyValue(want.Planner.Plan, jc.io, plan), .do_not_cache = planner.do_not_cache and !exec_root.ALLOW_NON_HERMETIC } };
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
        var w = try wantfs.Writer.init(alloc, jc.store.wo());
        defer w.deinit();
        const seg = try (try w.flush(io)).clone(w.allocator);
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
        var w = try wantfs.Writer.init(alloc, jc.store.wo());
        defer w.deinit();

        while (try it.next(io)) |entry| {
            if (!task.paths.contains(entry.key.path)) continue;
            try w.push(io, entry);
        }

        const seg = try (try w.flush(io)).clone(w.allocator);
        return .{ .ok = .{ .value = try system.makeAnyValue(wantfs.Segment, jc.io, seg) } };
    }

    /// execFile returns a single-file filesystem holding `task.data` with
    /// `task.mode`: one info entry plus the data's extents at the root, the
    /// flat single-file shape want.pick yields for a file and the shape a
    /// .want target's whole result takes. The data is posted as extents, so
    /// nothing is copied once it is in the store.
    pub fn execFile(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: FileTask) !sys.Result {
        var w = try wantfs.Writer.init(alloc, jc.store.wo());
        defer w.deinit();
        try w.putFile(jc.io, "", task.mode, task.data);
        const seg = try (try w.flush(jc.io)).clone(w.allocator);
        return .{ .ok = .{ .value = try system.makeAnyValue(wantfs.Segment, jc.io, seg) } };
    }

    /// execCpio serializes a tree-shaped Segment into an uncompressed `newc`
    /// CPIO archive, the Linux initramfs format, and returns it as a flat
    /// single-file Segment. wantfs records a directory as a path with a
    /// trailing slash and a file as an info entry followed by its extents, so
    /// the iterator yields each path's entries contiguously; the op
    /// accumulates them per path and emits one archive entry.
    ///
    /// Parent directories that the tree does not record explicitly are
    /// synthesized with mode 0755, because the kernel's initramfs unpacker
    /// requires a file's directory to exist before it creates the file. Device
    /// nodes lose their major/minor (wantfs.Info records only a mode), so they
    /// are emitted with rdev 0; the guest's devtmpfs normally supplies them.
    pub fn execCpio(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: CpioTask) !sys.Result {
        const io = jc.io;
        const ro = jc.store.ro();

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var encoder = cpio.Encoder.init(&out.writer);

        // seen_dirs holds the directories already emitted (explicitly or
        // synthesized) so a parent is written once. The iterator reuses its
        // path buffer, so every retained path is copied into `alloc`.
        var seen_dirs = std.StringHashMap(void).init(alloc);
        defer seen_dirs.deinit();

        var cur_path: []const u8 = "";
        var cur_mode: u32 = 0;
        var cur_extents: std.ArrayList(wantfs.Extent) = .empty;
        defer cur_extents.deinit(alloc);
        var have_path = false;

        var it = try wantfs.Iter.init(io, alloc, ro, task.root, .{});
        defer it.deinit();

        while (try it.next(io)) |entry| {
            if (!have_path or !std.mem.eql(u8, entry.key.path, cur_path)) {
                if (have_path) {
                    try emitCpioEntry(&encoder, io, ro, alloc, &seen_dirs, cur_path, cur_mode, cur_extents.items);
                }
                cur_path = try alloc.dupe(u8, entry.key.path);
                cur_mode = 0;
                cur_extents.clearRetainingCapacity();
                have_path = true;
            }
            switch (entry.value) {
                .info => |info| cur_mode = info.mode,
                .extent => |ext| try cur_extents.append(alloc, ext),
            }
        }
        if (have_path) {
            try emitCpioEntry(&encoder, io, ro, alloc, &seen_dirs, cur_path, cur_mode, cur_extents.items);
        }
        try encoder.finish();

        var w = try wantfs.Writer.init(alloc, jc.store.wo());
        defer w.deinit();
        try w.putFile(io, "", 0o100644, out.written());
        const seg = try (try w.flush(io)).clone(w.allocator);
        return .{ .ok = .{ .value = try system.makeAnyValue(wantfs.Segment, io, seg) } };
    }

    /// execUncpio expands an uncompressed `newc` CPIO archive back into a
    /// tree-shaped Segment, the inverse of execCpio. CPIO paths have no
    /// trailing slash and its entry order need not match wantfs order, so the
    /// op normalizes names (strip a leading "./" or "/", and a directory
    /// gains the trailing slash wantfs expects) and buffers through
    /// UnorderedWriter, which sorts on flush. Device major/minor are lost
    /// (wantfs.Info records only a mode); the guest's devtmpfs supplies them.
    pub fn execUncpio(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: UncpioTask) !sys.Result {
        const io = jc.io;
        const bytes = try wantfs.readFileAlloc(io, alloc, jc.store.ro(), task.root, "");
        defer alloc.free(bytes);

        var uw = wantfs.UnorderedWriter.init(alloc, jc.store.wo());
        defer uw.deinit();

        var decoder = cpio.Decoder.init(bytes);
        while (try decoder.next()) |entry| {
            const name = normalizeCpioName(entry.name);
            if (name.len == 0 or std.mem.eql(u8, name, ".")) continue;
            switch (entry.kind) {
                .directory => {
                    const path = try std.fmt.allocPrint(alloc, "{s}/", .{name});
                    try uw.startFile(io, path, cpio.encodeMode(.directory, entry.perms));
                },
                .file => try uw.putFile(io, name, cpio.encodeMode(.file, entry.perms), entry.data),
                .symlink => try uw.putFile(io, name, cpio.encodeMode(.symlink, entry.perms), entry.data),
                .char_device, .block_device, .fifo, .socket => try uw.startFile(io, name, cpio.encodeMode(entry.kind, entry.perms)),
            }
        }
        const seg = try uw.flush(io);
        return .{ .ok = .{ .value = try system.makeAnyValue(wantfs.Segment, io, seg) } };
    }

    /// execMerge overlays tree Segments in order, later roots winning whole
    /// paths. It buffers each path's winning info and extents in a map (a
    /// later root's info entry for a path resets that path's extents, so an
    /// override never splices into the file it replaces), then writes them
    /// through UnorderedWriter, which restores wantfs order and references the
    /// already-posted extent blobs unchanged.
    pub fn execMerge(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: MergeTask) !sys.Result {
        const io = jc.io;
        const ro = jc.store.ro();

        const PathData = struct {
            mode: u32,
            extents: std.ArrayList(wantfs.Extent) = .empty,
        };
        // Keys are copied into `alloc`; the iterator reuses its path buffer.
        var by_path = std.StringHashMap(PathData).init(alloc);
        defer by_path.deinit();

        for (task.roots) |root| {
            var it = try wantfs.Iter.init(io, alloc, ro, root, .{});
            defer it.deinit();
            var cur: []const u8 = "";
            while (try it.next(io)) |entry| {
                switch (entry.value) {
                    .info => |info| {
                        const gop = try by_path.getOrPut(entry.key.path);
                        if (gop.found_existing) {
                            gop.value_ptr.extents.clearRetainingCapacity();
                        } else {
                            gop.key_ptr.* = try alloc.dupe(u8, entry.key.path);
                            gop.value_ptr.* = .{ .mode = info.mode };
                        }
                        gop.value_ptr.mode = info.mode;
                        cur = gop.key_ptr.*;
                    },
                    .extent => |ext| {
                        const pd = by_path.getPtr(cur) orelse continue;
                        try pd.extents.append(alloc, ext);
                    },
                }
            }
        }

        var uw = wantfs.UnorderedWriter.init(alloc, jc.store.wo());
        defer uw.deinit();
        var it = by_path.iterator();
        while (it.next()) |kv| {
            const path = kv.key_ptr.*;
            const pd = kv.value_ptr.*;
            try uw.startFile(io, path, pd.mode);
            var end_at: u64 = 0;
            for (pd.extents.items) |ext| {
                end_at += ext.len;
                try uw.push(io, .{ .key = .{ .path = path, .end_at = end_at }, .value = .{ .extent = ext } });
            }
        }
        const seg = try uw.flush(io);
        return .{ .ok = .{ .value = try system.makeAnyValue(wantfs.Segment, io, seg) } };
    }

    /// execAsFS turns an arbitrary AnyValue into a filesystem manifest through
    /// publish.FSWriter: the value's closure is pulled into this store, its
    /// canonical bytes become the file "0", and every blob it references
    /// becomes a "b/<hex-cid>" file. The result is the manifest's Segment.
    pub fn execAsFS(system: *sys.System, jc: *sys.Ctx, alloc: std.mem.Allocator, task: AsFSTask) !sys.Result {
        const io = jc.io;
        var fsw = try publish_lib.FSWriter.init(alloc, jc.store.wo());
        defer fsw.deinit();
        const root = try fsw.pull(io, jc.store.ro(), task.value);
        // The Root's Segment paths are already owned by `alloc` (the job
        // arena), so no clone is needed here.
        return .{ .ok = .{ .value = try system.makeAnyValue(wantfs.Segment, io, root.segment()) } };
    }
};

/// normalizeCpioName strips a leading "./" (repeatedly) and any leading "/"
/// from a CPIO entry name, so "./bin", "bin", and "/bin" all become "bin".
fn normalizeCpioName(name: []const u8) []const u8 {
    var n = name;
    while (std.mem.startsWith(u8, n, "./")) n = n[2..];
    return std.mem.trimStart(u8, n, "/");
}

/// emitCpioEntry writes one archive entry for a wantfs path. A directory is a
/// wantfs path with a trailing slash; a file or symlink carries its bytes in
/// `extents` (for a symlink, the link target). Missing parents are synthesized
/// before the entry so the kernel's unpacker always finds the directory.
fn emitCpioEntry(
    encoder: *cpio.Encoder,
    io: std.Io,
    ro: stores.RO,
    alloc: std.mem.Allocator,
    seen_dirs: *std.StringHashMap(void),
    raw_path: []const u8,
    mode: u32,
    extents: []const wantfs.Extent,
) !void {
    const is_dir_path = std.mem.endsWith(u8, raw_path, "/");
    const path = if (is_dir_path) raw_path[0 .. raw_path.len - 1] else raw_path;
    if (path.len == 0) return;

    try ensureCpioParents(encoder, alloc, seen_dirs, path);

    const kind: cpio.Kind = if (is_dir_path)
        .directory
    else
        cpio.kindOf(mode) catch .file;

    switch (kind) {
        .directory => {
            try encoder.addDirectory(path, permsOrDefault(mode, 0o755));
            try seen_dirs.put(try alloc.dupe(u8, path), {});
        },
        .file => try encoder.addFile(path, try readExtents(io, ro, alloc, extents), permsOrDefault(mode, 0o644)),
        .symlink => try encoder.addSymlink(path, try readExtents(io, ro, alloc, extents)),
        .char_device, .block_device, .fifo, .socket => try encoder.add(.{
            .name = path,
            .kind = kind,
            .perms = permsOrDefault(mode, 0o644),
        }),
    }
}

/// ensureCpioParents emits an archive entry for every unemitted ancestor
/// directory of `path`, shallowest first, each with mode 0755.
fn ensureCpioParents(
    encoder: *cpio.Encoder,
    alloc: std.mem.Allocator,
    seen_dirs: *std.StringHashMap(void),
    path: []const u8,
) !void {
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] != '/') continue;
        const parent = path[0..i];
        if (seen_dirs.contains(parent)) continue;
        try encoder.addDirectory(parent, 0o755);
        try seen_dirs.put(try alloc.dupe(u8, parent), {});
    }
}

/// permsOrDefault returns `mode`'s permission bits, or `default` when they are
/// all zero (a tar-style entry that records only its type).
fn permsOrDefault(mode: u32, default: u32) u32 {
    const perms = mode & 0o7777;
    return if (perms == 0) default else perms;
}

/// readExtents concatenates an entry's extent blobs into one owned buffer.
fn readExtents(io: std.Io, ro: stores.RO, alloc: std.mem.Allocator, extents: []const wantfs.Extent) ![]u8 {
    var total: usize = 0;
    for (extents) |ext| total += @intCast(ext.len);
    const data = try alloc.alloc(u8, total);
    var off: usize = 0;
    for (extents) |ext| {
        const n: usize = @intCast(ext.len);
        const got = try ro.get(io, ext.ref, data[off .. off + n]);
        if (got != n) return error.InvalidLoadSize;
        off += n;
    }
    return data;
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
    _ = @import("arena.zig");
    _ = @import("want_test.zig");
}
