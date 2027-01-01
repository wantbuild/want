const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");
const System = @import("sys.zig").System;
const FQJobID = @import("sys.zig").FQJobID;
const Capability = @import("sys.zig").Capability;
const NativeRun = @import("sys.zig").NativeRun;
const resource = @import("resource.zig");
const Cost = resource.Cost;
const JobQueue = @import("jobqueue.zig").JobQueue;
const jobdb = @import("jobdb.zig");
const JobRecord = jobdb.JobRecord;
const Ctx = @import("ctx.zig");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");
const zigcelium = @import("zigcelium");

/// ClaimError is what acquiring resources with claim can fail with:
/// cancellation while blocked, a claim larger than the job's budget, or a
/// claim an ancestor could never grant (a deadlock).
pub const ClaimError = std.Io.Cancelable || error{ ResourceLimitExceeded, ResourceDeadlock };

// Task is a well-defined unit of work. The op name is a SmallString: short
// enough to carry inline, so a task holds no store reference for its name.
pub const Task = packed struct {
    op_name: myccanon.SmallString,
    input: myc.AnyValue,
};

// Result is the outcome of a finished Job: either the value the op produced
// (ok) or a marshalled application error (err). Zig errors returned from Job
// methods are system errors (cancelled, timeout, I/O, async, &c), distinct from
// application errors which are carried in Result.err.
pub const Result = union(enum) {
    /// ok means the Job completed successfully.
    ok: Ok,
    /// err is diagnostic information from the Task about why it failed.
    /// err is never cached.
    err: myc.AnyValue,

    // Ok is a successful Result: the value the op produced, plus where the
    // value came from. computed_by is the FQJobID of the job that computed
    // `value`, set when the value was retrieved from the task cache or shared
    // from a single-flight leader; it is null when this job's op actually
    // produced the value.
    //
    // do_not_cache marks a successful result the executor cache must not
    // store: the op had side effects, so running it again is the point
    // (want.sink, a publish build), or it depended on state outside the
    // content-addressed store (a cache mount), so a cached reuse could
    // observe stale state. Executors that derive a result from a
    // do_not_cache result must carry the mark forward (see Executor.exec in
    // the exec root). Errors are never cached anyway.
    pub const Ok = struct {
        value: myc.AnyValue,
        computed_by: ?FQJobID = null,
        do_not_cache: bool = false,
    };
};

/// JobState is the position of a Job in the state machine.
/// - A Job enters spawned when it is first spawned as a default.
/// - After start is called, the Job enters running.
/// - When a Job has finished (either errored or OK), then it moves to done.
///
/// Waiting in the queue for resources is not a separate state: it is a subset
/// of running, tracked by Job.queued_acc and Job.queuing_since.
pub const JobState = enum(u2) {
    /// The job exists and is occupying memory
    spawned = 0,
    /// The job's task has started: it is executing, or waiting in a claim for
    /// the resources its work asked for.
    running = 1,
    /// The job has succeed or failed, an output is available.
    /// All resources allocated by the Executor have been released.
    done = 2,
};

pub const JobID = Ctx.JobHandle;

/// LogName is a bounded job-log stream name: at most 31 bytes, carried inline
/// as a myccanon.SmallString. The bound is a property of the type, so no
/// caller -- including a wasm guest going through the log syscall -- can
/// create an unbounded stream name.
pub const LogName = myccanon.SmallString;

/// logName builds a LogName from a compile-time literal; a too-long literal
/// is a compile error.
pub fn logName(comptime s: []const u8) LogName {
    if (s.len > 31) @compileError("log name too long: " ++ s);
    return myccanon.SmallString.init(s) catch unreachable;
}

/// Children is the child list and the queue that gates those children,
/// created lazily on the first spawn (and on initDone for a restored tree).
pub const Children = struct {
    /// queue schedules and gates resources for these children.
    queue: JobQueue,
    /// jobs is the ordered child list; the index is the JobID/handle.
    jobs: std.ArrayList(*Job) = .empty,
};

