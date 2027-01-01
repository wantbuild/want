const std = @import("std");
const zio = @import("zio");
const ordered = @import("ordered");
const stores = @import("stores");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");
const lmdb = @import("lmdb");
const git = @import("git");

const jobm = @import("job.zig");
const Job = jobm.Job;
const JobDB = @import("jobdb.zig").JobDB;
const JobRecord = @import("jobdb.zig").JobRecord;
const Task = jobm.Task;
const Result = jobm.Result;

/// NATIVE_RUN_OP is the synthetic op name System.runNative gives its job.
/// Native bodies are never cacheable: every one shares the same Unit task, so
/// a cache hit would replay the first run's result. The executor's cache
/// predicate rejects this op as well (see exec_root.taskUsesCache).
pub const NATIVE_RUN_OP = "native";

/// NativeRun is a Zig body run as a root job instead of through an executor:
/// `run` receives the job's Ctx, so it can spawn and await child jobs, and
/// returns the job's Result exactly as an executor would.
pub const NativeRun = struct {
    userdata: *anyopaque,
    run: *const fn (userdata: *anyopaque, jc: *Ctx) anyerror!Result,
};

const JobQueue = @import("jobqueue.zig").JobQueue;

const Cost = @import("resource.zig").Cost;
const hostCost = @import("resource.zig").hostCost;
const cpu_per_core = @import("resource.zig").cpu_per_core;
const store_mod = @import("store.zig");
const Store = store_mod.Store;
const gc_mod = @import("gc.zig");

const btree_branching_factor = 8;

const Ctx = @import("ctx.zig");
const http = @import("http.zig");

/// runtime_options is the zio configuration every want process shares: the
/// executors and main-thread policy, plus the coroutine stack ceiling.
/// maximum_size covers want's deepest paths (spore compilation and module
/// loading recurse far); the previous raw-thread pool gave jobs 16 MiB stacks,
/// and stack_pool starts small and grows on demand, so the larger ceiling
/// costs address space, not resident memory. enable_main_executor stays off:
/// with the main thread acting as executor 0, a blocking-mode file op issued
/// from main deadlocks while a long-lived blocking task runs on zio's thread
/// pool (repro in src/cmd/main.zig).
pub const runtime_options: zio.RuntimeOptions = .{
    .executors = .auto,
    .enable_main_executor = false,
    .stack_pool = .{
        .maximum_size = 32 * 1024 * 1024,
        .committed_size = 256 * 1024,
    },
};

const sys_exec = @import("exec.zig");

/// Executor is the task executor System drives: the cache/single-flight
/// wrapper from exec.zig. It owns the persistent task cache and wraps the
/// concrete executor (the `exec` package) behind exec.Backend, so the concrete
/// executor never touches LMDB.
pub const Executor = sys_exec.Executor;

/// Config tunes a System's behavior.
pub const Config = struct {
    /// budget are the defaults for root jobs and the root queue's ceiling. A
    /// root job spawned without an explicit ceiling gets its resource set from
    /// `budget` (see spawn). Required: the caller decides the machine budget.
    /// The CLI resolves it from the config's `.budget` (or the 75% default) in
    /// src/cmd/config.zig; tests and embedders pass an explicit ceiling.
    budget: Cost,
    /// blob_lmdb_cutoff is the exclusive size bound for the System's inline
    /// LMDB blob tier: a posted blob strictly smaller than this is stored in
    /// LMDB, a larger one on the filesystem. Adjustable at runtime through
    /// `System.store.setCutoff`. Defaults to store.default_blob_lmdb_cutoff.
    blob_lmdb_cutoff: usize = store_mod.default_blob_lmdb_cutoff,
};

