const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");
const resource = @import("resource.zig");
const jobs = @import("job.zig");
const sys = @import("sys.zig");

/// Ctx is the API exposed to programs running inside a Job, and the handle
/// executors receive. It is a by-value, erased handle: `userdata` names the
/// implementation's state (a *Job for the built-in runtime) and `vtable`
/// its method table. Construct one with Job.ctx; pass it around by value.
const Ctx = @This();

pub const Task = jobs.Task;
pub const Cost = resource.Cost;
pub const Result = jobs.Result;
pub const ClaimError = jobs.ClaimError;
pub const LogWriter = jobs.LogWriter;
pub const LogName = jobs.LogName;

userdata: *anyopaque,
vtable: *const VTable(anyopaque),
io: std.Io,
allocator: std.mem.Allocator,
store: stores.RW,
/// mycelium is the System's trusted Mycelium context (borrowed; it outlives
/// the job). It shares a post cache across every job, so a value repeated
/// across jobs is hashed once.
mycelium: *myc.Ctx,
/// budget is the job's spawn-time resource ceiling.
budget: Cost,

/// Input is a task, paired with a store that can read from it.
pub const Input = struct {
    task: Task,
    store: stores.RO,
};

/// Future is a handle to a started child job's result, awaited through the
/// system's JobQueue. It may be awaited more than once: every await returns
/// the recorded result.
pub const Future = struct {
    job: *jobs.Job,

    pub fn await(self: Future, io: std.Io) anyerror!Result {
        _ = io;
        return self.job.await();
    }
};

/// JobHandle is used to refer to a child Job.
pub const JobHandle = u32;

// JobInfo is a sumary of all the Job information
pub const JobInfo = struct {
    task: Task,
    /// fqid is the fully-qualified id of the root job this job belongs to.
    fqid: sys.FQJobID,
    /// state is the job's lifecycle: spawned until the job's task is started,
    /// running from then on (including while it waits in a claim for queue
    /// resources), done once it has an outcome.
    state: union(jobs.JobState) {
        spawned: Spawned,
        running: Running,
        done: Done,
    },

    pub const Spawned = struct {
        spawned_at: std.Io.Timestamp,
    };

    pub const Running = struct {
        spawned_at: std.Io.Timestamp,
        running_at: std.Io.Timestamp,
        /// queued_acc is the cumulative time this job has spent queuing
        /// (parked in claims) before now, and queuing_since is when the
        /// current wait started, or null when the job is not waiting. Total
        /// time spent queuing = queued_acc + (now - queuing_since when set).
        queued_acc: std.Io.Duration,
        queuing_since: ?std.Io.Timestamp,
    };

    // Done is information only available when the job is done.
    pub const Done = struct {
        spawned_at: std.Io.Timestamp,
        running_at: std.Io.Timestamp,
        done_at: std.Io.Timestamp,
        /// queued_acc is the total time the job spent queuing over its life.
        queued_acc: std.Io.Duration,

        result: anyerror!Result,
    };

    /// opName returns the task's op name. The name lives in the packed Task,
    /// so the slice aliases `self` (see SmallString.str).
    pub fn opName(self: *const JobInfo) []const u8 {
        return std.mem.asBytes(&self.task)[0..self.task.op_name.len];
    }
};