/// Job holds all of the state for a single Job.
pub const Job = struct {
    system: *System,
    /// alloc is the allocator this job, its children list, and its child jobs
    /// came from. A live job uses the System's allocator; a restored job
    /// (initDone) may use a caller-provided arena, so deinit returns its
    /// storage through the same allocator and the caller can drop the whole
    /// tree in one batch.
    alloc: std.mem.Allocator,
    /// parent is the job that spawned this one (null for a root job). Claims
    /// walk it up to the root.
    parent: ?*Job,
    /// budget is the ceiling set at spawn: neither this job nor its subtree may
    /// hold more than this.
    budget: Cost,
    task: Task,
    /// native, when set, replaces the executor for this job's body (see
    /// System.runNative). Null for ordinary executor jobs.
    native: ?NativeRun = null,
    input_store: stores.RO,
    dir: Lazy(std.Io.Dir),
    fqid: FQJobID,

    /// parent_handle is this job's index in its parent's children list: the value
    /// Job.spawn returns and Ctx.start accepts. It is the handle key of the
    /// parent->child relation in JobDB, which Job.spawn writes in the same
    /// critical section as the in-memory append (see spawn). Zero for a root
    /// job, which no parent ever addresses.
    parent_handle: JobID = 0,
    /// restored marks a job rebuilt by initDone from JobDB. A restored job is
    /// history: its done record must never be rewritten (see persistDone).
    restored: bool = false,
    /// done_record is the job's persisted outcome, loaded by initDone from
    /// JobDB. It carries the transition times and result the JSON replay
    /// needs; null for live jobs (JobInfo has their state) and for restored
    /// jobs whose record has no done part.
    done_record: ?DoneRecord = null,

    /// reserved is the resources reserved for this Job by claim. A claim
    /// blocks until the parent queues grant the amount; the reserved capacity
    /// is then available to Ctx.allocator without another queue acquisition.
    /// Guarded by alloc_lock.
    reserved: Cost = .{},
    /// allocated is the bytes currently allocated through this Job's allocator.
    /// Guarded by alloc_lock.
    allocated: u64 = 0,
    /// claimed is what this Job currently has reserved from its parent queue
    /// and charged against its budget. Memory is max(reserved.memory,
    /// allocated) so memory obtained by claim is available to the allocator
    /// without being charged twice; CPU is reserved.cpu.
    /// Guarded by alloc_lock.
    claimed: Cost = .{},
    /// alloc_lock serializes this Job's allocator operations against each
    /// other and against the fast (non-waiting) parts of claim/release. It is
    /// held across the underlying System.alloc call too, because a Job
    /// allocator may be backed by a caller-supplied non-thread-safe allocator
    /// (e.g. an ArenaAllocator, as in the test harness). A claim never holds
    /// alloc_lock while waiting for queue capacity, so the allocator can always
    /// fail immediately with OutOfMemory instead of parking behind a claim.
    alloc_lock: std.Io.Mutex = .init,
    /// claim_lock serializes claim and release operations, which may wait
    /// for queue capacity without holding alloc_lock.
    claim_lock: std.Io.Mutex = .init,
    /// handle is the runtime task running this job's body. The queue joins it
    /// at shutdown; Job.deinit joins it before freeing the job (joining a
    /// finished task is a no-op).
    handle: ?zio.JoinHandle(void) = null,
    /// run_node links this job into its parent queue's `running` list while it
    /// executes. Guarded by the parent queue's mutex.
    run_node: std.DoublyLinkedList.Node = .{},
    /// children is the lazily-created child list and queue. Null until the
    /// first child is spawned (or a restored tree is built).
    children: ?*Children = null,
    /// children_lock guards the in-memory `children` list and `spawn_closed`.
    /// A Job may be spawned into from several threads at once (e.g. a spore
    /// Session that compiles imports concurrently), so appends and lookups
    /// must not race on the ArrayList's reallocation. The JobDB child relation
    /// is written under this same lock by `spawn`.
    children_lock: std.Io.Mutex = .init,
    /// spawn_closed is set when the job starts ending. A job cancels its
    /// children as it ends regardless of whether they are running, so a child
    /// spawned after that would be unreachable; `spawn` fails with
    /// error.JobDone instead. Guarded by children_lock.
    spawn_closed: bool = false,
    /// queue_node links this job in its parent queue's ready list while it is
    /// parked in a claim (intrusive; see jobqueue.zig).
    queue_node: std.DoublyLinkedList.Node = .{},
    /// queuing is true while the job is parked in a claim. Guarded by the
    /// parent queue's mutex.
    queuing: bool = false,
    /// running is true while the job executes. Guarded by the parent queue's
    /// mutex.
    running: bool = false,
    done: ?Ctx.JobInfo.Done = null,
    /// spawned_at is when the job was created and running_at when its task
    /// started; running_at is null before then. Both are guarded by the parent
    /// queue's mutex, and are copied into JobInfo.Done when the job finishes.
    spawned_at: std.Io.Timestamp,
    running_at: ?std.Io.Timestamp = null,
    /// queued_acc is the cumulative time this job has spent parked in claims
    /// (waiting for queue resources), and queuing_since is when the current
    /// wait started, or null when the job is not waiting. Together they give
    /// the total time spent queuing: queued_acc while not queuing, plus
    /// now - queuing_since while queuing. Both are guarded by the parent
    /// queue's mutex, and are copied into JobInfo.Done when the job finishes.
    queued_acc: std.Io.Duration = .zero,
    queuing_since: ?std.Io.Timestamp = null,
    /// output is the out-of-band result slot (see Ctx.output): an executor
    /// whose program hands its result back through a syscall deposits it here,
    /// and the executor returns it once the program finishes.
    output: ?Result = null,

    /// task_state is the running task's progress state: an opaque pointer the
    /// task hooked through its Ctx (see Ctx.hook). The task owns the memory
    /// and frees it only after unhooking; viewers read it through
    /// viewTaskState. Guarded by task_state_lock: hook (set or clear) takes
    /// it exclusively, views take it shared.
    task_state: ?*anyopaque = null,
    /// task_state_lock guards task_state.
    task_state_lock: std.Io.RwLock = .init,

    log_writers: ?std.StringHashMapUnmanaged(*LogWriter) = null,
    log_readers: ?std.StringHashMapUnmanaged(*LogReader) = null,
    log_dir_created: bool = false,

    /// Process group of a long-running container this job's executor is
    /// currently waiting on (0 = none). Set by an executor around its
    /// blocking wait so cancellation can kill the container: a cancelled
    /// future cannot interrupt a waitpid, so the container must die first.
    kill_pgid: std.atomic.Value(i32) = .init(0),

    /// setupDir is the delayed setup for Job.dir (see Lazy): it creates the
    /// job's scratch directory under the state dir and opens it. It runs on
    /// the first unwrap, so a job that never needs scratch or logs never
    /// creates a directory. A done job's handle is released by closeDir, and a
    /// later unwrap reopens (or recreates) it.
    pub fn setupDir(user: *anyopaque, io: std.Io) anyerror!std.Io.Dir {
        const self: *Job = @ptrCast(@alignCast(user));
        const hex_name = self.fqid.toString();
        var job_path_buf: [4 + 32 + 1]u8 = undefined;
        const job_path = try std.fmt.bufPrint(&job_path_buf, "job/{s}", .{hex_name[0..]});
        try self.system.state_dir.createDirPath(io, job_path);
        return self.system.state_dir.openDir(io, job_path, .{ .iterate = true });
    }

    /// openExistingDir is the delayed setup for a restored (history) job's
    /// dir: it opens the scratch dir if it exists and never creates it, so
    /// restoring a recorded tree does not touch the filesystem.
    fn openExistingDir(user: *anyopaque, io: std.Io) anyerror!std.Io.Dir {
        const self: *Job = @ptrCast(@alignCast(user));
        const hex_name = self.fqid.toString();
        var job_path_buf: [4 + 32 + 1]u8 = undefined;
        const job_path = try std.fmt.bufPrint(&job_path_buf, "job/{s}", .{hex_name[0..]});
        return self.system.state_dir.openDir(io, job_path, .{ .iterate = true });
    }

    /// openDir opens a fresh handle on the job's scratch directory. It is for
    /// callers outside the job body (log readers and writers of a finished
    /// job), so they never hold a descriptor on a job that is done.
    fn openDir(self: *Job) !std.Io.Dir {
        const hex_name = self.fqid.toString();
        var job_path_buf: [4 + 32 + 1]u8 = undefined;
        const job_path = try std.fmt.bufPrint(&job_path_buf, "job/{s}", .{hex_name[0..]});
        return self.system.state_dir.openDir(self.system.io, job_path, .{ .iterate = true });
    }

    /// closeDir releases the handle on the job's scratch directory once the
    /// job is done: nothing in the body uses it after, and post-done readers
    /// reopen it from the state dir (openDir). The directory stays on disk.
    /// A ready (initReady) payload is left alone: setup cannot reproduce it.
    fn closeDir(self: *Job) void {
        if (!self.dir.closable) return;
        const io = self.system.io;
        // hasRun is false when setup never produced a payload or a payload
        // was already taken; either way there is no handle to release.
        if (!self.dir.hasRun(io)) return;
        if (self.dir.take(io)) |dir| dir.close(io);
    }

    pub fn init(system: *System, parent: ?*Job, dir: Lazy(std.Io.Dir), ro: stores.RO, task: Task, fqid: FQJobID, budget: Cost) !Job {
        return .{
            .alloc = system.alloc,
            .fqid = fqid,
            .dir = dir,
            .input_store = ro,
            .parent = parent,
            .budget = budget,
            .system = system,
            .task = task,
            .done = null,
            .spawned_at = std.Io.Timestamp.now(system.io, .real),
        };
    }

    /// initDone restores a job tree from JobDB. `alloc` owns everything this
    /// call produces (the job's children list, every restored child job); a
    /// caller replaying a tree passes a per-sweep arena and drops the whole
    /// tree with one arena deinit after the tree's events were written. The
    /// static tree is read-only: do not spawn into it. `job_ptr` is the
    /// storage the returned Job will live in, used to wire the lazy
    /// scratch-dir open (which never creates the dir).
    pub fn initDone(system: *System, alloc: std.mem.Allocator, job_ptr: *Job, fqid: FQJobID, rec: JobRecord) !Job {
        // A restored job is history: its done record, when present, is the
        // source of its transition times and outcome.
        const done_rec = rec.done;

        var children = std.ArrayList(*Job).empty;
        errdefer {
            for (children.items) |child| child.deinit();
            children.deinit(alloc);
        }
        try loadChildren(system, alloc, &children, fqid);

        const spawned_at = if (done_rec) |r| r.spawned_at else rec.spawned_at;
        const job_budget = rec.budget;
        const queued_acc = if (done_rec) |r| r.queued_acc else std.Io.Duration.zero;
        // Restored jobs are history and are never scheduled, but they carry a
        // queue so the Children shape is uniform and deinit is simple.
        const ch = try alloc.create(Children);
        ch.* = .{
            .queue = JobQueue.init(system.io, null, job_budget),
            .jobs = children,
        };
        return .{
            .alloc = alloc,
            .fqid = fqid,
            // The scratch dir is opened only if something needs it; restore
            // never creates one.
            .dir = .init(job_ptr, openExistingDir),
            .input_store = undefined,
            .parent = null,
            .budget = job_budget,
            .system = system,
            .task = rec.task,
            .children = ch,
            .spawned_at = spawned_at,
            .queued_acc = queued_acc,
            .restored = true,
            .done_record = done_rec,
            .done = .{
                .spawned_at = spawned_at,
                .running_at = .zero,
                .done_at = if (done_rec) |r| r.done_at else std.Io.Timestamp.zero,
                .queued_acc = queued_acc,
                .result = error.AlreadyDone,
            },
        };
    }

    /// loadChildren reads a parent's recorded child relations and appends one
    /// restored Job per reachable child, keeping each child's recorded handle.
    /// A relation whose child row is missing is skipped, so every later child
    /// keeps its original handle (see loadChild).
    fn loadChildren(system: *System, alloc: std.mem.Allocator, children: *std.ArrayList(*Job), parent: FQJobID) !void {
        const refs = try system.jobdb.children(system.io, alloc, parent);
        defer alloc.free(refs);
        try children.ensureTotalCapacity(alloc, refs.len);
        for (refs) |ref| {
            if (loadChild(system, alloc, ref.child, ref.handle)) |child_job| {
                children.appendAssumeCapacity(child_job);
            }
        }
    }

    /// loadChild restores one child job from JobDB, or returns null (and logs
    /// at debug) when the child's record is missing or unreadable. The caller
    /// owns the returned job.
    fn loadChild(system: *System, alloc: std.mem.Allocator, child_fqid: FQJobID, handle: JobID) ?*Job {
        const rec = (system.jobdb.getJob(system.io, child_fqid) catch return null) orelse {
            std.log.debug("restored tree: child job {d} is gone", .{child_fqid.created_at});
            return null;
        };
        const child_job = alloc.create(Job) catch return null;
        child_job.* = Job.initDone(system, alloc, child_job, child_fqid, rec) catch |err| {
            alloc.destroy(child_job);
            std.log.debug("restored tree: child job {d} failed to load: {any}", .{ child_fqid.created_at, err });
            return null;
        };
        child_job.parent_handle = handle;
        return child_job;
    }

    // do not call this method, the System will call it on the root.
    pub fn deinit(self: *Job) void {
        self.cancel();
        // Wait for this job's body to exit before touching anything it can
        // observe. A task records its outcome (and so becomes awaitable) at the
        // end of runAsync, but keeps running for a few instructions after
        // that; freeing children while it is still inside finishSubtree would
        // be a use-after-free.
        self.joinTask();

        // The state is the task's to free; clearing only drops the pointer.
        self.hookTaskState(null);
        if (self.log_writers) |*log_writers| {
            var it = log_writers.iterator();
            while (it.next()) |entry| {
                const lw = entry.value_ptr.*;
                lw.file_writer.flush() catch {};
                lw.file_writer.file.close(self.system.io);
                self.system.alloc.free(lw.file_writer.interface.buffer);
                self.system.alloc.destroy(lw);
            }
            log_writers.deinit(self.system.alloc);
        }
        if (self.log_readers) |*log_readers| {
            var it = log_readers.iterator();
            while (it.next()) |entry| {
                const lr = entry.value_ptr.*;
                lr.file.close(self.system.io);
                self.system.alloc.destroy(lr);
            }
            log_readers.deinit(self.system.alloc);
        }
        if (self.children) |ch| {
            for (ch.jobs.items) |child| {
                child.deinit();
                // An arena-backed tree's children are reclaimed when the arena
                // goes away, so destroy is a no-op for them.
                self.alloc.destroy(child);
            }
            ch.queue.deinit();
            ch.jobs.deinit(self.alloc);
            self.alloc.destroy(ch);
            self.children = null;
        }
        // take releases the scratch-dir handle whether it is still open or
        // was already closed on done.
        if (self.dir.take(self.system.io)) |dir| dir.close(self.system.io);
    }

    /// joinTask waits for this job's runtime task to exit, if it was admitted.
    /// Joining an already-finished task is instant; the queue also joins at
    /// shutdown, so this is only the last-owner cleanup.
    pub fn joinTask(self: *Job) void {
        if (self.handle) |*h| {
            h.join();
            self.handle = null;
        }
    }

    /// joinSubtree waits for this job's task and every descendant's task to
    /// exit. Job.deinit joins the tree too, but it runs from
    /// System.deinitLocked under `System.lock`; a cancelled job spawning a
    /// child takes that lock in System._spawn, so System joins the whole tree
    /// before taking it. Safe to call once the tree is cancelled:
    /// spawn_closed stops new children.
    pub fn joinSubtree(self: *Job) void {
        self.joinTask();
        if (self.children) |ch| {
            for (ch.jobs.items) |child| child.joinSubtree();
        }
    }

    /// start spawns the job's task. The Job is registered with its parent
    /// queue first, so it is live before the body can run.
    pub fn start(self: *Job) !void {
        const q = self.queue();
        q.register(self);
        self.handle = self.system.runtime.spawn(runJobTask, .{self}) catch |err| {
            // The job is ending without ever running: refuse new children too,
            // so `spawn_closed` is set on every path that records an outcome.
            self.closeSpawn();
            _ = q.finish(self, err) catch {};
            return err;
        };
    }

    /// await waits for the job's result.
    pub fn await(self: *Job) !Result {
        return self.queue().await(self);
    }

    /// started reports whether the job was admitted: it is running (possibly
    /// waiting in a claim) or already has a recorded outcome.
    pub fn started(self: *Job) bool {
        const state = self.queue().state(self);
        return state.running or state.queuing or state.done != null;
    }

    /// finished reports whether the job has a recorded outcome.
    pub fn finished(self: *Job) bool {
        return self.queue().state(self).done != null;
    }

    // cancel cancels the running Job and its whole subtree
    pub fn cancel(self: *Job) void {
        // Refuse new children before taking the existing ones down: the job is
        // ending now, regardless of whether its children are still running.
        self.closeSpawn();
        // A job's children cannot outlive it: take them down first.
        self.cancelChildren();
        // A blocked container wait cannot be interrupted by cancellation;
        // kill the container so the wait returns.
        self.killContainer();
        // Record the outcome and unlink the job from the queue. A running
        // body keeps running, but its result is discarded by finish.
        const was_finished = self.finished();
        const body_live = self.queue().cancel(self);
        // A body that never ran will not finish through runAsync, so release
        // the scratch-dir handle and its claim here; a live body keeps them
        // until then.
        if (!body_live) {
            self.releaseAll();
            self.closeDir();
            // Persist the cancellation: runAsync will not run to write it. An
            // already-finished job's record was written by runAsync (or by an
            // earlier cancel), and is left untouched.
            if (!was_finished) self.persistDone();
        }
    }

    /// cancelChildren cancels every child, recursively. The children list may
    /// grow while this runs (a child's task can spawn), so it walks by index
    /// and re-reads the length each round.
    fn cancelChildren(self: *Job) void {
        const io = self.system.io;
        var i: usize = 0;
        while (true) {
            var child: ?*Job = null;
            {
                self.children_lock.lockUncancelable(io);
                defer self.children_lock.unlock(io);
                const ch = self.children orelse return;
                if (i < ch.jobs.items.len) {
                    child = ch.jobs.items[i];
                    i += 1;
                }
            }
            const c = child orelse return;
            c.cancel();
        }
    }

    /// killContainer kills the process group of a long-running container the
    /// executor is waiting on (if any). A blocked waitpid is not an Io
    /// cancellation point, so cancellation must unblock it by killing the
    /// container first. Clears the target so it is killed at most once.
    fn killContainer(self: *Job) void {
        const pgid = self.kill_pgid.swap(0, .seq_cst);
        if (pgid != 0) {
            std.posix.kill(-pgid, std.posix.SIG.KILL) catch {};
        }
    }

    // info return info about the job
    pub fn info(self: *Job) Ctx.JobInfo {
        self.system.lock.lockSharedUncancelable(self.system.io);
        defer self.system.lock.unlockShared(self.system.io);

        // runAsync records completion as soon as the body finishes, so a job
        // has no recorded outcome only while it is still in flight: spawned
        // before start, and running while it executes (or waits in a claim).
        // Checking done first lets awaitAny observe completion without an
        // explicit await().
        const state = self.queue().state(self);
        if (state.done) |done| {
            return .{
                .task = self.task,
                .fqid = self.fqid,
                .state = .{ .done = done },
            };
        }

        // A job parked in a claim is still running: queuing is a subset of
        // running, reported through running.queuing_since.
        if (state.running or state.queuing) {
            return .{
                .task = self.task,
                .fqid = self.fqid,
                .state = .{ .running = .{
                    .spawned_at = state.spawned_at,
                    .running_at = state.running_at orelse state.spawned_at,
                    .queued_acc = state.queued_acc,
                    .queuing_since = state.queuing_since,
                } },
            };
        }

        return .{
            .task = self.task,
            .fqid = self.fqid,
            .state = .{ .spawned = .{ .spawned_at = state.spawned_at } },
        };
    }

    fn run(self: *Job) !Result {
        self.logStart();
        var jc = self.ctx();
        const result = if (self.native) |native| blk: {
            var res = try native.run(native.userdata, &jc);
            // Native bodies are never cacheable. Marking the success keeps any
            // result that flows back into a composite from being cached too.
            if (res == .ok) res.ok.do_not_cache = true;
            break :blk res;
        } else self.system.execs.exec(self.system, &jc, self.task);
        self.logEnd(result);
        return result;
    }

    /// allocator returns the std.mem.Allocator handed to executors as
    /// Ctx.allocator: every allocation charges this Job's memory budget before
    /// delegating to the System allocator. The memory must not outlive the Job.
    pub fn allocator(self: *Job) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &job_allocator_vtable };
    }

    /// Ctx returns the erased handle to this job: a Ctx whose vtable is
    /// backed by this Job. Executors receive it and reach the job system
    /// only through it.
    pub fn ctx(self: *Job) Ctx {
        return .{
            .userdata = self,
            .vtable = &job_Ctx_vtable_erased,
            .io = self.system.io,
            .allocator = self.allocator(),
            .store = self.system.store.rw(),
            .mycelium = self.system.store.mycelium(),
            .budget = self.budget,
        };
    }

    /// hookTaskState stores the job's task state (see Ctx.hook): a pointer to
    /// the running task's progress data, or null to clear it. It takes the
    /// write lock, so it waits for any view callback in flight.
    fn hookTaskState(self: *Job, state: ?*anyopaque) void {
        self.task_state_lock.lockUncancelable(self.system.io);
        defer self.task_state_lock.unlock(self.system.io);
        self.task_state = state;
    }

    /// viewTaskState calls `view` with the job's hooked state, cast to `*S`,
    /// while holding the task-state read lock, so the state cannot be
    /// unhooked (and freed) during the call. It returns false when no state
    /// is hooked. `S` is the caller's comptime claim about the state: a
    /// caller that does not recognize the job's task has no type to ask for
    /// and should not call this.
    pub fn viewTaskState(
        self: *Job,
        comptime S: type,
        view_ctx: anytype,
        view: fn (@TypeOf(view_ctx), *const S) anyerror!void,
    ) anyerror!bool {
        self.task_state_lock.lockSharedUncancelable(self.system.io);
        defer self.task_state_lock.unlockShared(self.system.io);
        const state = self.task_state orelse return false;
        try view(view_ctx, @ptrCast(@alignCast(state)));
        return true;
    }

    fn logStart(self: *Job) void {
        // Per-job start logging is routine diagnostics; skip it in test builds
        // so expected job failures in tests don't flood the harness stderr
        // (std.log is otherwise routed correctly and would not fail the tests).
        if (comptime builtin.is_test) return;
        var aw = std.Io.Writer.Allocating.init(self.system.alloc);
        const w = &aw.writer;
        w.print("job run: created_at={d} op=", .{self.fqid.created_at}) catch return;

        // Copy the packed field out before slicing: a pointer into the packed
        // Task cannot coerce to a normal pointer in Zig 0.17.
        const op_name = self.task.op_name;
        myc.print.StringLog(w, op_name.str()) catch return;

        w.writeAll(" input=") catch return;
        myc.print.AnyValueLog(w, self.task.input) catch return;

        const msg = aw.toOwnedSlice() catch return;
        defer self.system.alloc.free(msg);
        std.log.info("{s}", .{msg});
    }

    fn logEnd(self: *Job, result: anyerror!Result) void {
        if (comptime builtin.is_test) return;
        if (result) |r| {
            switch (r) {
                .ok => std.log.info("job done: created_at={d} ok", .{self.fqid.created_at}),
                .err => self.logErr(self.fqid.created_at, r.err),
            }
        } else |err| {
            std.log.warn("job done: created_at={d} error: {s}", .{ self.fqid.created_at, @errorName(err) });
        }
    }

    fn logErr(self: *Job, created_at: u64, err_val: myc.AnyValue) void {
        var aw = std.Io.Writer.Allocating.init(self.system.alloc);
        defer aw.deinit();
        const w = &aw.writer;
        w.print("job done: created_at={d} err: ", .{created_at}) catch return;

        // Render only the recognized human-readable failure shapes (the plain
        // Failure product and string payloads). Never pretty-print an arbitrary
        // AnyValue here: structured payloads belong in the job record, not in
        // the log.
        const io = self.system.io;
        const ro = self.system.store.rw().ro();
        var arena = std.heap.ArenaAllocator.init(self.system.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
        if (zigcelium.unwrapAnyValue(PlainFailure, io, a, ro, err_val)) |f| {
            if (f.code.len > 0 and f.message.len > 0) {
                w.print("{s}: {s}", .{ f.code, f.message }) catch return;
            } else if (f.message.len > 0) {
                w.writeAll(f.message) catch return;
            } else if (f.code.len > 0) {
                w.writeAll(f.code) catch return;
            } else {
                w.writeAll("error") catch return;
            }
        } else |_| if (zigcelium.unwrapAnyValue([]const u8, io, a, ro, err_val)) |msg| {
            w.writeAll(msg) catch return;
        } else |_| {
            w.writeAll("job failed") catch return;
        }

        const msg = aw.toOwnedSlice() catch return;
        defer self.system.alloc.free(msg);
        std.log.warn("{s}", .{msg});
    }

    /// runAsync runs the job body and records its outcome through the queue.
    /// Callers are the queue's workers and helping threads only.
    pub fn runAsync(self: *Job) anyerror!Result {
        // finish records the outcome and wakes waiters; a cancellation that
        // arrived while the body ran keeps its error.Canceled.
        const result = self.finishSubtree(self.runWithTimeout());
        // The task state belonged to the body: no hook may outlive it, even
        // when an executor forgot to unhook. The body's own defer normally
        // clears it before this point.
        self.hookTaskState(null);
        // The body is over: release the scratch-dir handle before the outcome
        // is published, so a waiter that sees done cannot race the release.
        // Readers of a finished job's logs reopen the dir on demand
        // (openLogReader, logNames).
        self.closeDir();
        self.releaseAll();
        const final = self.queue().finish(self, result);
        // Persist the outcome for later replay (best-effort, like the spawn
        // record). The record is written after finish, so it holds the
        // recorded outcome even when a cancellation overrode the body's
        // result.
        self.persistDone();
        return final;
    }

    /// persistDone upserts the job's record with its done outcome, so a later
    /// run can replay a cached job tree with its transition times and result.
    /// Best-effort, and a restored job is never rewritten.
    fn persistDone(self: *Job) void {
        if (self.restored) return;
        const state = self.queue().state(self);
        const done = state.done orelse return;

        const rec = doneRecordFromState(done, self.budget);
        self.system.jobdb.putJob(self.system.io, self.fqid, .{
            .task = self.task,
            .budget = self.budget,
            .spawned_at = self.spawned_at,
            .done = rec,
        }) catch {};
    }

    /// finishSubtree enforces the job subtree rule once the task has exited:
    /// a job may only succeed while every child is done. Children still
    /// running are cancelled either way. A task that produced an ok result
    /// with live children fails with error.ChildrenStillRunning instead; a
    /// task that failed (a system error or an err result) keeps its own
    /// outcome, which takes precedence.
    fn finishSubtree(self: *Job, result: anyerror!Result) anyerror!Result {
        // The body has returned, so the job is ending: refuse new children
        // before cancelling the running ones, or a spawn racing this finish
        // would attach a child the job can never cancel or await.
        self.closeSpawn();
        const running = self.cancelRunningChildren();
        if (result) |r| {
            switch (r) {
                .ok => if (running) return error.ChildrenStillRunning,
                .err => {},
            }
            return r;
        } else |err| return err;
    }

    /// cancelRunningChildren cancels every child that has not recorded a
    /// result and reports whether any were running. It loops so children
    /// appended while it runs are covered too; `cancel` records a result for
    /// even a never-started child, so each pass makes progress.
    fn cancelRunningChildren(self: *Job) bool {
        const io = self.system.io;
        var any = false;
        while (true) {
            var victim: ?*Job = null;
            {
                // Only children_lock guards the list. Do not take system.lock:
                // System.deinit holds it exclusively while joining a job's
                // task, and this runs in that task (finishSubtree), so taking
                // it shared here would deadlock the join.
                self.children_lock.lockUncancelable(io);
                defer self.children_lock.unlock(io);
                const ch = self.children orelse return any;
                for (ch.jobs.items) |child| {
                    if (!child.finished()) {
                        victim = child;
                        break;
                    }
                }
            }
            const child = victim orelse return any;
            any = true;
            child.cancel();
        }
    }

    /// runWork is the Select task that runs the job body.
    fn runWork(self: *Job) anyerror!Result {
        return self.run();
    }

    /// sleepMaxDuration is the Select task that fires when the job has been
    /// running for longer than its timeout ceiling.
    fn sleepMaxDuration(self: *Job) void {
        // Clamp rather than overflow: an out-of-range ceiling means "no
        // practical deadline", which is the same as the i64 maximum.
        const secs: i64 = @intCast(@min(self.budget.timeout, @as(u64, std.math.maxInt(i64))));
        std.Io.sleep(self.system.io, std.Io.Duration.fromSeconds(secs), .awake) catch {};
    }

    /// runWithTimeout runs the job body, racing it against its timeout
    /// budget when one is set. If the budget elapses first, the job is cancelled:
    /// its container is killed so a blocked wait observes the cancellation, the
    /// losing task is cancelled, and error.Canceled is returned. Select is
    /// threadsafe and owns both tasks, so no concurrent access to the job's
    /// future handle is needed.
    fn runWithTimeout(self: *Job) anyerror!Result {
        if (self.budget.timeout == 0) return self.run();

        const Race = union(enum) {
            work: anyerror!Result,
            timeout: void,
        };
        var storage: [2]Race = undefined;
        var select = std.Io.Select(Race).init(self.system.io, &storage);
        select.async(.work, runWork, .{self});
        select.async(.timeout, sleepMaxDuration, .{self});

        const first = select.await() catch |err| {
            // The outer future was cancelled while we waited; tear down the
            // remaining task and propagate.
            select.cancelDiscard();
            return err;
        };
        const timed_out = switch (first) {
            .work => false,
            .timeout => true,
        };
        if (timed_out) {
            // Routine diagnostic; skipped in test builds like logStart/logEnd,
            // so tests that exercise the timeout path stay silent.
            if (comptime !builtin.is_test) {
                std.log.warn("job timed out after {d}s: created_at={d}", .{ self.budget.timeout, self.fqid.created_at });
            }
            self.killContainer();
        }
        select.cancelDiscard();
        return switch (first) {
            .work => |r| r,
            .timeout => error.Canceled,
        };
    }

    /// queue returns the queue this Job is scheduled in: its parent's child
    /// queue, or the System root queue when it has no parent.
    pub fn queue(self: *Job) *JobQueue {
        if (self.parent) |p| return &p.children.?.queue;
        return &self.system.jobs;
    }

    /// desiredClaimed is the job's resource charge for a given reserved amount
    /// and allocator usage.
    fn desiredClaimed(reserved: Cost, allocated: u64) Cost {
        return .{
            .memory = @max(reserved.memory, allocated),
            .cpu = reserved.cpu,
        };
    }

    /// claim reserves `resources` from the parent queues, blocking until they
    /// have room. The reserved memory is credited to this job's allocator (up
    /// to the claimed amount), so a subsequent allocation succeeds without
    /// waiting or acquiring queue capacity again. It fails with
    /// ResourceLimitExceeded when the addition would pass this Job's budget and
    /// with ResourceDeadlock when an ancestor could never grant it.
    pub fn claim(self: *Job, resources: Cost) ClaimError!void {
        const io = self.system.io;
        self.claim_lock.lockUncancelable(io);
        defer self.claim_lock.unlock(io);

        const new_reserved = Cost{
            .memory = std.math.add(u64, self.reserved.memory, resources.memory) catch return error.ResourceLimitExceeded,
            .cpu = std.math.add(u64, self.reserved.cpu, resources.cpu) catch return error.ResourceLimitExceeded,
        };

        // pending is capacity acquired on the queues during this claim that
        // has not yet been folded into claimed (because the allocator may have
        // run while we waited).
        var pending: Cost = .{};
        var queuing = false;
        defer if (queuing) self.setQueuing(false);
        errdefer if (pending.memory != 0 or pending.cpu != 0) self.releaseUp(pending);

        while (true) {
            self.alloc_lock.lockUncancelable(io);
            const target = desiredClaimed(new_reserved, self.allocated);
            if (self.budget.memory != 0 and target.memory > self.budget.memory) {
                self.alloc_lock.unlock(io);
                return error.ResourceLimitExceeded;
            }
            if (self.budget.cpu != 0 and target.cpu > self.budget.cpu) {
                self.alloc_lock.unlock(io);
                return error.ResourceLimitExceeded;
            }

            const actual = Cost{
                .memory = self.claimed.memory + pending.memory,
                .cpu = self.claimed.cpu + pending.cpu,
            };
            if (target.memory > actual.memory or target.cpu > actual.cpu) {
                const need = Cost{
                    .memory = target.memory -| actual.memory,
                    .cpu = target.cpu -| actual.cpu,
                };
                const deadlock = self.checkDeadlock(need);
                self.alloc_lock.unlock(io);
                try deadlock;

                if (!queuing) {
                    self.setQueuing(true);
                    queuing = true;
                }
                try self.acquireUp(need);
                pending = .{
                    .memory = pending.memory + need.memory,
                    .cpu = pending.cpu + need.cpu,
                };
                continue;
            }

            // The allocator may have freed or acquired capacity while we
            // waited; release any excess reservation and publish the claim.
            const excess = Cost{
                .memory = actual.memory - target.memory,
                .cpu = actual.cpu - target.cpu,
            };
            if (excess.memory != 0 or excess.cpu != 0) self.releaseUp(excess);
            self.reserved = new_reserved;
            self.claimed = target;
            self.alloc_lock.unlock(io);
            if (queuing) {
                self.setQueuing(false);
                queuing = false;
            }
            pending = .{};
            return;
        }
    }

    /// tryClaim is claim without blocking: it reserves `resources` across the
    /// parent chain, or returns false and reserves nothing when any queue lacks
    /// room.
    pub fn tryClaim(self: *Job, resources: Cost) ClaimError!bool {
        const io = self.system.io;
        self.claim_lock.lockUncancelable(io);
        defer self.claim_lock.unlock(io);
        self.alloc_lock.lockUncancelable(io);
        defer self.alloc_lock.unlock(io);

        const new_reserved = Cost{
            .memory = std.math.add(u64, self.reserved.memory, resources.memory) catch return error.ResourceLimitExceeded,
            .cpu = std.math.add(u64, self.reserved.cpu, resources.cpu) catch return error.ResourceLimitExceeded,
        };
        const target = desiredClaimed(new_reserved, self.allocated);
        if (self.budget.memory != 0 and target.memory > self.budget.memory) return error.ResourceLimitExceeded;
        if (self.budget.cpu != 0 and target.cpu > self.budget.cpu) return error.ResourceLimitExceeded;
        const delta = Cost{
            .memory = target.memory - self.claimed.memory,
            .cpu = target.cpu - self.claimed.cpu,
        };
        try self.checkDeadlock(delta);
        if (!self.tryAcquireUp(delta)) return false;
        self.reserved = new_reserved;
        self.claimed = target;
        return true;
    }

    fn tryAcquireUp(self: *Job, resources: Cost) bool {
        if (self.parent) |parent| {
            if (!parent.tryAcquireUp(resources)) return false;
        } else {
            if (!self.system.jobs.resources.tryAcquire(resources)) return false;
        }
        if (self.children) |ch| {
            if (!ch.queue.resources.tryAcquire(resources)) {
                self.releaseAncestors(resources);
                return false;
            }
        }
        return true;
    }

    /// releaseAncestors releases `resources` on the ancestor queues only (the
    /// counterpart to the ancestor step of tryAcquireUp).
    fn releaseAncestors(self: *Job, resources: Cost) void {
        if (self.parent) |parent| {
            parent.releaseUp(resources);
        } else {
            self.system.jobs.resources.release(resources);
        }
    }

    /// release returns up to `resources` from this Job's claimed resources.
    /// Allocator memory is returned by freeing the allocations themselves.
    pub fn release(self: *Job, resources: Cost) void {
        const io = self.system.io;
        self.claim_lock.lockUncancelable(io);
        defer self.claim_lock.unlock(io);
        self.alloc_lock.lockUncancelable(io);
        defer self.alloc_lock.unlock(io);

        const new_reserved = Cost{
            .memory = self.reserved.memory - @min(resources.memory, self.reserved.memory),
            .cpu = self.reserved.cpu - @min(resources.cpu, self.reserved.cpu),
        };
        const new_claimed = desiredClaimed(new_reserved, self.allocated);
        const drop = Cost{
            .memory = self.claimed.memory - new_claimed.memory,
            .cpu = self.claimed.cpu - new_claimed.cpu,
        };
        if (drop.memory != 0 or drop.cpu != 0) self.releaseUp(drop);
        self.reserved = new_reserved;
        self.claimed = new_claimed;
    }

    /// releaseAll returns everything this Job still holds. Idempotent, so the
    /// running-cancel path (cancel records, then finish runs) does not double
    /// release.
    pub fn releaseAll(self: *Job) void {
        const io = self.system.io;
        self.claim_lock.lockUncancelable(io);
        defer self.claim_lock.unlock(io);
        self.alloc_lock.lockUncancelable(io);
        defer self.alloc_lock.unlock(io);
        const drop = self.claimed;
        if (drop.memory != 0 or drop.cpu != 0) self.releaseUp(drop);
        self.reserved = .{};
        self.allocated = 0;
        self.claimed = .{};
    }

    /// checkDeadlock fails a claim an ancestor could never satisfy: the most
    /// an ancestor can ever free is budget minus its own claim. Its other
    /// descendants may finish, but the ancestor's own claim is held until it
    /// ends, and it is waiting on this subtree.
    fn checkDeadlock(self: *Job, resources: Cost) ClaimError!void {
        var a = self.parent;
        while (a) |p| : (a = p.parent) {
            if (p.budget.memory != 0 and resources.memory > p.budget.memory -| p.claimed.memory) return error.ResourceDeadlock;
            if (p.budget.cpu != 0 and resources.cpu > p.budget.cpu -| p.claimed.cpu) return error.ResourceDeadlock;
        }
    }

    /// acquireUp reserves `resources` on every queue bounding this Job's
    /// subtree, root-first: the System root queue, each ancestor's queue, and
    /// this Job's own queue when it has children.
    fn acquireUp(self: *Job, resources: Cost) std.Io.Cancelable!void {
        if (self.parent) |parent| {
            try parent.acquireUp(resources);
        } else {
            try self.system.jobs.resources.acquire(resources);
        }
        errdefer self.releaseAncestors(resources);
        if (self.children) |ch| try ch.queue.resources.acquire(resources);
    }

    /// releaseUp releases `resources` on the same queues acquireUp reserved.
    fn releaseUp(self: *Job, resources: Cost) void {
        if (self.children) |ch| ch.queue.resources.release(resources);
        if (self.parent) |parent| {
            parent.releaseUp(resources);
        } else {
            self.system.jobs.resources.release(resources);
        }
    }

    /// setQueuing moves this Job between its queue's executing and parked
    /// lists, so a Job blocked in a claim is observably running with a set
    /// queuing_since. The wait's elapsed time is folded into queued_acc each
    /// time the job leaves the parked list.
    fn setQueuing(self: *Job, queuing: bool) void {
        const q = self.queue();
        q.mutex.lockUncancelable(self.system.io);
        defer q.mutex.unlock(self.system.io);
        if (self.queuing == queuing) return;
        // A cancellation may have already recorded the outcome and unlinked
        // this Job while it was parked; do not put it back.
        if (self.done != null) return;
        const now = std.Io.Timestamp.now(self.system.io, .real);
        if (queuing) {
            if (self.running) {
                q.running.remove(&self.run_node);
                self.running = false;
                q.running_count -= 1;
            }
            q.ready.append(&self.queue_node);
            self.queuing = true;
            self.queuing_since = now;
        } else {
            if (self.queuing) {
                q.ready.remove(&self.queue_node);
                self.queuing = false;
            }
            if (self.queuing_since) |since| {
                if (now.nanoseconds > since.nanoseconds) {
                    self.queued_acc.nanoseconds += now.nanoseconds - since.nanoseconds;
                }
                self.queuing_since = null;
            }
            q.running.append(&self.run_node);
            self.running = true;
            q.running_count += 1;
        }
        q.progress.broadcast(self.system.io);
    }

    /// closeSpawn marks the job as ending: no new child may be spawned after.
    fn closeSpawn(self: *Job) void {
        self.children_lock.lockUncancelable(self.system.io);
        defer self.children_lock.unlock(self.system.io);
        self.spawn_closed = true;
    }

    /// ensureChildren creates the child list and queue on first use, seeding
    /// the queue's own allocation from the Job's current claim so children
    /// cannot over-subscribe memory this Job already holds.
    fn ensureChildren(self: *Job) !void {
        const io = self.system.io;
        self.children_lock.lockUncancelable(io);
        defer self.children_lock.unlock(io);
        if (self.children != null) return;
        const ch = try self.system.alloc.create(Children);
        ch.* = .{
            .queue = JobQueue.init(io, self, self.budget),
            .jobs = .empty,
        };
        ch.queue.resources.memory.used = self.claimed.memory;
        ch.queue.resources.cpu.used = self.claimed.cpu;
        self.children = ch;
    }

    // spawn creates a child Job, with this Job as the parent. `budget` is the
    // child's ceiling and may not exceed this job's budget.
    //
    // The child's handle is its index in this job's children list. The list
    // append and the child's relation in JobDB happen in the same critical
    // section, and the relation is keyed by that index, so the in-memory index
    // and the stored handle cannot diverge.
    pub fn spawn(self: *Job, task: Task, budget: Cost) !JobID {
        // A job that has already ended accepts no new children. This check is
        // racy on its own; `spawn_closed` (set before `done` on every ending
        // path) is the synchronized one, checked while holding children_lock.
        if (self.finished()) return error.JobDone;
        try self.ensureChildren();

        {
            const io = self.system.io;
            self.children_lock.lockUncancelable(io);
            defer self.children_lock.unlock(io);
            if (self.spawn_closed) return error.JobDone;
        }

        const child = (try self.system._spawn(self, self.input_store, task, budget, null))[1];
        errdefer {
            child.deinit();
            self.system.alloc.destroy(child);
        }

        const io = self.system.io;
        self.children_lock.lockUncancelable(io);
        defer self.children_lock.unlock(io);
        if (self.spawn_closed) return error.JobDone;
        const ch = self.children orelse unreachable;

        // Reserve first: the relation write below must not be followed by a
        // failed list append, or the store and the list would disagree.
        try ch.jobs.ensureUnusedCapacity(self.system.alloc, 1);

        const handle: JobID = @intCast(ch.jobs.items.len);
        try self.system.jobdb.putChild(io, self.fqid, handle, child.fqid);
        child.parent_handle = handle;
        ch.jobs.appendAssumeCapacity(child);
        return child.parent_handle;
    }

    // getChild lookups a child job by id. The returned Job is heap-allocated
    // and stays valid as long as the parent (even if `children` reallocates),
    // so callers may use it after releasing the lock.
    pub fn getChild(self: *Job, id: JobID) !*Job {
        self.children_lock.lockUncancelable(self.system.io);
        defer self.children_lock.unlock(self.system.io);
        const ch = self.children orelse return error.InvalidJobID;
        const index: usize = @intCast(id);
        if (index >= ch.jobs.items.len) return error.InvalidJobID;
        return ch.jobs.items[index];
    }

    // openLog opens a log stream.
    pub fn openLog(self: *Job, name: LogName) *LogWriter {
        const alloc = self.system.alloc;
        const io = self.system.io;

        if (self.log_writers == null) {
            self.log_writers = .{};
        }

        if (self.log_writers.?.get(name.str())) |lw| {
            return lw;
        }

        // Prefer a local handle: the job may be done (its handle released by
        // closeDir), and a local handle cannot race the release. Only a job
        // whose dir has not been created yet (setup still in flight) falls
        // back to the job's own handle.
        const local = self.openDir() catch null;
        defer if (local) |dir| dir.close(io);

        const dir = local orelse (self.dir.unwrap(io) catch |err| {
            std.debug.panic("failed to set up job dir: {s}", .{@errorName(err)});
        });

        if (!self.log_dir_created) {
            dir.createDirPath(io, "log") catch {};
            self.log_dir_created = true;
        }

        const log_path = std.fmt.allocPrint(alloc, "log/{s}", .{name.str()}) catch @panic("OOM");
        defer alloc.free(log_path);

        const file = dir.createFile(io, log_path, .{}) catch @panic("failed to create log file");
        errdefer file.close(io);

        const buf = alloc.alloc(u8, 4096) catch @panic("OOM");
        errdefer alloc.free(buf);

        const lw = alloc.create(LogWriter) catch @panic("OOM");
        lw.* = .{
            .name = name,
            .file_writer = std.Io.File.Writer.init(file, io, buf),
        };

        // The map key aliases lw.name, which lives as long as the writer.
        self.log_writers.?.put(alloc, lw.name.str(), lw) catch @panic("OOM");
        return lw;
    }

    // logNames returns the names of all log streams for this job.
    pub fn logNames(self: *Job, alloc: std.mem.Allocator) ![]const LogName {
        var names = std.ArrayList(LogName).empty;
        errdefer names.deinit(alloc);

        const io = self.system.io;
        // Open the dir for this call only: a finished job's handle is closed,
        // and readers must not force it back open.
        const dir = self.openDir() catch |err| switch (err) {
            error.FileNotFound => return names.toOwnedSlice(alloc),
            else => return err,
        };
        defer dir.close(io);
        var log_dir = dir.openDir(io, "log", .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound) return names.toOwnedSlice(alloc);
            return err;
        };
        defer log_dir.close(io);

        var it = log_dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .directory or entry.kind == .sym_link) continue;
            // openLog only ever writes names that fit; a foreign or legacy
            // name too long to be a LogName is skipped rather than failing
            // the whole listing.
            const name = myccanon.SmallString.init(entry.name) catch continue;
            try names.append(alloc, name);
        }
        return names.toOwnedSlice(alloc);
    }

    // flushLog flushes any buffered writer for the named stream, ensuring its
    // data is readable on disk. Returns true if a writer exists for the name.
    pub fn flushLog(self: *Job, name: LogName) bool {
        self.system.lock.lockSharedUncancelable(self.system.io);
        defer self.system.lock.unlockShared(self.system.io);

        if (self.log_writers) |*writers| {
            if (writers.get(name.str())) |lw| {
                lw.file_writer.flush() catch {};
                return true;
            }
        }
        return false;
    }

    // openLogReader returns a positioned reader over the given log stream,
    // caching the open file descriptor. The returned LogReader is stateless:
    // the caller tracks its own offset and calls readPositional.
    pub fn openLogReader(self: *Job, name: LogName) ?*LogReader {
        const alloc = self.system.alloc;
        const io = self.system.io;

        self.system.lock.lockSharedUncancelable(io);
        defer self.system.lock.unlockShared(io);

        if (self.log_readers == null) {
            self.log_readers = .{};
        }

        if (self.log_readers.?.get(name.str())) |lr| {
            return lr;
        }

        const log_path = std.fmt.allocPrint(alloc, "log/{s}", .{name.str()}) catch @panic("OOM");
        defer alloc.free(log_path);

        // A finished job released its dir handle: open the dir from the state
        // dir for this read only, so a reader never holds a descriptor on a
        // done job.
        const dir = self.openDir() catch {
            // No scratch dir (or no log under this name): report the miss
            // (return null is not an error path).
            return null;
        };
        defer dir.close(io);
        const file = dir.openFile(io, log_path, .{ .mode = .read_only }) catch {
            // No log stream under this name: report the miss.
            return null;
        };

        const lr = alloc.create(LogReader) catch @panic("OOM");
        lr.* = .{
            .name = name,
            .file = file,
        };

        // The map key aliases lr.name, which lives as long as the reader.
        self.log_readers.?.put(alloc, lr.name.str(), lr) catch @panic("OOM");
        return lr;
    }
};

