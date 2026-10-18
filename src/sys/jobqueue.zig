//! JobQueue is the job admission queue behind System. `start` enqueues a job;
//! the queue admits jobs whose declared resource request fits and runs each
//! admitted job as a zio runtime task (System.runtime). A job whose request
//! would exhaust a limit stays queued: it is retried whenever an admitted job
//! finishes and releases its reservation, so no subtree ever holds more than
//! its ceiling even though every runnable job runs concurrently.
//!
//! Concurrency is not bounded by a worker pool: a task per admitted job is
//! cheap, and a task that waits on children parks without occupying an OS
//! thread. That also removes the old pool's starvation hazard, where a worker
//! blocked on a child held the slot its child needed; a parent parks instead.
//!
//! Cancellation is queue-level: cancel records error.Canceled as the job's
//! result, unlinks a queued job, cancels the subtree, kills the container, and
//! wakes every waiter. A running job's task is also asked to cancel, so its
//! body unwinds at its next cancellation point; the recorded result wins over
//! anything the body reports afterwards.

const std = @import("std");
const zio = @import("zio");
const job_mod = @import("job.zig");
const Job = job_mod.Job;
const JobDone = @import("ctx.zig").JobInfo.Done;
const Result = job_mod.Result;
const Resources = @import("resource.zig").Resources;

/// ResourceRequestFn reports what resources the task `task` would claim if it
/// ran under `limit`. The queue reserves the amount before admitting the job,
/// so an op whose body would block on a claim is queued instead. It must be
/// pure and cheap: admission calls it under the queue mutex.
pub const ResourceRequestFn = *const fn (
    userdata: *anyopaque,
    task: job_mod.Task,
    limit: Resources,
) Resources;

