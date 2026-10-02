const std = @import("std");
const ordered = @import("ordered");
const stores = @import("stores");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const lmdb = @import("lmdb");
const git = @import("git");

const jobm = @import("job.zig");
const Job = jobm.Job;
const Task = jobm.Task;
const Result = jobm.Result;

const JobQueue = @import("jobqueue.zig").JobQueue;

const Resources = @import("resource.zig").Resources;
const systemLimit = @import("resource.zig").systemLimit;
const cpu_per_core = @import("resource.zig").cpu_per_core;
const CachedFS = @import("cachedfs.zig").CachedFS;

/// workerCount is the job pool's ceiling: one worker per core of the system's
/// CPU budget, clamped so a small budget still makes progress and a large one
/// does not reserve a stack per core for idle workers. The caller sets the
/// budget as Config.limits at init.
fn workerCount(limits: Resources) usize {
    const cores: usize = @intCast(limits.cpu / cpu_per_core);
    return std.math.clamp(cores, 2, 32);
}

test "workerCount sizes the pool from the cpu budget" {
    // No budget still gets the floor of two workers; each core adds one.
    try std.testing.expectEqual(@as(usize, 2), workerCount(.{}));
    try std.testing.expectEqual(@as(usize, 2), workerCount(.{ .cpu = 2 * cpu_per_core }));
    try std.testing.expectEqual(@as(usize, 8), workerCount(.{ .cpu = 8 * cpu_per_core }));
    // A huge budget is capped: idle workers cost a stack each.
    try std.testing.expectEqual(@as(usize, 32), workerCount(.{ .cpu = 64 * cpu_per_core }));
}

const btree_branching_factor = 8;

const Ctx = @import("ctx.zig");

/// Executor is the vtable System drives: how a System opens its executor
/// state, closes it, and runs tasks. `userdata` names the implementation's
/// state; the built-in implementation is exec.Executor (see its create).
pub const Executor = struct {
    userdata: *anyopaque,
    init: *const fn (userdata: *anyopaque, dir: std.Io.Dir, lmdb_env: lmdb.Environment) anyerror!void,
    deinit: *const fn (userdata: *anyopaque) void,
    exec: *const fn (userdata: *anyopaque, ctx: *Ctx, task: Task) anyerror!jobm.Result,
};

/// Config tunes a System's behavior.
pub const Config = struct {
    /// db_sync forces each LMDB commit to be fsynced to disk. initTest turns
    /// it off: test caches need not survive a crash.
    db_sync: bool = true,
    /// limits are the defaults for root jobs: the job pool runs one worker per
    /// CPU core of `limits.cpu`, and a root job spawned without an explicit
    /// ceiling gets its resource set from `limits` (see spawn). Required: the
    /// caller decides the machine budget, commonly sys.systemLimit().
    limits: Resources,
};