/// runJobTask is the runtime task body for a Job. runAsync records the
/// outcome through the queue.
fn runJobTask(j: *Job) void {
    _ = j.runAsync() catch {};
}

/// job_allocator_vtable is the std.mem.Allocator handed to executors as
/// Ctx.allocator. Each operation charges the Job's memory budget before
/// delegating to System.alloc and returns the charge on free. Memory already
/// reserved by claim is consumed first; beyond that, the allocator tries to
/// reserve more queue capacity without ever blocking, returning null (which
/// std.mem.Allocator reports as error.OutOfMemory) if no capacity is available.
/// The allocator's ptr is the *Job, so no extra Job field is needed.
const job_allocator_vtable = std.mem.Allocator.VTable{
    .alloc = jobAlloc,
    .resize = jobResize,
    .remap = jobRemap,
    .free = jobFree,
};

fn jobFromAllocator(ctx: *anyopaque) *Job {
    return @ptrCast(@alignCast(ctx));
}

/// lenAmount widens an allocation length to the u64 the resource budget uses.
fn lenAmount(len: usize) ?Cost {
    const memory = std.math.cast(u64, len) orelse return null;
    return .{ .memory = memory };
}

/// allocGrowLocked charges `len` bytes to the job. It consumes any memory
/// already reserved by claim first, then tries to acquire the remainder from
/// the queues without blocking. Returns false if the budget is exceeded or any
/// queue lacks room.
fn allocGrowLocked(self: *Job, len: usize) bool {
    const amount = lenAmount(len) orelse return false;
    const new_allocated = std.math.add(u64, self.allocated, amount.memory) catch return false;
    const new_claimed = @max(self.reserved.memory, new_allocated);
    if (self.budget.memory != 0 and new_claimed > self.budget.memory) return false;
    const delta_mem = new_claimed - self.claimed.memory;
    if (delta_mem != 0) {
        const delta = Cost{ .memory = delta_mem };
        self.checkDeadlock(delta) catch return false;
        if (!self.tryAcquireUp(delta)) return false;
        self.claimed.memory = new_claimed;
    }
    self.allocated = new_allocated;
    return true;
}