pub const JobQueue = struct {
    /// io is the System's io handle, used for the queue's own mutex and
    /// condition waits.
    io: std.Io,
    /// rt spawns and cancels the task that runs each admitted job.
    rt: *zio.Runtime,
    resources_for: ResourceRequestFn,
    resources_userdata: *anyopaque,

    mutex: std.Io.Mutex = .init,
    /// progress wakes waiters whenever a job is enqueued, admitted, completes,
    /// or is canceled.
    progress: std.Io.Condition = .init,
    /// ready is the FIFO of jobs waiting for admission, linked through
    /// Job.queue_node. A canceled job is unlinked, so the list never holds a
    /// freed job.
    ready: std.DoublyLinkedList = .{},
    /// running is every admitted job that has not finished, linked through
    /// Job.run_node. Shutdown cancels and joins each.
    running: std.DoublyLinkedList = .{},
    /// waiting counts jobs in `ready`.
    waiting: usize = 0,
    /// running counts admitted jobs that have not finished.
    running_count: usize = 0,
    stopping: bool = false,

    pub fn init(
        io: std.Io,
        rt: *zio.Runtime,
        resources_for: ResourceRequestFn,
        resources_userdata: *anyopaque,
    ) JobQueue {
        return .{
            .io = io,
            .rt = rt,
            .resources_for = resources_for,
            .resources_userdata = resources_userdata,
        };
    }

    /// deinit stops admission and cancels and joins every admitted job. It
    /// must not hold the mutex while joining: a finishing task takes the mutex
    /// in finish().
    pub fn deinit(self: *JobQueue) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.progress.broadcast(self.io);
        self.mutex.unlock(self.io);

        while (true) {
            self.mutex.lockUncancelable(self.io);
            const node = self.running.first;
            self.mutex.unlock(self.io);
            const n = node orelse break;
            const j = jobFromRunNode(n);
            // The job may have finished between reading the head and here;
            // cancelAndJoinTask is a no-op for a finished task.
            cancelAndJoinTask(j);
        }

        self.ready = .{};
        self.waiting = 0;
        self.running_count = 0;
    }

    /// start enqueues `j` for admission and tries to admit queued jobs.
    pub fn start(self: *JobQueue, j: *Job) !void {
        self.mutex.lockUncancelable(self.io);
        if (j.queued or j.running) {
            self.mutex.unlock(self.io);
            return error.AlreadyStarted;
        }
        j.done = null;
        j.queued_at = std.Io.Timestamp.now(self.io, .real);
        j.running_at = null;
        if (self.stopping) {
            self.mutex.unlock(self.io);
            return error.Canceled;
        }
        self.ready.append(&j.queue_node);
        j.queued = true;
        self.waiting += 1;
        self.progress.broadcast(self.io);
        self.drainLocked();
        self.mutex.unlock(self.io);
    }

    /// finish records a job body's result, keeping a cancellation that arrived
    /// while it ran, releases its admission reservation, and admits whatever
    /// queued jobs now fit.
    pub fn finish(self: *JobQueue, j: *Job, result: anyerror!Result) anyerror!Result {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (j.running) {
            self.running.remove(&j.run_node);
            self.running_count -= 1;
            j.running = false;
        }
        j.queued = false;
        if (j.admission) |reservation| {
            j.admission = null;
            reservation.release();
        }
        if (j.done == null) {
            j.done = .{
                .spawned_at = j.spawned_at,
                .queued_at = j.queued_at orelse .zero,
                .running_at = j.running_at orelse .zero,
                .done_at = std.Io.Timestamp.now(self.io, .real),
                .result = result,
            };
        }
        self.progress.broadcast(self.io);
        self.drainLocked();
        return j.done.?.result;
    }

    /// await waits for `j` to record an outcome.
    pub fn await(self: *JobQueue, j: *Job) anyerror!Result {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (j.done) |done| return done.result;
            if (!j.queued and !j.running) return error.NotStarted;
            self.progress.wait(self.io, &self.mutex) catch {};
        }
    }

    /// awaitAny waits until one of `watched` has a recorded outcome and returns
    /// it. At least one watched job must be admitted; if none was started, it
    /// returns error.NotStarted like await.
    pub fn awaitAny(self: *JobQueue, watched: []const *Job) anyerror!*Job {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            var started = false;
            for (watched) |j| {
                if (j.done != null) return j;
                if (j.queued or j.running) started = true;
            }
            if (!started) return error.NotStarted;
            self.progress.wait(self.io, &self.mutex) catch {};
        }
    }

    /// State is a snapshot of a job's queue-guarded lifecycle: waiting for
    /// admission (queued), admitted and running as a task, or finished with an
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

    /// cancel records a cancellation, unlinks a queued job so it is never
    /// admitted, cancels a running job's task, and wakes every waiter. It
    /// returns whether the body was running: a running body still owns the
    /// job's scratch-dir handle until runAsync finishes.
    pub fn cancel(self: *JobQueue, j: *Job) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const body_running = j.running;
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
        // A running body unwinds at its next cancellation point; finish()
        // keeps the recorded Canceled. The handle is only *asked* to cancel
        // here: JoinHandle.cancel waits for the task to exit, and the exiting
        // body takes this same mutex in finish(), so joining must happen
        // outside the lock (the queue's shutdown and Job.deinit join).
        if (j.running) {
            if (j.handle) |*h| {
                if (h.awaitable) |awaitable| awaitable.cancel();
            }
        }
        self.progress.broadcast(self.io);
        return body_running;
    }

    /// drainLocked admits every queued job whose declared request fits right
    /// now; jobs that do not fit stay queued and are retried on the next
    /// release. Called with the mutex held.
    fn drainLocked(self: *JobQueue) void {
        if (self.stopping) return;
        var node = self.ready.first;
        while (node) |n| {
            const next = n.next;
            const j = jobFromNode(n);
            const request = self.resources_for(self.resources_userdata, j.task, j.limit);
            const acquired = j.tryAcquire(request) catch |err| {
                // A request larger than the job's own limit can never fit;
                // fail the job instead of leaving it queued forever.
                self.ready.remove(n);
                j.queued = false;
                self.waiting -= 1;
                j.done = .{
                    .spawned_at = j.spawned_at,
                    .queued_at = j.queued_at orelse .zero,
                    .running_at = .zero,
                    .done_at = std.Io.Timestamp.now(self.io, .real),
                    .result = err,
                };
                node = next;
                continue;
            };
            const reservation = acquired orelse {
                node = next;
                continue;
            };
            self.ready.remove(n);
            j.queued = false;
            self.waiting -= 1;
            j.admission = reservation;
            j.running = true;
            j.running_at = std.Io.Timestamp.now(self.io, .real);
            self.running_count += 1;
            self.running.append(&j.run_node);
            j.handle = self.rt.spawn(runJobTask, .{j}) catch |err| {
                // Spawning failed (out of memory). Record the failure and
                // release the reservation so other jobs can proceed.
                self.running.remove(&j.run_node);
                self.running_count -= 1;
                j.running = false;
                j.admission = null;
                reservation.release();
                j.done = .{
                    .spawned_at = j.spawned_at,
                    .queued_at = j.queued_at orelse .zero,
                    .running_at = .zero,
                    .done_at = std.Io.Timestamp.now(self.io, .real),
                    .result = err,
                };
                node = next;
                continue;
            };
            node = next;
        }
    }
};

/// runJobTask is the runtime task body for an admitted job. runAsync records
/// the outcome through finish, so the task itself has no result.
fn runJobTask(j: *Job) void {
    _ = j.runAsync() catch {};
    // Reap the background task-file setup inside the job's own task; it has
    // almost always finished by now, and joining here keeps its handle from
    // outliving the job.
    j.joinSetup();
}

/// cancelAndJoinTask asks a running job's task to stop and waits for it to
/// exit. Called without the queue mutex held (join waits on the body, whose
/// finish takes the mutex).
fn cancelAndJoinTask(j: *Job) void {
    if (j.handle) |*h| {
        h.cancel();
        j.handle = null;
    }
}

/// jobFromNode recovers the job a queue node belongs to.
fn jobFromNode(node: *std.DoublyLinkedList.Node) *Job {
    // queue_node sits at an offset that is a multiple of the job's alignment
    // (it is a field of Job itself), so the node address is job-aligned.
    return @alignCast(@fieldParentPtr("queue_node", node));
}

/// jobFromRunNode recovers the job a running-list node belongs to.
fn jobFromRunNode(node: *std.DoublyLinkedList.Node) *Job {
    return @alignCast(@fieldParentPtr("run_node", node));
}

test {
    std.testing.refAllDecls(@This());
}