// System manages all the jobs running in the build system.
pub const System = struct {
    io: std.Io = undefined,
    /// runtime is the zio runtime every job's task is spawned on. io is one of
    /// its handles: production and tests pass rt.io() (the test runtime makes
    /// the test thread executor 0 so its waits work).
    runtime: *zio.Runtime = undefined,
    alloc: std.mem.Allocator = undefined,
    state_dir: std.Io.Dir,
    execs: Executor,
    /// budget is Config.budget, kept on the System so spawn and loadRootJob
    /// can reach the configured defaults.
    budget: Cost,
    /// jobs is the admission queue every started job runs through: the pool is
    /// bounded, jobs wait in claims behind it, and waits run ready work
    /// (jobqueue.zig).
    jobs: JobQueue,
    lock: std.Io.RwLock = .init,
    store: *Store,
    lmdb_env: lmdb.Environment,
    /// jobdb is the Job metadata store, sharing lmdb_env with the caches.
    jobdb: JobDB,
    /// git_import_cache is the shared, persistent git blob cache. It lives in
    /// its own named LMDB database in the same environment, keyed by Git
    /// object ID, so imported blob extents survive across sessions.
    git_import_cache: wantfs.GitImporter.Cache,
    /// type_ctx caches mycelium type descriptors for the System's store: a
    /// marshaled type's descriptor closure is derived and posted once per
    /// process instead of once per value (see zigcelium.Ctx).
    type_ctx: zigcelium.Ctx,

    root_job_cache: RootJobMap,
    ports: PortHM,
    /// ports_lock guards `ports`. Ports are added and resolved concurrently by
    /// jobs running on the runtime's tasks (the mvm job port opens cache
    /// capabilities from inside a running build), so every map access is
    /// serialized here. Lock ordering: never take `lock` while holding
    /// `ports_lock`.
    ports_lock: std.Io.Mutex = .init,

    pub const MycPort = myc.Port(void, void);
    const PortHM = std.AutoHashMap(MycPort, Capability);

    /// initTest initializes a System for tests. The budget default to the
    /// host's full capacity; a test that needs a tighter ceiling spawns with
    /// spawnWithBudget.
    ///
    /// The System gets the shared test runtime's regular io, the same handle
    /// production uses; the test thread is executor 0 (see testingRuntime), so
    /// it can await tasks and groups directly.
    pub fn initTest(state_dir: std.Io.Dir, execs: Executor) !System {
        const rt = try testingRuntime();
        return init(std.testing.allocator, rt.io(), rt, state_dir, execs, .{
            .budget = try hostCost(),
        });
    }

    /// initTestWith is initTest with the caller's allocator and config: tests
    /// that need an arena-owned (or otherwise explicit) allocator still share
    /// the process-wide test runtime and its io handle.
    pub fn initTestWith(
        allocator: std.mem.Allocator,
        state_dir: std.Io.Dir,
        execs: Executor,
        cfg: Config,
    ) !System {
        const rt = try testingRuntime();
        return init(allocator, rt.io(), rt, state_dir, execs, cfg);
    }

    /// testingRuntime is the process-wide zio runtime shared by every test
    /// System in a test binary. It is never deinited: the process exits when
    /// the suite finishes, and one runtime per System would spawn an executor
    /// set per test. Its allocator is the standard SMP allocator rather than
    /// std.testing.allocator so a shutdown leak check does not flag a runtime
    /// the suite intentionally keeps alive for the whole binary.
    var testing_runtime: ?*zio.Runtime = null;
    fn testingRuntime() !*zio.Runtime {
        if (testing_runtime) |rt| return rt;
        // The test thread becomes executor 0 (enable_main_executor), so it can
        // wait on tasks and groups created with the runtime's regular io the
        // way production code does. A test System is never given the blocking
        // handle: zio's blocking path has foreign-thread rough edges (a
        // canceled blocking task's group wait can panic in zio's group.cancel),
        // and the regular path is what ships.
        const rt = try zio.Runtime.init(std.heap.smp_allocator, .{
            .executors = .exact(4),
            .enable_main_executor = true,
            .stack_pool = runtime_options.stack_pool,
            // Tests only ever resolve literal loopback addresses. Disable
            // zio's built-in resolver so a lookup never reads /etc/hosts or
            // /etc/resolv.conf: on machines where those are missing or slow
            // (containers, sandboxes) the file load and the resolver's global
            // lock turn every name lookup into an environment dependency the
            // suite must not have. The platform resolver answers a literal
            // address without touching the network.
            .dns = .{ .custom_resolver = false },
        });
        testing_runtime = rt;
        return rt;
    }

    /// testRuntime returns the shared test runtime, for tests that need to
    /// spawn tasks of their own on it.
    pub fn testRuntime() !*zio.Runtime {
        return testingRuntime();
    }

    /// testIo returns the shared test runtime's regular io. Tests that mix
    /// their own async work with a System's jobs must use this io rather than
    /// std.testing.io: a Threaded task waiting on a zio condition while the
    /// zio main executor waits on Threaded work is a deadlock, and the test
    /// thread is that main executor.
    pub fn testIo() std.Io {
        return (testingRuntime() catch unreachable).io();
    }
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        rt: *zio.Runtime,
        state_dir: std.Io.Dir,
        execs: Executor,
        cfg: Config,
    ) !System {
        // Jobs run as tasks on the runtime behind `io`, and the executor
        // itself holds Io primitives (single-flight events, mutexes) that jobs
        // park on. A mismatch would lose wakes (zio parks in its own futex
        // buckets), so an executor built with another io is a bug.
        std.debug.assert(execs.io.vtable == io.vtable and execs.io.userdata == io.userdata);
        // The wrapper's init mutates it in place; work on a mutable copy so
        // the caller can pass a temporary (e.g. Executor.create(...)).
        var execs_var = execs;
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

        // The map must fit the task cache, the git importer caches (blob
        // extents, commit roots, and parsed trees), the JobDB tables, and the
        // blob store's inline table together. LMDB cannot grow it on its own,
        // and a full map makes a write transaction's commit fail with
        // MDB_MAP_FULL.
        // MDB_NOSYNC: a commit must not wait on a disk flush. Spawning a job
        // writes a record, and the write only needs to reach the page cache;
        // a crash may lose recent commits but LMDB keeps the database
        // consistent (no MDB_WRITEMAP). This applies to every writer in the
        // shared environment; the caches are reconstructible.
        const lmdb_env = try lmdb.Environment.init(@ptrCast(db_path.ptr), .{
            .max_dbs = 16,
            .map_size = 1 << 30,
            .no_sync = true,
        });
        try execs_var.init(exec_dir, lmdb_env);
        errdefer execs_var.deinit();
        const git_import_cache = try wantfs.GitImporter.Cache.init(lmdb_env);
        const jobdb = try JobDB.init(lmdb_env);

        // The blob store's filesystem tier lives under {state_dir}/blob; its
        // inline tier is the named "blobs" table in the same LMDB environment.
        try state_dir.createDirPath(io, "blob");
        // Opened iterable: the GC's sweep walks the blob directory.
        const blob_dir = try state_dir.openDir(io, "blob", .{ .iterate = true });
        const store = try allocator.create(Store);
        errdefer allocator.destroy(store);
        store.* = try Store.init(allocator, io, blob_dir, lmdb_env, cfg.blob_lmdb_cutoff);
        store.link();

        const type_ctx = zigcelium.Ctx.init(allocator, store.rw().wo());
        var jobs = JobQueue.init(io, null, cfg.budget);
        errdefer jobs.deinit();
        const self = System{
            .io = io,
            .runtime = rt,
            .alloc = allocator,
            .execs = execs_var,
            .budget = cfg.budget,
            .state_dir = state_dir,

            .jobs = jobs,
            .store = store,
            .lmdb_env = lmdb_env,
            .jobdb = jobdb,
            .git_import_cache = git_import_cache,
            .type_ctx = type_ctx,
            .root_job_cache = RootJobMap.init(allocator),
            .ports = PortHM.init(allocator),
        };
        return self;
    }

    pub fn deinit(self: *System) void {
        // Cancel every root job's subtree, then stop the queue and join its
        // tasks: no body may run, finish, or be admitted after the job is
        // destroyed.
        self.lock.lockUncancelable(self.io);
        _ = self.cancelRootJobsLocked();
        self.lock.unlock(self.io);

        self.jobs.deinit();

        // Join every remaining task before taking the lock again. A cancelled
        // job body can still need `lock` while it unwinds (every child spawn
        // goes through System._spawn under it), and deinitLocked joins under
        // the lock, so joining there would deadlock. Root jobs and their
        // descendants are all cancelled by now, so no new tasks or children
        // can appear.
        self.joinRootSubtrees();

        self.lock.lockUncancelable(self.io);
        self.deinitLocked();
        self.lock.unlock(self.io);

        self.execs.deinit();
        self.store.deinit(self.io);
        self.alloc.destroy(self.store);
    }

    /// cancelRootJobs cancels every root job (and so its subtree), returning
    /// the number of roots it saw. The CLI's signal path calls it from a
    /// runtime task to tear a running build down at once. It takes `lock`, so
    /// it is safe while jobs run: Job.cancel never takes that lock, and a job
    /// body spawning a child contends for it but cannot deadlock (see
    /// cancelRootJobsLocked).
    pub fn cancelRootJobs(self: *System) usize {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.cancelRootJobsLocked();
    }

    /// cancelRootJobsLocked cancels every root job (and so its subtree) and
    /// returns how many it cancelled. Called with `lock` held.
    fn cancelRootJobsLocked(self: *System) usize {
        var count: usize = 0;
        var jit = self.root_job_cache.iterator() catch return count;
        defer jit.deinit();
        while (jit.next() catch null) |entry| {
            entry.value.cancel();
            count += 1;
        }
        return count;
    }

    /// joinRootSubtrees waits for every root job's task and every descendant
    /// task to exit. It runs without `lock` on purpose: a job body spawning a
    /// child takes the lock in System._spawn, so joining a cancelled body
    /// under the lock deadlocks it. Once cancelRootJobsLocked and jobs.deinit
    /// have run, all tasks are cancelled and no root can be added, so the
    /// cache is quiescent and safe to read here.
    fn joinRootSubtrees(self: *System) void {
        var jit = self.root_job_cache.iterator() catch return;
        defer jit.deinit();
        while (jit.next() catch null) |entry| entry.value.joinSubtree();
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

        self.ports_lock.lockUncancelable(self.io);
        defer self.ports_lock.unlock(self.io);
        var pit = self.ports.iterator();
        while (pit.next()) |entry| {
            // fs handles, secrets, and secrets maps carry system-owned
            // resources (see add_port); anything still registered is released
            // with the system. Ports already dropped were released by
            // drop_port.
            switch (entry.value_ptr.*) {
                .fs => |f| self.closeFs(f),
                .secret => |bytes| self.alloc.free(bytes),
                .secrets => |m| self.deinitSecrets(m),
                .cache => |name| self.alloc.free(name),
                else => {},
            }
        }
        self.ports.deinit();
        self.git_import_cache.deinit();
        self.type_ctx.deinit();
    }

    // gitImporter builds a GitImporter for the repository rooted at `dir`,
    // sharing the system's persistent git blob cache and blob store. `dir` must
    // contain `.git`; the caller must keep the handle open for as long as the
    // returned importer is used. `filter` skips matched paths during the walk
    // and is borrowed (see wantfs.Importer.Filter); pass null to import the
    // whole tree.
    pub fn gitImporter(self: *System, dir: std.Io.Dir, filter: ?wantfs.Importer.Filter) !wantfs.GitImporter {
        const repo = try git.Repo.open(self.alloc, dir, self.io);
        return wantfs.GitImporter.init(repo, &self.git_import_cache, self.store.rw().wo(), filter);
    }

    /// import returns the System's trusted Mycelium context, shared by every
    /// job and by callers that import host trees into the store. The worktree
    /// builds its `wantfs.Importer` around this context's store so imported
    /// file extents land in the System's blob store.
    pub fn import(self: *System) *myc.Ctx {
        return self.store.mycelium();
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
        return zigcelium.unwrapAnyValueCtx(&self.type_ctx, T, io, alloc, self.store.rw().ro(), at);
    }

    // spawn spawns a root job under the system's default budget (System.budget)
    // and returns it.
    pub fn spawn(self: *System, ro: stores.RO, task: Task) !struct { FQJobID, *Job } {
        try self.store.mycelium().pull(self.io, ro, myc.AnyValue, task.input);
        return _spawn(self, null, self.store.rw().ro(), task, self.budget, null);
    }

    /// runNative spawns a root job whose body is `native` instead of an
    /// executor op. It is the convenience for running Zig code in the job
    /// system: the callback gets the job's Ctx (budget, store, child spawning)
    /// and returns the job's Result. The caller awaits the returned job.
    pub fn runNative(self: *System, native: NativeRun) !struct { FQJobID, *Job } {
        // A synthetic Unit task keeps the job record and logs well-formed.
        const task = Task{
            .op_name = try myccanon.SmallString.init(NATIVE_RUN_OP),
            .input = try self.makeAnyValue(myc.Unit, self.io, myc.Unit{ .data = .{} }),
        };
        return _spawn(self, null, self.store.rw().ro(), task, self.budget, native);
    }

    // spawnWithBudget spawns a root job with an explicit resource ceiling,
    // overriding the system default. Tests that need a tighter ceiling than
    // the host's use it; production callers should spawn under System.budget.
    pub fn spawnWithBudget(self: *System, ro: stores.RO, task: Task, budget: Cost) !struct { FQJobID, *Job } {
        try self.store.mycelium().pull(self.io, ro, myc.AnyValue, task.input);
        return _spawn(self, null, self.store.rw().ro(), task, budget, null);
    }

    pub fn _spawn(self: *System, parent: ?*Job, ro: stores.RO, task: Task, limit_in: Cost, native: ?NativeRun) !struct { FQJobID, *Job } {
        var budget = limit_in;
        // A child may not exceed its parent's ceiling, and it must have a
        // positive allowance on each claimable resource: a zero memory or cpu
        // ceiling could never run (it could claim nothing), so it is rejected
        // here rather than left to block forever. The WANT module budget is the
        // one place that wants a narrower ceiling; want.launch clamps it to the
        // root before spawning the root build job. A timeout is not claimable,
        // and zero means "unset", so instead of rejecting a wider child the
        // parent's timeout is inherited: a helper that spawns a container with
        // an explicit Cost whose timeout field is zero (see linux.runWith)
        // still cannot outlive the module's .budget.timeout.
        if (parent) |p| {
            if (budget.memory == 0) return error.ZeroResourceLimit;
            if (budget.cpu == 0) return error.ZeroResourceLimit;
            if (budget.memory > p.budget.memory) return error.ResourceLimitExceeded;
            if (budget.cpu > p.budget.cpu) return error.ResourceLimitExceeded;
            if (p.budget.timeout != 0) {
                budget.timeout = if (budget.timeout == 0) p.budget.timeout else @min(budget.timeout, p.budget.timeout);
            }
        }

        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        const fqid = FQJobID.init(self.io);

        const root_job = try self.alloc.create(Job);
        // The scratch dir is set up lazily: Job.setupDir runs on the first
        // unwrap, not here (see Job.setupDir).
        root_job.* = try Job.init(self, parent, .init(root_job, Job.setupDir), ro, task, fqid, budget);
        root_job.native = native;
        errdefer root_job.deinit();

        // Persist the job before it can run anywhere. For a root job this
        // also records it in the root index; a child's relation is written by
        // Job.spawn under the parent's children_lock (its handle is the index
        // there).
        try self.jobdb.putJob(self.io, fqid, .{
            .task = task,
            .budget = budget,
            .spawned_at = root_job.spawned_at,
            .done = null,
        });
        if (parent == null) {
            try self.jobdb.addRoot(self.io, fqid);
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

        // Root jobs recorded in previous sessions. The job_roots table only
        // ever holds roots (the root key is written only when parent == null),
        // so no on-disk parent check is needed.
        const roots = try self.jobdb.listRoots(self.io, alloc);
        defer alloc.free(roots);
        for (roots) |fqid| {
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

    /// loadJob loads any job's recorded tree from JobDB: the job's task, its
    /// done record, and recursively the children recorded at spawn time (with
    /// their handles). It is for reading history — the JSON reporter replays a
    /// cached job tree through it — and never caches. `alloc` owns the
    /// returned tree (see Job.initDone): pass an arena to reclaim a whole
    /// replay in one deinit. The caller releases the tree with `job.deinit()`
    /// (which closes any scratch dir handle), then frees the root job itself
    /// with `alloc.destroy(job)` unless `alloc` is an arena.
    pub fn loadJob(self: *System, id: FQJobID, alloc: std.mem.Allocator) !*Job {
        const rec = (try self.jobdb.getJob(self.io, id)) orelse return error.JobNotFound;

        const job = try alloc.create(Job);
        errdefer alloc.destroy(job);

        job.* = try Job.initDone(self, alloc, job, id, rec);
        return job;
    }

    /// openJobLog opens `name` from the log directory of the job with `fqid`
    /// without constructing a Job or loading its children: it opens only
    /// job/<fqid>/log/<name>. This is the cheap, lazy read path for the log of
    /// a producer job resolved from the task cache. A missing dir or stream
    /// reports null; the caller closes a returned reader.
    pub fn openJobLog(
        self: *System,
        io: std.Io,
        fqid: FQJobID,
        name: jobm.LogName,
    ) !?jobm.LogReader {
        const hex = fqid.toString();
        var job_path_buf: [4 + 32 + 1]u8 = undefined;
        const job_path = try std.fmt.bufPrint(&job_path_buf, "job/{s}", .{hex[0..]});
        var dir = self.state_dir.openDir(io, job_path, .{}) catch return null;
        defer dir.close(io);
        var log_path_buf: [4 + 31]u8 = undefined;
        const log_path = try std.fmt.bufPrint(&log_path_buf, "log/{s}", .{name.str()});
        const file = dir.openFile(io, log_path, .{ .mode = .read_only }) catch return null;
        return .{ .name = name, .file = file };
    }

    /// collectJobLogs opens `fqid`'s `name` stream with openJobLog, reads it to
    /// EOF, and posts the bytes as a myc.String (the spore String). A missing
    /// stream yields the empty string.
    pub fn collectJobLogs(
        self: *System,
        alloc: std.mem.Allocator,
        io: std.Io,
        fqid: FQJobID,
        name: jobm.LogName,
    ) !myc.String {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(alloc);
        if (try self.openJobLog(io, fqid, name)) |reader_const| {
            var reader = reader_const;
            defer reader.close(io);
            var chunk: [4096]u8 = undefined;
            var offset: u64 = 0;
            while (true) {
                const n = try reader.readPositional(io, &chunk, offset);
                if (n == 0) break;
                try bytes.appendSlice(alloc, chunk[0..n]);
                offset += n;
            }
        }
        return try myc.String.init(io, self.store.rw().wo(), bytes.items);
    }

    /// producerFor returns the FQJobID the task cache recorded for `task`, or
    /// null. It is the task -> JobID lookup the job-log reader falls back to
    /// when a cached result's computed_by is absent.
    pub fn producerFor(self: *System, alloc: std.mem.Allocator, io: std.Io, task: Task) ?FQJobID {
        return self.execs.producerFor(alloc, io, task);
    }

    /// pruneJobs removes every job record older than `cutoff_ms` (a Unix
    /// millisecond timestamp) whose task has no surviving cache entry, and
    /// returns how many it removed. The job's scratch/log directory is deleted
    /// with the record. A recent job, or one whose result the cache
    /// preserves, is kept. Pruning only drops roots; `gc` then reclaims the
    /// blobs they alone held.
    pub fn pruneJobs(self: *System, cutoff_ms: u64) !usize {
        const io = self.io;
        const alloc = self.alloc;

        // The cache probe opens its own read transaction, and LMDB allows one
        // transaction per thread, so collect the old candidates under
        // forEachJob's transaction first and probe the cache after it closes.
        var candidates: std.ArrayList(OldJob) = .empty;
        defer candidates.deinit(alloc);
        var ctx = PruneCtx{
            .alloc = alloc,
            .cutoff_ms = cutoff_ms,
            .candidates = &candidates,
        };
        try self.jobdb.forEachJob(io, &ctx, collectOldJob);

        var stale: std.ArrayList(FQJobID) = .empty;
        defer stale.deinit(alloc);
        for (candidates.items) |candidate| {
            if (try self.execs.cache.contains(io, candidate.task)) continue;
            try stale.append(alloc, candidate.id);
        }
        if (stale.items.len == 0) return 0;

        // Remove each pruned job's scratch/log directory before its record.
        for (stale.items) |id| {
            const hex = id.toString();
            var path_buf: [4 + 32 + 1]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buf, "job/{s}", .{hex[0..]});
            self.state_dir.deleteTree(io, path) catch {};
        }
        try self.jobdb.deleteJobs(io, alloc, stale.items);
        return stale.items.len;
    }

    /// purgeGitCache empties the shared git importer cache (blob extents,
    /// imported roots, and parsed trees) and returns how many rows it removed.
    /// A later git import misses the cache and re-fetches from the network.
    pub fn purgeGitCache(self: *System) !usize {
        return self.git_import_cache.purge(self.io);
    }

    /// purgeCache removes every task-cache entry whose op `keep` rejects and
    /// returns how many it removed. A surviving entry (one `keep` accepts)
    /// stays a root for the next `gc`. `want purge` passes a predicate that
    /// keeps the network-IO ops, whose results are expensive to recompute.
    pub fn purgeCache(self: *System, keep: *const fn (op: []const u8) bool) !usize {
        return self.execs.cache.purge(self.io, keep);
    }

    /// gc runs the store's mark-and-sweep collector (see gc.zig): it keeps
    /// every blob reachable from the surviving task-cache entries and the git
    /// importer cache, and deletes the rest. It must not run while jobs are
    /// in flight.
    pub fn gc(self: *System) !gc_mod.Stats {
        const stats = try gc_mod.collect(self, self.io, self.alloc);
        // The collector may have deleted descriptor blobs that type_ctx still
        // names. Drop the cache so the next use re-derives and re-posts them.
        self.type_ctx.deinit();
        self.type_ctx = zigcelium.Ctx.init(self.alloc, self.store.rw().wo());
        return stats;
    }

    // loadRootJob loads a single root job from JobDB into the cache on demand.
    fn loadRootJob(self: *System, id: FQJobID) !*Job {
        const rec = (try self.jobdb.getJob(self.io, id)) orelse return error.RootJobNotFound;

        const root_job = try self.alloc.create(Job);
        errdefer self.alloc.destroy(root_job);

        root_job.* = try Job.initDone(self, self.alloc, root_job, id, rec);
        try self.root_job_cache.put(id, root_job);
        return root_job;
    }

    /// add_port adds a port to the system.
    /// Ports give access to additional resources on the host. Variants that
    /// carry host-side resources (open handles, secrets, and secrets maps) are
    /// copied into system-owned resources, so the caller's buffers and handles
    /// are borrowed only for the call; the copies live outside the store and
    /// are released by drop_port or by deinit. `sys` is the canonical token 0
    /// and is not stored.
    pub fn add_port(self: *System, port: Capability) !MycPort {
        if (port == .sys) {
            return .{ .token = 0 };
        }
        if (port == .cache) {
            return self.addCachePort(port.cache);
        }
        // Copy the owned payloads before taking a token, so a random or map
        // failure releases exactly what has been acquired. The fs variant dups
        // the caller's handle so the caller keeps ownership of its own.
        const port2: Capability = switch (port) {
            .fs => |f| .{ .fs = .{ .handle = try dupHandle(f.handle), .flags = f.flags } },
            .secret => |s| .{ .secret = try self.alloc.dupe(u8, s) },
            .secrets => |m| .{ .secrets = try self.internSecrets(m) },
            .cache => |name| .{ .cache = try self.alloc.dupe(u8, name) },
            else => port,
        };
        // The token and map put are the remaining failure points: release the
        // copied data if either fails, so a failed add_port never leaks.
        errdefer switch (port2) {
            .fs => |f| self.closeFs(f),
            .secret => |bytes| self.alloc.free(bytes),
            .secrets => |m| self.deinitSecrets(m),
            .cache => |name| self.alloc.free(name),
            else => {},
        };
        var ret: MycPort = .{ .token = 0 };
        try self.io.randomSecure(std.mem.asBytes(&ret));
        self.ports_lock.lockUncancelable(self.io);
        defer self.ports_lock.unlock(self.io);
        try self.ports.put(ret, port2);
        return ret;
    }

    /// cachePortToken derives the port token for a named persistent cache.
    /// Cache ports are installed by host setup (src/cmd), not by running jobs.
    fn cachePortToken(name: []const u8) MycPort {
        return .{ .token = stores.hashv(0, &.{ "want-cache-", name }) };
    }

    /// findCachePort resolves a cache capability that host setup already
    /// registered under `name`, or null if it was not installed. Running jobs
    /// use this through the job port; it never adds a new capability.
    pub fn findCachePort(self: *System, name: []const u8) ?MycPort {
        const ret = cachePortToken(name);
        self.ports_lock.lockUncancelable(self.io);
        defer self.ports_lock.unlock(self.io);
        const existing = self.ports.get(ret) orelse return null;
        switch (existing) {
            .cache => |existing_name| if (std.mem.eql(u8, existing_name, name)) return ret,
            else => {},
        }
        return null;
    }

    /// addCachePort interns a cache capability under a token derived from its
    /// name, so the same cache always has the same port token across calls
    /// and sessions. Host setup calls this via add_port before jobs run.
    fn addCachePort(self: *System, name: []const u8) !MycPort {
        const ret = cachePortToken(name);
        self.ports_lock.lockUncancelable(self.io);
        defer self.ports_lock.unlock(self.io);
        if (self.ports.get(ret)) |existing| {
            switch (existing) {
                .cache => |existing_name| if (std.mem.eql(u8, existing_name, name)) return ret,
                else => {},
            }
            return error.PortTokenCollision;
        }
        const owned = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(owned);
        try self.ports.put(ret, .{ .cache = owned });
        return ret;
    }

    /// dupHandle dups an open file or directory handle the way add_port dups
    /// an fs capability's handle: the System owns the returned handle and the
    /// caller keeps its own.
    fn dupHandle(handle: u32) !u32 {
        const rc = std.os.linux.dup(@intCast(handle));
        // std.posix.errno is the C wrapper here (the build links libc), which
        // only recognizes -1; a raw Linux syscall encodes errors differently.
        const fd: u32 = switch (std.os.linux.errno(rc)) {
            .SUCCESS => @intCast(rc),
            .BADF => return error.BadFileDescriptor,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOMEM, .AGAIN => return error.SystemResources,
            else => return error.Unexpected,
        };
        // Keep the system's handle out of child processes; a consumer that
        // needs to pass it to a child resolves its path first.
        _ = std.os.linux.fcntl(@intCast(fd), std.os.linux.F.SETFD, std.os.linux.FD_CLOEXEC);
        return fd;
    }

    /// closeFs releases an fs capability's system-owned handle.
    fn closeFs(self: *System, f: Capability.FS) void {
        const file = std.Io.File{ .handle = @intCast(f.handle), .flags = .{ .nonblocking = false } };
        file.close(self.io);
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

    pub fn get_port(self: *System, port: MycPort) ?Capability {
        if (port.token == 0) {
            return .sys;
        }
        self.ports_lock.lockUncancelable(self.io);
        defer self.ports_lock.unlock(self.io);
        return self.ports.get(port);
    }

    /// drop_port removes a port from the system, freeing the host data the
    /// capability owns (host paths, secrets, and secrets maps are copied by
    /// add_port). Unknown tokens and the canonical sys port are ignored.
    pub fn drop_port(self: *System, x: MycPort) void {
        self.ports_lock.lockUncancelable(self.io);
        const port = self.ports.get(x);
        if (port != null) _ = self.ports.remove(x);
        self.ports_lock.unlock(self.io);
        if (port) |p| {
            switch (p) {
                .fs => |f| self.closeFs(f),
                .secret => |bytes| self.alloc.free(bytes),
                .secrets => |m| self.deinitSecrets(m),
                .cache => |name| self.alloc.free(name),
                else => {},
            }
        }
    }
};

/// OldJob is a job record whose id is old enough to consider pruning.
const OldJob = struct { id: FQJobID, task: Task };

/// PruneCtx is the collector pruneJobs hands to JobDB.forEachJob.
const PruneCtx = struct {
    alloc: std.mem.Allocator,
    cutoff_ms: u64,
    candidates: *std.ArrayList(OldJob),
};

/// collectOldJob appends a candidate when it is older than the cutoff. The
/// cache probe happens later, outside forEachJob's read transaction.
fn collectOldJob(ctx: *PruneCtx, id: FQJobID, rec: JobRecord) !void {
    if (id.created_at >= ctx.cutoff_ms) return;
    try ctx.candidates.append(ctx.alloc, .{ .id = id, .task = rec.task });
}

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
    /// bytes_in is the stream a job reads input from.
    bytes_in: *std.Io.Reader,
    /// bytes_out is the stream a job writes output to. stdout and stderr both
    /// resolve to it; the consumer knows which descriptor it feeds from the
    /// task, so the capability itself need not distinguish them.
    bytes_out: *std.Io.Writer,
    /// fs is access to a host file or directory. The handle is an open host
    /// handle owned by the caller; add_port dups it into the system.
    fs: FS,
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
    /// cache is the name of a persistent build cache volume. add_port keeps a
    /// system-owned copy of the name; the vm executor resolves it under its
    /// state dir when a task mounts the capability.
    ///
    /// TODO: cache ports are not secured yet. The token is deterministic
    /// (derived from the name), so any proc can forge it, and the System port
    /// lets any proc open a named cache. Add access control later.
    cache: []const u8,
    /// http_client is a capability to speak HTTP to a set of allowed URL
    /// prefixes. The client (and the std.http.Client and prefix/header lists
    /// it borrows) is caller-owned: the caller keeps it alive for as long as
    /// the port exists and drops the port when it is done. Nothing executes on
    /// the client except through the mvm http port (see exec/mvm/http.zig).
    http_client: *http.HTTPClient,

    /// FS represents access to a host file or directory.
    pub const FS = struct {
        /// handle is an open file or directory handle.
        handle: u32,
        flags: packed struct {
            /// is_dir is true when the handle refers to a directory.
            is_dir: bool,
            /// allow_write allows writes to flow from the guest to host.
            allow_write: bool,
        },

        pub fn init(x: anytype, allow_write: bool) FS {
            const is_dir = @TypeOf(x) == std.Io.Dir;
            return .{
                .handle = @intCast(x.handle),
                .flags = .{
                    .is_dir = is_dir,
                    .allow_write = allow_write,
                },
            };
        }
    };
};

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

    /// parse accepts either the display form `{timestamp hex}-{random hex}`
    /// (33 chars, with a dash) or the on-disk form (32 hex digits, no dash).
    pub fn parse(text: []const u8) !FQJobID {
        var joined: [32]u8 = undefined;
        const hex = if (text.len == 33 and text[16] == '-') blk: {
            @memcpy(joined[0..16], text[0..16]);
            @memcpy(joined[16..32], text[17..33]);
            break :blk joined[0..];
        } else text;
        if (hex.len != 32) return error.InvalidJobID;
        const created_at = std.fmt.parseInt(u64, hex[0..16], 16) catch return error.InvalidJobID;
        const random = std.fmt.parseInt(u64, hex[16..32], 16) catch return error.InvalidJobID;
        return .{ .created_at = created_at, .random = random };
    }

    pub fn toString(self: FQJobID) [32]u8 {
        var buf: [32]u8 = undefined;
        _ = std.fmt.bufPrint(&buf, "{x:0>16}{x:0>16}", .{ self.created_at, self.random }) catch unreachable;
        return buf;
    }
};