/// allocShrinkLocked returns `len` bytes from the job's allocator usage. The
/// release goes to the queues only for the part no longer covered by an
/// outstanding claim.
fn allocShrinkLocked(self: *Job, len: usize) void {
    const amount = lenAmount(len) orelse return;
    const new_allocated = self.allocated -| amount.memory;
    const new_claimed = @max(self.reserved.memory, new_allocated);
    if (self.claimed.memory > new_claimed) {
        self.releaseUp(.{ .memory = self.claimed.memory - new_claimed });
        self.claimed.memory = new_claimed;
    }
    self.allocated = new_allocated;
}

fn jobAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    const self = jobFromAllocator(ctx);
    self.alloc_lock.lockUncancelable(self.system.io);
    defer self.alloc_lock.unlock(self.system.io);
    if (!allocGrowLocked(self, len)) return null;
    const p = self.system.alloc.rawAlloc(len, alignment, ret_addr);
    if (p == null) allocShrinkLocked(self, len);
    return p;
}

fn jobResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    const self = jobFromAllocator(ctx);
    self.alloc_lock.lockUncancelable(self.system.io);
    defer self.alloc_lock.unlock(self.system.io);
    if (new_len > memory.len) {
        const delta = new_len - memory.len;
        if (!allocGrowLocked(self, delta)) return false;
        if (self.system.alloc.rawResize(memory, alignment, new_len, ret_addr)) return true;
        allocShrinkLocked(self, delta);
        return false;
    }
    if (self.system.alloc.rawResize(memory, alignment, new_len, ret_addr)) {
        allocShrinkLocked(self, memory.len - new_len);
        return true;
    }
    return false;
}