// System manages all the jobs running in the build system.
pub const System = struct {
    io: std.Io = undefined,
    alloc: std.mem.Allocator = undefined,
    state_dir: std.Io.Dir,
    execs: Executor,
    /// limits is Config.limits, kept on the System so spawn and loadRootJob
    /// can reach the configured defaults.
    limits: Resources,
    /// jobs is the admission queue every started job runs through: the pool is
    /// bounded, jobs queue behind it, and waits run queued work (jobqueue.zig).
    jobs: JobQueue,
    lock: std.Io.RwLock = .init,
    fsstore: *CachedFS,
    lmdb_env: lmdb.Environment,
    /// import_cache is the shared, persistent importer cache. It lives in a
    /// named LMDB database (a second table) in the same environment as the
    /// executor cache, so imported file extents survive across sessions.
    import_cache: wantfs.Importer.Cache,
    /// git_import_cache is the shared, persistent git blob cache. It lives in
    /// its own named LMDB database in the same environment, keyed by Git
    /// object ID, so imported blob extents survive across sessions.
    git_import_cache: wantfs.GitImporter.Cache,
    /// type_ctx caches mycelium type descriptors for the System's store: a
    /// marshaled type's descriptor closure is derived and posted once per
    /// process instead of once per value (see zigcelium.Ctx).
    type_ctx: zigcelium.Ctx,
    /// non_hermetic records root jobs (by FQJobID) whose subtree ran a task
    /// that reads state outside the content-addressed store (a cache mount).
    /// A build that did so must not have its result cached: a later run of the
    /// same task could observe different state. Guarded by `lock`.
    non_hermetic: std.AutoHashMapUnmanaged(FQJobID, void) = .{},

    root_job_cache: RootJobMap,
    op_names: std.AutoHashMapUnmanaged(myc.String, []const u8) = .{},
    ports: PortHM,

    pub const MycPort = myc.Port(void, void);
    const PortHM = std.AutoHashMap(MycPort, Capability);

    /// initTest initializes a System for tests: unlike `init`, LMDB commits
    /// are not fsynced (cfg.db_sync false). Tests create many short-lived
    /// Systems whose cache writes need not survive a crash, so the per-commit
    /// fsync is pure overhead. The allocator and io are the test runner's, and
    /// the limits default to the host's systemLimit; a test that needs a
    /// tighter ceiling spawns with spawnWithLimit.
    pub inline fn initTest(state_dir: std.Io.Dir, execs: Executor) !System {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        return init(allocator, io, state_dir, execs, .{ .db_sync = false, .limits = try systemLimit() });
    }

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        state_dir: std.Io.Dir,
        execs: Executor,
        cfg: Config,
    ) !System {
        try state_dir.createDirPath(io, "blob");
        const blob_dir = try state_dir.openDir(io, "blob", .{});

        const fsstore = try allocator.create(CachedFS);
        errdefer allocator.destroy(fsstore);
        fsstore.* = CachedFS.init(allocator, blob_dir);
        fsstore.link();

        // Open the persistent task cache at {state_dir}/want.db.
        try state_dir.createDirPath(io, "want.db");
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path_len = try std.Io.Dir.realPath(state_dir, io, &path_buf);
        const path = path_buf[0..path_len];
        var db_path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const db_path = try std.fmt.bufPrint(&db_path_buf, "{s}/want.db", .{path});
        db_path_buf[db_path.len] = 0;

        // Open the exec state dir at {state_dir}/exec. Sub-executors each
        // get their own directory beneath it.
        try state_dir.createDirPath(io, "exec");
        const exec_dir = try state_dir.openDir(io, "exec", .{});

        // The map must fit the task cache, filesystem importer cache, and git
        // importer caches (blob extents, commit roots, and parsed trees)
        // together. LMDB cannot grow it on its own, and a full map makes a
        // write transaction's commit fail with MDB_MAP_FULL.
        const lmdb_env = try lmdb.Environment.init(@ptrCast(db_path.ptr), .{
            .max_dbs = 4,
            .map_size = 1 << 30,
            .no_sync = !cfg.db_sync,
        });
        try execs.init(execs.userdata, exec_dir, lmdb_env);
        errdefer execs.deinit(execs.userdata);
        const import_cache = try wantfs.Importer.Cache.init(lmdb_env);
        const git_import_cache = try wantfs.GitImporter.Cache.init(lmdb_env);
        const type_ctx = zigcelium.Ctx.init(allocator, fsstore.rw().wo());
        var jobs = try JobQueue.init(io, allocator, workerCount(cfg.limits));
        errdefer jobs.deinit();
        var self = System{
            .io = io,
            .alloc = allocator,
            .execs = execs,
            .limits = cfg.limits,
            .state_dir = state_dir,

            .jobs = jobs,
            .fsstore = fsstore,
            .lmdb_env = lmdb_env,
            .import_cache = import_cache,
            .git_import_cache = git_import_cache,
            .type_ctx = type_ctx,
            .root_job_cache = RootJobMap.init(allocator),
            .ports = PortHM.init(allocator),
            .op_names = .{},
        };
        try self.state_dir.createDirPath(self.io, "root_job");
        return self;
    }

    pub fn deinit(self: *System) void {
        // Cancel every root job's subtree, then stop the pool: a worker must
        // not pop, run, or finish a job after the job is destroyed.
        self.lock.lockUncancelable(self.io);
        self.cancelRootJobsLocked();
        self.lock.unlock(self.io);

        self.jobs.deinit();

        self.lock.lockUncancelable(self.io);
        self.deinitLocked();
        self.lock.unlock(self.io);

        self.execs.deinit(self.execs.userdata);
        self.fsstore.deinit(self.io);
        self.alloc.destroy(self.fsstore);
    }

    /// cancelRootJobsLocked cancels every root job (and so its subtree).
    /// Called with `lock` held.
    fn cancelRootJobsLocked(self: *System) void {
        var jit = self.root_job_cache.iterator() catch return;
        defer jit.deinit();
        while (jit.next() catch null) |entry| entry.value.cancel();
    }

    /// deinitLocked destroys the root jobs and frees the system's maps and
    /// caches. Called with `lock` held.
    fn deinitLocked(self: *System) void {
        var jit = self.root_job_cache.iterator() catch return;
        defer jit.deinit();
        while (jit.next() catch null) |entry| {
            const job = entry.value;
            job.deinit();
            self.alloc.destroy(job);
        }
        self.root_job_cache.deinit();

        var oit = self.op_names.iterator();
        while (oit.next()) |entry| {
            self.alloc.free(entry.value_ptr.*);
        }
        self.op_names.deinit(self.alloc);

        var pit = self.ports.iterator();
        while (pit.next()) |entry| {
            // host ports, secrets, and secrets maps carry system-owned copies
            // (see add_port); anything still registered is freed with the
            // system. Ports already dropped were freed by drop_port.
            switch (entry.value_ptr.*) {
                .host_ro, .host_rw, .secret => |bytes| self.alloc.free(bytes),
                .secrets => |m| self.deinitSecrets(m),
                else => {},
            }
        }
        self.ports.deinit();
        self.import_cache.deinit();
        self.git_import_cache.deinit();
        self.type_ctx.deinit();
        self.non_hermetic.deinit(self.alloc);
    }

    pub fn intern_opname(self: *System, ro: stores.RO, task: Task) !void {
        if (self.op_names.contains(task.op_name)) return;

        const op_name = try self.alloc.alloc(u8, task.op_name.len);
        errdefer self.alloc.free(op_name);

        const n = try ro.get(self.io, task.op_name.ref.cid, op_name);
        if (n != task.op_name.len) return error.InvalidStringLength;
        try self.op_names.put(self.alloc, task.op_name, op_name);
    }

    // dirImporter builds an Importer rooted at `dir`, sharing the system's
    // persistent importer cache and blob store. `filter` is an optional path
    // predicate applied during walks (e.g. the worktree's `.wantignore`); it is
    // borrowed and must outlive the returned importer. `dir` is likewise
    // borrowed: the caller must keep the handle open for as long as the
    // importer is used.
    pub fn dirImporter(self: *System, dir: std.Io.Dir, filter: ?wantfs.Importer.Filter) !wantfs.Importer {
        return wantfs.Importer.init(self.io, &self.import_cache, self.fsstore.rw().wo(), dir, filter);
    }

    // gitImporter builds a GitImporter for the repository rooted at `dir`,
    // sharing the system's persistent git blob cache and blob store. `dir` must
    // contain `.git`; the caller must keep the handle open for as long as the
    // returned importer is used.
    pub fn gitImporter(self: *System, dir: std.Io.Dir) !wantfs.GitImporter {
        const repo = try git.Repo.open(dir, self.io);
        return wantfs.GitImporter.init(repo, &self.git_import_cache, self.fsstore.rw().wo());
    }

    /// makeAnyValue marshals `x` and wraps it in an AnyValue, using the
    /// System's shared type-descriptor cache: a type's descriptor closure is
    /// derived and posted once per process instead of once per value. The
    /// value and its descriptors are posted to the System's store.
    pub fn makeAnyValue(self: *System, comptime T: type, io: std.Io, x: T) !myc.AnyValue {
        return zigcelium.makeAnyValueCtx(&self.type_ctx, T, io, x);
    }

    /// unwrapAnyValue loads and unwraps an AnyValue the System's store holds,
    /// using the shared type-descriptor cache.
    pub fn unwrapAnyValue(self: *System, comptime T: type, io: std.Io, alloc: std.mem.Allocator, at: myc.AnyValue) !T {
        return zigcelium.unwrapAnyValueCtx(&self.type_ctx, T, io, alloc, self.fsstore.rw().ro(), at);
    }

    /// markNonHermetic records that the root job `fqid` ran a task whose
    /// result depends on state outside the store (a cache mount), so a result
    /// derived from its subtree must not be cached.
    pub fn markNonHermetic(self: *System, fqid: FQJobID) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.non_hermetic.put(self.alloc, fqid, {}) catch {};
    }

    /// hasNonHermetic reports whether the root job `fqid`'s subtree ran a
    /// non-hermetic task.
    pub fn hasNonHermetic(self: *System, fqid: FQJobID) bool {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return self.non_hermetic.contains(fqid);
    }

    // spawn spawns a root job under the system's default limits (System.limits)
    // and returns it.
    pub fn spawn(self: *System, ro: stores.RO, task: Task) !struct { FQJobID, *Job } {
        try zigcelium.sync(Task, self.io, self.alloc, ro, self.fsstore.rw().wo(), task);
        return _spawn(self, null, self.fsstore.rw().ro(), task, self.limits);
    }

    // spawnWithLimit spawns a root job with an explicit resource ceiling,
    // overriding the system default. Tests that need a tighter ceiling than
    // the host's use it; production callers should spawn under System.limits.
    pub fn spawnWithLimit(self: *System, ro: stores.RO, task: Task, limit: Resources) !struct { FQJobID, *Job } {
        try zigcelium.sync(Task, self.io, self.alloc, ro, self.fsstore.rw().wo(), task);
        return _spawn(self, null, self.fsstore.rw().ro(), task, limit);
    }

    pub fn _spawn(self: *System, parent: ?*Job, ro: stores.RO, task: Task, limit: Resources) !struct { FQJobID, *Job } {
        // A child may not exceed its parent's ceiling.
        if (parent) |p| {
            if (limit.memory > p.limit.memory) return error.ResourceLimitExceeded;
            if (limit.cpu > p.limit.cpu) return error.ResourceLimitExceeded;
        }

        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        try self.intern_opname(ro, task);
        const fqid = FQJobID.init(self.io);

        const hex_name = fqid.toString();

        var job_path_buf: [4 + 32 + 1]u8 = undefined;
        const job_path = try std.fmt.bufPrint(&job_path_buf, "job/{s}", .{hex_name[0..]});
        try self.state_dir.createDirPath(self.io, job_path);
        const job_dir = try self.state_dir.openDir(self.io, job_path, .{ .iterate = true });
        errdefer job_dir.close(self.io);

        if (parent) |p| {
            var parent_path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const parent_path_len = try std.Io.Dir.realPath(p.dir, self.io, &parent_path_buf);
            const parent_path = parent_path_buf[0..parent_path_len];

            var parent_link_buf: [4 + 32 + 7 + 1]u8 = undefined;
            const parent_link = try std.fmt.bufPrint(&parent_link_buf, "job/{s}/parent", .{hex_name[0..]});
            try self.state_dir.symLink(self.io, parent_path, parent_link, .{ .is_directory = true });

            var children_buf: [4096]u8 = undefined;
            const existing = p.dir.readFile(self.io, "children", &children_buf) catch &.{};
            const offset = existing.len;
            const id_bytes = std.mem.asBytes(&fqid);
            @memcpy(children_buf[offset .. offset + id_bytes.len], id_bytes);
            try p.dir.writeFile(self.io, .{ .sub_path = "children", .data = children_buf[0 .. offset + id_bytes.len] });
        } else {
            var link_path_buf: [9 + 32 + 1]u8 = undefined;
            const link_path = try std.fmt.bufPrint(&link_path_buf, "root_job/{s}", .{hex_name[0..]});
            var target_buf: [7 + 32 + 1]u8 = undefined;
            const target = try std.fmt.bufPrint(&target_buf, "../job/{s}", .{hex_name[0..]});
            try self.state_dir.symLink(self.io, target, link_path, .{ .is_directory = true });
        }

        const root_job = try self.alloc.create(Job);
        root_job.* = try Job.init(self, parent, job_dir, ro, task, fqid, limit);
        errdefer root_job.deinit();
        if (parent == null) {
            try self.root_job_cache.put(fqid, root_job);
            try root_job.start();
        }
        return .{ fqid, root_job };
    }

    // listRootJobs lists all of the root jobs. Only their IDs are returned;
    // individual jobs are loaded into the cache lazily on access.
    pub fn listRootJobs(self: *System, alloc: std.mem.Allocator) ![]FQJobID {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);

        var list = std.ArrayList(FQJobID).empty;
        defer list.deinit(alloc);

        // Include IDs already in the cache (jobs spawned this session).
        var it = self.root_job_cache.iterator() catch return error.Invalid;
        defer it.deinit();
        while (try it.next()) |entry| {
            try list.append(alloc, entry.key);
        }

        // Scan the on-disk root_job directory for jobs not yet cached.
        const root_job_dir = self.state_dir.openDir(self.io, "root_job", .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound) return list.toOwnedSlice(alloc);
            return err;
        };
        defer root_job_dir.close(self.io);

        var dit = root_job_dir.iterate();
        while (try dit.next(self.io)) |entry| {
            if (entry.kind != .sym_link and entry.kind != .directory) continue;
            const fqid = parseFQJobID(entry.name) catch continue;
            if (self.root_job_cache.contains(fqid)) continue;
            try list.append(alloc, fqid);
        }

        return list.toOwnedSlice(alloc);
    }

    pub fn getRootJob(self: *System, id: FQJobID) !*Job {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        if (self.root_job_cache.get(id)) |pjob| return pjob.*;
        return try self.loadRootJob(id);
    }

    // loadRootJob loads a single root job from disk into the cache on demand.
    fn loadRootJob(self: *System, id: FQJobID) !*Job {
        const hex = id.toString();
        var root_path_buf: [9 + 32 + 1]u8 = undefined;
        const root_path = try std.fmt.bufPrint(&root_path_buf, "root_job/{s}", .{hex[0..]});
        const sub_dir = self.state_dir.openDir(self.io, root_path, .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound) return error.RootJobNotFound;
            return err;
        };
        errdefer sub_dir.close(self.io);

        const root_job = try self.alloc.create(Job);
        errdefer self.alloc.destroy(root_job);

        root_job.* = try Job.initDone(self, sub_dir, id, self.limits);
        try self.root_job_cache.put(id, root_job);
        return root_job;
    }

    /// add_port adds a port to the system.
    /// Ports give access to additional resources on the host. Variants that
    /// carry host-side data (host paths, secrets, and secrets maps) are copied
    /// into system memory, so the caller's buffers are borrowed only for the
    /// call; the copies live outside the store and are freed by drop_port or
    /// by deinit. `sys` is the canonical token 0 and is not stored.
    pub fn add_port(self: *System, port: Capability) !MycPort {
        if (port == .sys) {
            return .{ .token = 0 };
        }
        var ret: MycPort = .{ .token = 0 };
        try self.io.randomSecure(std.mem.asBytes(&ret));
        const port2: Capability = switch (port) {
            .host_ro => |p| .{ .host_ro = try self.alloc.dupe(u8, p) },
            .host_rw => |p| .{ .host_rw = try self.alloc.dupe(u8, p) },
            .secret => |s| .{ .secret = try self.alloc.dupe(u8, s) },
            .secrets => |m| .{ .secrets = try self.internSecrets(m) },
            else => port,
        };
        // The map put is the last failure point: free the copied host data if
        // it fails, so a failed add_port never leaks.
        errdefer switch (port2) {
            .host_ro, .host_rw, .secret => |bytes| self.alloc.free(bytes),
            .secrets => |m| self.deinitSecrets(m),
            else => {},
        };
        try self.ports.put(ret, port2);
        return ret;
    }

    /// internSecrets copies `secrets` into system memory: the map itself plus
    /// every key and value. The copy is owned by the port and freed by
    /// drop_port (or deinit). The caller's map is left untouched.
    fn internSecrets(self: *System, secrets: std.StringHashMap([]const u8)) !std.StringHashMap([]const u8) {
        var internal = std.StringHashMap([]const u8).init(self.alloc);
        errdefer self.deinitSecrets(internal);
        var it = secrets.iterator();
        while (it.next()) |entry| {
            const key = try self.alloc.dupe(u8, entry.key_ptr.*);
            errdefer self.alloc.free(key);
            const value = try self.alloc.dupe(u8, entry.value_ptr.*);
            errdefer self.alloc.free(value);
            try internal.put(key, value);
        }
        return internal;
    }

    /// deinitSecrets frees an interned secrets map: every key and value, then
    /// the map's own storage.
    fn deinitSecrets(self: *System, secrets: std.StringHashMap([]const u8)) void {
        var m = secrets;
        var it = m.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            self.alloc.free(entry.value_ptr.*);
        }
        m.deinit();
    }

    pub fn get_port(self: System, port: MycPort) ?Capability {
        if (port.token == 0) {
            return .sys;
        }
        return self.ports.get(port);
    }

    /// drop_port removes a port from the system, freeing the host data the
    /// capability owns (host paths, secrets, and secrets maps are copied by
    /// add_port). Unknown tokens and the canonical sys port are ignored.
    pub fn drop_port(self: *System, x: MycPort) void {
        if (self.get_port(x)) |port| {
            switch (port) {
                .host_ro, .host_rw, .secret => |bytes| self.alloc.free(bytes),
                .secrets => |m| self.deinitSecrets(m),
                else => {},
            }
            _ = self.ports.remove(x);
        }
    }
};