/// VTable is the method table an implementation of Ctx provides. The
/// implementation's methods take a typed `*T` receiver; cast the table to
/// VTable(anyopaque) at comptime and point a Ctx at it to erase it (see
/// cast, and Job's job_ctx_vtable_erased).
pub fn VTable(T: type) type {
    return struct {
        pub const InfoFn = *const fn (self: *T) JobInfo;
        pub const InputFn = *const fn (self: *T) Input;
        pub const OutputFn = *const fn (self: *T) ?jobs.Result;
        pub const SetOutputFn = *const fn (self: *T, result: jobs.Result) void;
        pub const ClaimFn = *const fn (self: *T, resources: Cost) jobs.ClaimError!void;
        pub const ReleaseFn = *const fn (self: *T, resources: Cost) void;
        pub const OpenLogFn = *const fn (self: *T, name: jobs.LogName) *jobs.LogWriter;
        pub const DirFn = *const fn (self: *T) anyerror!std.Io.Dir;
        pub const KillPgidFn = *const fn (self: *T) *std.atomic.Value(i32);
        pub const LookupPortFn = *const fn (self: *T, port: sys.System.MycPort) ?sys.Capability;
        pub const SystemFn = *const fn (self: *T) *sys.System;

        pub const SpawnFn = *const fn (self: *T, task: Task, child_limit: Cost) anyerror!JobHandle;
        pub const StartFn = *const fn (self: *T, jid: JobHandle) anyerror!void;
        pub const CancelFn = *const fn (self: *T, jid: JobHandle) anyerror!void;
        pub const FutureFn = *const fn (self: *T, jid: JobHandle) anyerror!Future;
        pub const InspectFn = *const fn (self: *T, jid: JobHandle) anyerror!JobInfo;
        pub const AwaitAnyFn = *const fn (self: *T, watching: []const JobHandle) anyerror!JobHandle;

        pub const HookFn = *const fn (self: *T, state: ?*anyopaque) void;

        // For this Job.
        info: InfoFn,
        input: InputFn,
        output: OutputFn,
        set_output: SetOutputFn,
        claim: ClaimFn,
        release: ReleaseFn,
        dir: DirFn,
        open_log: OpenLogFn,
        kill_pgid: KillPgidFn,
        lookup_port: LookupPortFn,
        system: SystemFn,
        hook: HookFn,

        // For child Jobs.
        spawn: SpawnFn,
        start: StartFn,
        future: FutureFn,
        cancel: CancelFn,
        inspect: InspectFn,
        await_any: AwaitAnyFn,

        /// cast erases (or restores) the receiver type of every entry, so a
        /// VTable(Job) can be built into the *const VTable(anyopaque) a Ctx
        /// points at.
        pub fn cast(self: @This(), comptime U: type) VTable(U) {
            return .{
                .spawn = @ptrCast(self.spawn),
                .start = @ptrCast(self.start),
                .cancel = @ptrCast(self.cancel),
                .future = @ptrCast(self.future),
                .inspect = @ptrCast(self.inspect),
                .await_any = @ptrCast(self.await_any),

                .info = @ptrCast(self.info),
                .output = @ptrCast(self.output),
                .set_output = @ptrCast(self.set_output),
                .claim = @ptrCast(self.claim),
                .release = @ptrCast(self.release),
                .input = @ptrCast(self.input),
                .open_log = @ptrCast(self.open_log),
                .dir = @ptrCast(self.dir),
                .kill_pgid = @ptrCast(self.kill_pgid),
                .lookup_port = @ptrCast(self.lookup_port),
                .system = @ptrCast(self.system),
                .hook = @ptrCast(self.hook),
            };
        }
    };
}

/// spawn creates a child job but does not start it yet.
pub fn spawn(self: Ctx, child_task: Task, child_limit: Cost) !JobHandle {
    return try self.vtable.spawn(self.userdata, child_task, child_limit);
}

/// start starts a child job.
pub fn start(self: Ctx, child: JobHandle) !void {
    return try self.vtable.start(self.userdata, child);
}

/// future returns a handle to a started child job, so the parent can await
/// the child's Result without a Job handle. An unknown id reports
/// error.InvalidJobID; a child that was never started reports
/// error.JobNotStarted. The handle may be awaited more than once:
/// awaiting returns the recorded result.
pub fn future(self: Ctx, child_id: JobHandle) !Future {
    return try self.vtable.future(self.userdata, child_id);
}

/// claim reserves `resources` on this job, pulling from its parent queue and
/// every ancestor queue. The reserved memory is available to the job's
/// allocator (Ctx.allocator) without blocking or acquiring queue capacity
/// again. It fails with ResourceLimitExceeded when the addition would pass this
/// job's budget and ResourceDeadlock when an ancestor could never grant it;
/// otherwise it blocks until the resources are available. The allocator never
/// blocks: if capacity is unavailable it immediately reports OutOfMemory, so
/// call claim first to wait for capacity.
pub fn claim(self: Ctx, resources: Cost) ClaimError!void {
    return self.vtable.claim(self.userdata, resources);
}