fn jobRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    const self = jobFromAllocator(ctx);
    self.alloc_lock.lockUncancelable(self.system.io);
    defer self.alloc_lock.unlock(self.system.io);
    if (new_len > memory.len) {
        const delta = new_len - memory.len;
        if (!allocGrowLocked(self, delta)) return null;
        const p = self.system.alloc.rawRemap(memory, alignment, new_len, ret_addr);
        if (p == null) allocShrinkLocked(self, delta);
        return p;
    }
    const p = self.system.alloc.rawRemap(memory, alignment, new_len, ret_addr);
    if (p != null) allocShrinkLocked(self, memory.len - new_len);
    return p;
}

fn jobFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    const self = jobFromAllocator(ctx);
    self.alloc_lock.lockUncancelable(self.system.io);
    defer self.alloc_lock.unlock(self.system.io);
    allocShrinkLocked(self, memory.len);
    self.system.alloc.rawFree(memory, alignment, ret_addr);
}

/// watch_scratch_len is how many watched jobs awaitAny resolves on
/// the stack before falling back to the system allocator.
const watch_scratch_len = 16;

/// Watched is the result of resolving child ids to jobs: the jobs found, and
/// the heap slice to free when the list did not fit in the caller's scratch.
const Watched = struct {
    jobs: []*Job,
    heap: ?[]*Job = null,

    fn deinit(self: Watched, alloc: std.mem.Allocator) void {
        if (self.heap) |h| alloc.free(h);
    }
};

