//! JobQueue is the job admission queue behind System. A started job is
//! enqueued; a fixed pool of workers dequeues and runs it, so user code can
//! spawn a Task for every computation it wants cached. Concurrency is the pool
//! size, not the task count: spawning queues work instead of starting an Io
//! task per job (which under Io.Threaded means a thread per busy task, and
//! eager inline execution once the async limit is reached).
//!
//! Workers are raw threads, not Threaded pool tasks: a job body blocks (on
//! children, containers, stores) for its whole lifetime, so a worker is
//! occupied by one job at a time and the pool is the concurrency ceiling. Raw
//! threads keep that ceiling independent of Threaded's async_limit, which is
//! unsuited to this: it spawns threads up to the limit and then runs further
//! tasks eagerly inline in whoever tried to start them.
//!
//! Waiting helps. `await` and `awaitAny` pop and run queued jobs on the
//! waiting thread while they wait. Without that, a pool whose workers were all
//! waiting on queued children would deadlock; with it, every wait makes
//! progress, so the dependency graph always drains.
//!
//! Cancellation is queue-level: cancel records error.Canceled as the job's
//! result, unlinks a queued job, cancels the subtree, kills the container, and
//! wakes every waiter, so all waits return promptly. A running body's result
//! is discarded (finish keeps the recorded Canceled). A running body is not
//! interrupted mid-step: worker threads are not Threaded pool threads, so
//! io.checkCancel is a no-op there; such a body stops at its next wait on a
//! child or container.

const std = @import("std");
const job_mod = @import("job.zig");
const Job = job_mod.Job;
const JobDone = @import("ctx.zig").JobInfo.Done;
const Result = job_mod.Result;