/// Capability represents access to an external resource.
/// The System can intern ports representing resources
/// and return myc.Port's as tokens.
/// myc.Ports can be included arbitrarily in task data.
///
/// The stdio variants carry pointers to std.Io.Reader/Writer interfaces that
/// are embedded in std.Io.File.Reader/File.Writer values owned by the caller.
/// The caller must keep those values alive (and unmoved) for as long as the
/// port is used; the port itself owns nothing. Consumers that need the
/// underlying std.Io.File (fd/tty) recover it from the interface the same way
/// std's File vtable functions recover their concrete type.
pub const Capability = union(enum) {
    sys,
    /// stdin is the stream a job reads input from.
    stdin: *std.Io.Reader,
    /// stdout is the stream a job writes output to.
    stdout: *std.Io.Writer,
    /// stderr is the stream a job writes diagnostics to.
    stderr: *std.Io.Writer,
    host_ro: []const u8,
    host_rw: []const u8,
    /// internet grants the capability to reach the internet: a container tun
    /// whose backend names this port may proxy flows to host sockets. It is
    /// void; holding the token is the whole capability.
    internet,
    /// secret is an opaque credential value. Holding the token is the whole
    /// capability: add_port keeps a system-owned copy of the bytes (never the
    /// content store) and get_port resolves the token back to it. The port is
    /// inert: nothing executes on it.
    secret: []const u8,
    /// secrets is a set of named credentials. add_port interns the whole map
    /// (the map plus every key and value, never the content store) and
    /// get_port resolves the token back to it. The port is inert.
    secrets: std.StringHashMap([]const u8),
};