/// job_Ctx_vtable adapts a Job to Ctx.VTable(Job): each entry is the Job
/// method (or a small wrapper) that the Ctx method of the same name
/// dispatches to.
const job_Ctx_vtable = Ctx.VTable(Job){
    .spawn = Job.spawn,
    .start = CtxStart,
    .cancel = CtxCancel,
    .future = CtxFuture,
    .inspect = CtxInspect,
    .await_any = CtxAwaitAny,

    .info = Job.info,
    .output = CtxOutput,
    .set_output = CtxSetOutput,
    .claim = Job.claim,
    .release = Job.release,
    .input = CtxInput,
    .open_log = Job.openLog,
    .dir = CtxDir,
    .kill_pgid = CtxKillPgid,
    .lookup_port = CtxLookupPort,
    .system = CtxSystem,
    .hook = Job.hookTaskState,
};

/// job_Ctx_vtable_erased is job_Ctx_vtable with its receivers erased;
/// Job.ctx points every Ctx it hands out at this one shared table.
const job_Ctx_vtable_erased: Ctx.VTable(anyopaque) = job_Ctx_vtable.cast(anyopaque);

/// CtxStart starts the child job `jid`.
fn CtxStart(self: *Job, jid: JobID) anyerror!void {
    const child = try self.getChild(jid);
    return child.start();
}