pub const JobQueue = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    /// max_workers is how many job bodies may run at once.
    max_workers: usize,

    mutex: std.Io.Mutex = .init,
    /// work wakes idle workers when a job is enqueued or the queue stops.
    work: std.Io.Condition = .init,
    /// progress wakes waiters whenever a job is enqueued, completes, or is
    /// canceled.
    progress: std.Io.Condition = .init,
    /// ready is the FIFO of admitted jobs, linked through Job.queue_node. A
    /// canceled job is unlinked, so the list never holds a freed job.
    ready: std.DoublyLinkedList = .{},
    /// threads are the pool's worker threads; deinit joins them.
    threads: std.ArrayListUnmanaged(std.Thread) = .empty,
    /// waiting counts jobs in `ready` (including canceled ones not yet
    /// skipped), so a burst of spawns grows the pool to meet it, up to the
    /// ceiling.
    waiting: usize = 0,
    /// idle counts workers parked on `work`.
    idle: usize = 0,
    /// running counts popped jobs that have not finished.
    running: usize = 0,
    stopping: bool = false,

    pub fn init(io: std.Io, alloc: std.mem.Allocator, max_workers: usize) !JobQueue {
        var self = JobQueue{
            .io = io,
            .alloc = alloc,
            .max_workers = @max(1, max_workers),
        };
        errdefer self.threads.deinit(alloc);
        try self.threads.ensureTotalCapacity(alloc, self.max_workers);
        return self;
    }

    /// deinit stops the pool and joins the workers, so no worker can touch a
    /// job after the caller frees it. Every worker exits once the queue is
    /// stopping and the ready list is drained.
    pub fn deinit(self: *JobQueue) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.work.broadcast(self.io);
        self.progress.broadcast(self.io);
        self.mutex.unlock(self.io);
        for (self.threads.items) |t| t.join();
        self.threads.deinit(self.alloc);
        self.threads = .empty;
        self.ready = .{};
        self.waiting = 0;
        self.running = 0;
        self.idle = 0;
    }

    /// start enqueues `j` and makes sure a worker will pick it up.
    pub fn start(self: *JobQueue, j: *Job) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (j.queued or j.running) return error.AlreadyStarted;
        j.done = null;
        j.queued_at = std.Io.Timestamp.now(self.io, .real);
        j.running_at = null;
        if (self.stopping) return error.Canceled;
        self.ready.append(&j.queue_node);
        j.queued = true;
        self.waiting += 1;
        self.ensureWorkersLocked();
        self.work.signal(self.io);
        self.progress.broadcast(self.io);
    }

    /// finish records a job body's result, keeping a cancellation that arrived
    /// while it ran, and wakes every waiter.
    pub fn finish(self: *JobQueue, j: *Job, result: anyerror!Result) anyerror!Result {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (j.running) self.running -= 1;
        j.running = false;
        j.queued = false;
        if (j.done == null) {
            j.done = .{
                .spawned_at = j.spawned_at,
                .queued_at = j.queued_at orelse .zero,
                .running_at = j.running_at orelse .zero,
                .done_at = std.Io.Timestamp.now(self.io, .real),
                .result = result,
            };
        }
        const done = j.done.?;
        self.progress.broadcast(self.io);
        return done.result;
    }

    /// await waits for `j`, running queued jobs on this thread while it waits
    /// (see the file comment: this is what keeps waits from deadlocking the
    /// pool).
    pub fn await(self: *JobQueue, j: *Job) anyerror!Result {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            if (j.done) |done| {
                self.mutex.unlock(self.io);
                return done.result;
            }
            if (!j.queued and !j.running) {
                // Never started.
                self.mutex.unlock(self.io);
                return error.NotStarted;
            }
            if (self.ready.first == null) {
                // `j` runs elsewhere and nothing is queued: sleep until a
                // completion (or an enqueue or cancel) wakes us.
                self.progress.wait(self.io, &self.mutex) catch {};
                self.mutex.unlock(self.io);
                continue;
            }
            self.mutex.unlock(self.io);
            _ = self.tryRunOne();
        }
    }

    /// awaitAny waits until one of `watched` has a recorded outcome and
    /// returns it, running queued jobs on this thread while it waits (see the
    /// file comment: helping is what keeps waits from deadlocking the pool).
    /// At least one watched job must be admitted; if none was started, it
    /// returns error.NotStarted like await.
    pub fn awaitAny(self: *JobQueue, watched: []const *Job) anyerror!*Job {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            var started = false;
            for (watched) |j| {
                if (j.done != null) {
                    self.mutex.unlock(self.io);
                    return j;
                }
                if (j.queued or j.running) started = true;
            }
            if (!started) {
                // Never started.
                self.mutex.unlock(self.io);
                return error.NotStarted;
            }
            if (self.ready.first == null) {
                // Every watched job runs elsewhere and nothing is queued:
                // sleep until a completion (or an enqueue or cancel) wakes us.
                self.progress.wait(self.io, &self.mutex) catch {};
                self.mutex.unlock(self.io);
                continue;
            }
            self.mutex.unlock(self.io);
            _ = self.tryRunOne();
        }
    }

    /// tryRunOne runs one queued job on the calling thread, reporting whether
    /// it found any work. It is the helping primitive behind await/awaitAny.
    pub fn tryRunOne(self: *JobQueue) bool {
        self.mutex.lockUncancelable(self.io);
        const j = self.popLocked() orelse {
            self.mutex.unlock(self.io);
            return false;
        };
        self.mutex.unlock(self.io);
        _ = j.runAsync() catch {};
        return true;
    }

    /// State is a snapshot of a job's queue-guarded lifecycle: waiting in the
    /// ready list (queued), popped by a worker (running), or finished with an
    /// outcome (done). A job with none of the three is spawned: it exists but
    /// has not been admitted to the queue. queued and running are mutually
    /// exclusive; done may briefly coexist with running after a cancel of a
    /// running body. The timestamps are the job's transition times, copied out
    /// under the same mutex.
    pub const State = struct {
        queued: bool,
        running: bool,
        done: ?JobDone,
        spawned_at: std.Io.Timestamp,
        queued_at: ?std.Io.Timestamp,
        running_at: ?std.Io.Timestamp,
    };

    /// state snapshots `j`'s lifecycle state under the queue mutex.
    pub fn state(self: *JobQueue, j: *Job) State {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .queued = j.queued,
            .running = j.running,
            .done = j.done,
            .spawned_at = j.spawned_at,
            .queued_at = j.queued_at,
            .running_at = j.running_at,
        };
    }

    /// cancel records a cancellation, unlinks a queued job so it is never run
    /// (or walked after it is freed), and wakes every waiter.
    pub fn cancel(self: *JobQueue, j: *Job) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (j.queued) {
            self.ready.remove(&j.queue_node);
            j.queued = false;
            self.waiting -= 1;
        }
        if (j.done == null) {
            j.done = .{
                .spawned_at = j.spawned_at,
                .queued_at = j.queued_at orelse .zero,
                .running_at = j.running_at orelse .zero,
                .done_at = std.Io.Timestamp.now(self.io, .real),
                .result = error.Canceled,
            };
        }
        self.progress.broadcast(self.io);
    }

    /// notify wakes every waiter. Job state transitions that happen outside
    /// the queue mutex use it to publish completion.
    pub fn notify(self: *JobQueue) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.progress.broadcast(self.io);
    }

    /// popLocked removes the next runnable job from `ready`, skipping canceled
    /// ones, and marks it running. Called with the mutex held.
    fn popLocked(self: *JobQueue) ?*Job {
        while (self.ready.popFirst()) |node| {
            self.waiting -= 1;
            const j = jobFromNode(node);
            j.queued = false;
            if (j.done != null) continue; // canceled while queued
            j.running = true;
            j.running_at = std.Io.Timestamp.now(self.io, .real);
            self.running += 1;
            return j;
        }
        return null;
    }

    /// ensureWorkersLocked grows the pool to one worker per waiting job, up to
    /// max_workers. Called with the mutex held.
    fn ensureWorkersLocked(self: *JobQueue) void {
        if (self.stopping) return;
        const wanted = @min(self.max_workers, self.waiting);
        while (self.threads.items.len < wanted) {
            const t = std.Thread.spawn(.{}, workerMain, .{self}) catch return;
            self.threads.appendAssumeCapacity(t);
        }
    }

    fn workerMain(self: *JobQueue) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.ready.first == null and !self.stopping) {
                self.idle += 1;
                self.work.wait(self.io, &self.mutex) catch {};
                self.idle -= 1;
            }
            if (self.ready.first == null) {
                // Stopping, and nothing left to run.
                self.mutex.unlock(self.io);
                return;
            }
            const j = self.popLocked() orelse {
                self.mutex.unlock(self.io);
                if (self.stopping) return;
                continue;
            };
            self.mutex.unlock(self.io);
            _ = j.runAsync() catch {};
        }
    }
};

/// jobFromNode recovers the job a queue node belongs to.
fn jobFromNode(node: *std.DoublyLinkedList.Node) *Job {
    // queue_node sits at an offset that is a multiple of the job's alignment
    // (it is a field of Job itself), so the node address is job-aligned.
    return @alignCast(@fieldParentPtr("queue_node", node));
}

test {
    std.testing.refAllDecls(@This());
}