pub fn compareFQJobIDs(a: FQJobID, b: FQJobID) std.math.Order {
    const created_order = std.math.order(a.created_at, b.created_at);
    if (created_order != .eq) return created_order;
    return std.math.order(a.random, b.random);
}

const RootJobMap = ordered.BTreeMap(FQJobID, *Job, compareFQJobIDs, btree_branching_factor);

/// testRuntime returns the shared test runtime, for tests that need to spawn
/// tasks of their own on it.
pub fn testRuntime() !*zio.Runtime {
    return System.testRuntime();
}

/// testIo returns the shared test runtime's regular io. Tests that mix their
/// own async work with a System's jobs must use this io rather than
/// std.testing.io: a Threaded task waiting on a zio condition while the zio
/// main executor waits on Threaded work is a deadlock, and the test thread is
/// that main executor.
pub fn testIo() std.Io {
    return (testRuntime() catch unreachable).io();
}

/// beginShield delays delivery of the calling task's cancellation until the
/// matching endShield, so a cleanup that must run to completion (removing a
/// container's scratch, releasing a reservation) is not aborted mid-way by a
/// cancel request. It is a no-op outside a runtime task: plain threads are
/// never canceled.
pub fn beginShield() void {
    zio.beginShield();
}

/// endShield ends the shield begun by beginShield. A cancellation that
/// arrived while shielded is delivered at the next cancellation point.
pub fn endShield() void {
    zio.endShield();
}