/// CtxCancel cancels the child job `jid`.
fn CtxCancel(self: *Job, jid: JobID) anyerror!void {
    const child = try self.getChild(jid);
    child.cancel();
}

/// CtxFuture resolves the started child job `jid` to an awaitable handle.
fn CtxFuture(self: *Job, jid: JobID) anyerror!Ctx.Future {
    const child = try self.getChild(jid);
    if (!child.started()) return error.JobNotStarted;
    return .{ .job = child };
}

/// CtxInspect reports the state of the child job `jid`.
fn CtxInspect(self: *Job, jid: JobID) anyerror!Ctx.JobInfo {
    const child = try self.getChild(jid);
    return child.info();
}

/// CtxOutput returns the job's out-of-band result slot.
fn CtxOutput(self: *Job) ?Result {
    return self.output;
}

/// CtxSetOutput records a result in the job's out-of-band slot.
fn CtxSetOutput(self: *Job, result: Result) void {
    self.output = result;
}

/// CtxDir returns the job's private scratch directory, blocking until its
/// delayed setup completes.
fn CtxDir(self: *Job) anyerror!std.Io.Dir {
    return self.dir.unwrap(self.system.io);
}

fn CtxInput(self: *Job) Ctx.Input {
    return .{
        .task = self.task,
        .store = self.input_store,
    };
}

