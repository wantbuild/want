//! JobQueue is the per-parent scheduler and resource gate. There is one queue
//! per Job that has children, plus System.jobs for root jobs. A queue owns the
//! ResourceSet that bounds its owner's subtree: a claim walks the parent chain,
//! reserving on each queue root-first, and blocks on the first queue that is
//! full. A Job parked in a claim sits in `ready` and is reported as running
//! with its queuing_since set; an executing Job sits in `running`. Either list
//! may be entered and left many times over one Job's life.
//!
//! Claims fully replace admission: a Job is registered and its task spawned as
//! soon as it starts, then it claims and releases resources from its parent
//! queue until it is done. A Job that ends releases everything it holds (see
//! Job.releaseAll); finish records the outcome and wakes awaiters.

const std = @import("std");
const job_mod = @import("job.zig");
const Job = job_mod.Job;
const JobDone = @import("ctx.zig").JobInfo.Done;
const Result = job_mod.Result;
const Cost = @import("resource.zig").Cost;
const ResourceSet = @import("resource.zig").ResourceSet;

pub const JobQueue = struct {
    io: std.Io,
    /// owner is the Job whose children this queue serves (null for the root
    /// queue, whose children are the root jobs).
    owner: ?*Job,
    /// resources gates the owner's subtree; capacity is owner.budget (or
    /// System.budget for the root queue).
    resources: ResourceSet,

    mutex: std.Io.Mutex = .init,
    /// progress wakes awaiters whenever a Job's done changes.
    progress: std.Io.Condition = .init,
    /// running links executing Jobs through Job.run_node.
    running: std.DoublyLinkedList = .{},
    /// ready links Jobs parked in a claim through Job.queue_node.
    ready: std.DoublyLinkedList = .{},
    running_count: usize = 0,
    stopping: bool = false,

    pub fn init(io: std.Io, owner: ?*Job, budget: Cost) JobQueue {
        return .{
            .io = io,
            .owner = owner,
            .resources = ResourceSet.init(io, budget),
        };
    }

    /// deinit stops the queue and joins every Job it still tracks. Job.deinit
    /// cancels and joins its children first, so this is a fallback used by the
    /// root queue's shutdown.
    pub fn deinit(self: *JobQueue) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.progress.broadcast(self.io);
        self.mutex.unlock(self.io);

        while (true) {
            self.mutex.lockUncancelable(self.io);
            var node = self.running.first;
            var from_ready = false;
            if (node == null) {
                node = self.ready.first;
                from_ready = true;
            }
            self.mutex.unlock(self.io);
            const n = node orelse break;
            const j = if (from_ready) jobFromQueueNode(n) else jobFromRunNode(n);
            j.cancel();
            j.joinTask();
        }

        self.running = .{};
        self.ready = .{};
        self.running_count = 0;
    }

    /// register starts tracking `j` as executing. Called by Job.start before
    /// the task is spawned.
    pub fn register(self: *JobQueue, j: *Job) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        j.running = true;
        j.running_at = std.Io.Timestamp.now(self.io, .real);
        self.running.append(&j.run_node);
        self.running_count += 1;
        self.progress.broadcast(self.io);
    }

    /// finish records a Job body's result, keeping a cancellation that arrived
    /// while it ran, and wakes awaiters.
    pub fn finish(self: *JobQueue, j: *Job, result: anyerror!Result) anyerror!Result {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.unlinkLocked(j);
        if (j.done == null) {
            const now = std.Io.Timestamp.now(self.io, .real);
            closeQueuing(j, now);
            j.done = .{
                .spawned_at = j.spawned_at,
                .running_at = j.running_at orelse .zero,
                .done_at = now,
                .queued_acc = j.queued_acc,
                .result = result,
            };
        }
        self.progress.broadcast(self.io);
        return j.done.?.result;
    }

    /// await waits for `j` to record an outcome.
    pub fn await(self: *JobQueue, j: *Job) anyerror!Result {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (j.done) |done| return done.result;
            if (!j.queuing and !j.running) return error.NotStarted;
            self.progress.wait(self.io, &self.mutex) catch {};
        }
    }

    /// awaitAny waits until one of `watched` has a recorded outcome and returns
    /// it. At least one watched Job must have been started, or it returns
    /// error.NotStarted like await.
    pub fn awaitAny(self: *JobQueue, watched: []const *Job) anyerror!*Job {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            var started = false;
            for (watched) |j| {
                if (j.done != null) return j;
                if (j.queuing or j.running) started = true;
            }
            if (!started) return error.NotStarted;
            self.progress.wait(self.io, &self.mutex) catch {};
        }
    }

    pub const State = struct {
        running: bool,
        queuing: bool,
        done: ?JobDone,
        spawned_at: std.Io.Timestamp,
        running_at: ?std.Io.Timestamp,
        queued_acc: std.Io.Duration,
        queuing_since: ?std.Io.Timestamp,
    };

    /// state snapshots `j`'s lifecycle state under the queue mutex.
    pub fn state(self: *JobQueue, j: *Job) State {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .running = j.running,
            .queuing = j.queuing,
            .done = j.done,
            .spawned_at = j.spawned_at,
            .running_at = j.running_at,
            .queued_acc = j.queued_acc,
            .queuing_since = j.queuing_since,
        };
    }

    /// cancel records a cancellation, unlinks `j`, cancels its task, and wakes
    /// every waiter. It returns whether the Job was live (running, possibly
    /// parked in a claim): a live body owns its scratch-dir handle until
    /// runAsync finishes.
    pub fn cancel(self: *JobQueue, j: *Job) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const was_live = j.queuing or j.running;
        self.unlinkLocked(j);
        if (j.done == null) {
            const now = std.Io.Timestamp.now(self.io, .real);
            closeQueuing(j, now);
            j.done = .{
                .spawned_at = j.spawned_at,
                .running_at = j.running_at orelse .zero,
                .done_at = now,
                .queued_acc = j.queued_acc,
                .result = error.Canceled,
            };
        }
        // A running body unwinds at its next cancellation point; finish()
        // keeps the recorded Canceled. The handle is only *asked* to cancel
        // here: JoinHandle.cancel waits for the task to exit, and the exiting
        // body takes this same mutex in finish(), so joining must happen
        // outside the lock (Job.deinit and JobQueue.deinit join).
        if (j.handle) |*h| {
            if (h.awaitable) |awaitable| awaitable.cancel();
        }
        self.progress.broadcast(self.io);
        return was_live;
    }

    /// closeQueuing folds an in-flight wait into `j.queued_acc`, so a
    /// finished job's recorded queued time includes the wait it was in when
    /// its outcome was recorded. Idempotent.
    fn closeQueuing(j: *Job, now: std.Io.Timestamp) void {
        const since = j.queuing_since orelse return;
        if (now.nanoseconds > since.nanoseconds) {
            j.queued_acc.nanoseconds += now.nanoseconds - since.nanoseconds;
        }
        j.queuing_since = null;
    }

    /// unlinkLocked removes `j` from whichever of `ready`/`running` holds it.
    fn unlinkLocked(self: *JobQueue, j: *Job) void {
        if (j.queuing) {
            self.ready.remove(&j.queue_node);
            j.queuing = false;
        }
        if (j.running) {
            self.running.remove(&j.run_node);
            j.running = false;
            self.running_count -= 1;
        }
    }
};

/// jobFromRunNode recovers the Job a running-list node belongs to.
pub fn jobFromRunNode(node: *std.DoublyLinkedList.Node) *Job {
    return @alignCast(@fieldParentPtr("run_node", node));
}

/// jobFromQueueNode recovers the Job a ready-list node belongs to.
pub fn jobFromQueueNode(node: *std.DoublyLinkedList.Node) *Job {
    return @alignCast(@fieldParentPtr("queue_node", node));
}

test {
    std.testing.refAllDecls(@This());
}