fn parseFQJobID(name: []const u8) !FQJobID {
    if (name.len != 32) return error.InvalidJobDirName;
    const created_at = try std.fmt.parseInt(u64, name[0..16], 16);
    const random = try std.fmt.parseInt(u64, name[16..32], 16);
    return .{ .created_at = created_at, .random = random };
}

// RootJobs (no parent), have a distinct ID, which is the timestamp
// and a random value.
pub const FQJobID = packed struct {
    created_at: u64,
    random: u64,
    pub fn init(io: std.Io) FQJobID {
        const created_at = std.Io.Timestamp.now(io, .real);
        var r: u64 = undefined;
        io.random(std.mem.asBytes(&r));
        return .{ .created_at = @intCast(created_at.toMilliseconds()), .random = r };
    }

    pub fn toString(self: FQJobID) [32]u8 {
        var buf: [32]u8 = undefined;
        _ = std.fmt.bufPrint(&buf, "{x:0>16}{x:0>16}", .{ self.created_at, self.random }) catch unreachable;
        return buf;
    }
};

fn compareFQJobIDs(a: FQJobID, b: FQJobID) std.math.Order {
    const created_order = std.math.order(a.created_at, b.created_at);
    if (created_order != .eq) return created_order;
    return std.math.order(a.random, b.random);
}

const RootJobMap = ordered.BTreeMap(FQJobID, *Job, compareFQJobIDs, btree_branching_factor);