/// CtxSystem returns the System the job runs in.
fn CtxSystem(self: *Job) *System {
    return self.system;
}

/// CtxKillPgid returns the slot naming the process group of the container
/// the executor is waiting on (0 = none); see Job.kill_pgid.
fn CtxKillPgid(self: *Job) *std.atomic.Value(i32) {
    return &self.kill_pgid;
}

/// CtxLookupPort resolves a port token against the job's System.
fn CtxLookupPort(self: *Job, port: System.MycPort) ?Capability {
    return self.system.get_port(port);
}

/// CtxAwaitAny blocks until at least one of the watched child jobs is done,
/// then returns the id of the first watched job that has completed. A job
/// that is already done is returned immediately. While it waits it runs
/// ready jobs on this thread (see JobQueue.awaitAny), so a waiter never
/// starves the pool its own children need.
fn CtxAwaitAny(self: *Job, watching: []const JobID) anyerror!JobID {
    if (watching.len == 0) return error.InvalidArgs;

    var scratch: [watch_scratch_len]*Job = undefined;
    const watched = try watchedJobs(self, watching, &scratch);
    defer watched.deinit(self.system.alloc);
    if (watched.jobs.len == 0) return error.InvalidJobID;

    const done = try self.children.?.queue.awaitAny(watched.jobs);
    for (watching) |id| {
        const child = self.getChild(id) catch continue;
        if (child == done) return id;
    }
    return error.InvalidJobID;
}

/// watchedJobs resolves `watching` child ids to jobs, skipping ids that
/// name no child. Short lists use `scratch`; a longer list is allocated
/// from the system allocator, so the caller must release it with
/// Watched.deinit.
fn watchedJobs(self: *Job, watching: []const JobID, scratch: []*Job) !Watched {
    const heap: ?[]*Job = if (watching.len > scratch.len)
        try self.system.alloc.alloc(*Job, watching.len)
    else
        null;
    var js: []*Job = heap orelse scratch[0..watching.len];
    var n: usize = 0;
    for (watching) |id| {
        const child = self.getChild(id) catch continue;
        js[n] = child;
        n += 1;
    }
    return .{ .jobs = js[0..n], .heap = heap };
}

pub const LogWriter = struct {
    name: LogName,
    file_writer: std.Io.File.Writer,

    pub fn writer(self: *LogWriter) *std.Io.Writer {
        return &self.file_writer.interface;
    }
};

// LogReader is a stateless positioned reader over a job log stream. It owns
// the open file descriptor and re-exposes positional read methods; the caller
// is responsible for tracking its own offset and closes it with close().
pub const LogReader = struct {
    name: LogName,
    file: std.Io.File,

    pub fn readPositional(self: *LogReader, io: std.Io, buf: []u8, offset: u64) !usize {
        return self.file.readPositional(io, &.{buf}, offset);
    }

    pub fn close(self: *LogReader, io: std.Io) void {
        self.file.close(io);
    }
};

pub const Lazy = @import("misc").Lazy;

/// DoneRecord is a finished job's persisted outcome, stored as the done
/// variant of its JobODF in JobDB. It is what lets a later run replay a
/// cached job tree faithfully with its transition times and result.
pub const DoneRecord = struct {
    budget: Cost,
    spawned_at: std.Io.Timestamp,
    running_at: std.Io.Timestamp,
    done_at: std.Io.Timestamp,
    /// queued_acc is the total time the job spent waiting in claims over its
    /// life.
    queued_acc: std.Io.Duration,
    outcome: Outcome,

    pub const Outcome = union(enum) {
        ok: Ok,
        err: myc.AnyValue,
        /// sys_error is a system error (cancelled, timeout, &c), stored by
        /// name: the record is fixed-size and @errorName always fits.
        sys_error: SysErrorName,

        pub const Ok = struct {
            value: myc.AnyValue,
            computed_by: ?FQJobID,
            do_not_cache: bool,
        };

        pub const SysErrorName = struct {
            len: u8,
            buf: [63]u8,

            pub fn name(self: *const SysErrorName) []const u8 {
                return self.buf[0..self.len];
            }
        };
    };
};

/// doneRecordFromState builds the record for the outcome `done` names.
fn doneRecordFromState(done: Ctx.JobInfo.Done, budget: Cost) DoneRecord {
    const outcome: DoneRecord.Outcome = if (done.result) |res| switch (res) {
        .ok => |ok| .{ .ok = .{
            .value = ok.value,
            .computed_by = ok.computed_by,
            .do_not_cache = ok.do_not_cache,
        } },
        .err => |av| .{ .err = av },
    } else |err| blk: {
        const name = @errorName(err);
        var s: DoneRecord.Outcome.SysErrorName = .{ .len = 0, .buf = @splat(0) };
        s.len = @intCast(@min(name.len, s.buf.len));
        @memcpy(s.buf[0..s.len], name[0..s.len]);
        break :blk .{ .sys_error = s };
    };
    return .{
        .budget = budget,
        .spawned_at = done.spawned_at,
        .running_at = done.running_at,
        .done_at = done.done_at,
        .queued_acc = done.queued_acc,
        .outcome = outcome,
    };
}