/// release returns up to `resources` from this job's claimed resources.
pub fn release(self: Ctx, resources: Cost) void {
    return self.vtable.release(self.userdata, resources);
}

pub fn inspect(self: Ctx, id: JobHandle) !JobInfo {
    return try self.vtable.inspect(self.userdata, id);
}

pub fn cancel(self: Ctx, id: JobHandle) !void {
    return try self.vtable.cancel(self.userdata, id);
}

/// awaitAny blocks until at least one of the watched child jobs is done,
/// then returns the id of the first watched job that has completed. A job
/// that is already done is returned immediately. While it waits it runs
/// ready jobs on this thread, so a waiter never starves the pool its own
/// children need.
pub fn awaitAny(self: Ctx, watching: []const JobHandle) !JobHandle {
    return try self.vtable.await_any(self.userdata, watching);
}

/// info returns information about this job: its task, fqid, out-of-band
/// output, and lifecycle state.
pub fn info(self: Ctx) JobInfo {
    return self.vtable.info(self.userdata);
}

/// output returns the job's out-of-band result slot, recorded by setOutput.
/// It is executor scratch, not the job's outcome: an executor whose program
/// hands its result back through a syscall (the wasm executor's `output`)
/// reads it here once the program finishes, and returns it as the job's
/// result. The recorded outcome is info().state.done.result after completion.
pub fn output(self: Ctx) ?Result {
    return self.vtable.output(self.userdata);
}

/// fqid returns the fully-qualified id of the root job this job belongs to.
pub fn fqid(self: Ctx) sys.FQJobID {
    return self.info().fqid;
}

/// setOutput records `result` in the job's out-of-band result slot (see
/// output). An executor whose program hands its result back through a syscall
/// writes it here; the executor returns it once the program finishes.
pub fn setOutput(self: Ctx, result: Result) void {
    self.vtable.set_output(self.userdata, result);
}

/// input returns the job's task paired with the store its input was posted to.
pub fn input(self: Ctx) Input {
    return self.vtable.input(self.userdata);
}

/// lookupPort attempts to resolve a Port.
pub fn lookupPort(self: Ctx, port: sys.System.MycPort) ?sys.Capability {
    return self.vtable.lookup_port(self.userdata, port);
}

/// system returns the System this job runs in. Host-side readers (the job-log
/// op) use it to reach the state dir and the task cache without exposing Job
/// internals.
pub fn system(self: Ctx) *sys.System {
    return self.vtable.system(self.userdata);
}

/// openLog opens a log stream and returns its LogWriter. Programs that only
/// want buffered writes call `openLog(name).writer()`; host-side code (e.g. a
/// container's stdio plumbing) can reach the open file through the returned
/// LogWriter.
pub fn openLog(self: Ctx, name: jobs.LogName) *LogWriter {
    return self.vtable.open_log(self.userdata, name);
}

/// dir returns the job's private scratch directory, blocking until its
/// delayed setup completes.
pub fn dir(self: Ctx) !std.Io.Dir {
    return self.vtable.dir(self.userdata);
}

/// kill_pgid is the process group of the long-running container this job's
/// executor is currently waiting on (0 = none). Host-side code sets it
/// around a blocking wait so cancellation can kill the container first.
pub fn kill_pgid(self: Ctx) *std.atomic.Value(i32) {
    return self.vtable.kill_pgid(self.userdata);
}

/// hook associates `state` with this job: the running task publishes
/// executor-private data for readers (the job-tree renderer). The state's
/// memory is the caller's: it must stay valid until unhook is called, and
/// must not be freed before unhook returns. Hooking replaces any previously
/// hooked state.
pub fn hook(self: Ctx, state: *anyopaque) void {
    self.vtable.hook(self.userdata, state);
}

/// unhook clears this job's task state. It takes the backend's write lock, so
/// it cannot return while a viewer is inside a read callback; the caller may
/// free the state's memory once it has returned.
pub fn unhook(self: Ctx) void {
    self.vtable.hook(self.userdata, null);
}
