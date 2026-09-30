const std = @import("std");
const stores = @import("stores");
const resource = @import("resource.zig");
const jobs = @import("job.zig");
const sys = @import("sys.zig");

/// Ctx is the API exposed to programs running inside a Job, and the handle
/// executors receive. It is a by-value, erased handle: `userdata` names the
/// implementation's state (a *Job for the built-in runtime) and `vtable`
/// its method table. Construct one with Job.ctx; pass it around by value.
const Ctx = @This();

userdata: *anyopaque,
vtable: *const VTable(anyopaque),
io: std.Io,
allocator: std.mem.Allocator,
store: stores.RW,
/// limits is the job's spawn-time resource ceiling.
limits: Resources,

pub const Task = jobs.Task;
pub const Resources = resource.Resources;
pub const JobID = jobs.JobID;
pub const JobFuture = jobs.JobFuture;
pub const Result = jobs.Result;
pub const JobInfo = jobs.JobInfo;
pub const Reservation = jobs.Reservation;
pub const ClaimError = jobs.ClaimError;
pub const LogWriter = jobs.LogWriter;

/// FQJobID is the fully-qualified id of a root job (see sys.FQJobID).
pub const FQJobID = sys.FQJobID;

/// VTable is the method table an implementation of Ctx provides. The
/// implementation's methods take a typed `*T` receiver; cast the table to
/// VTable(anyopaque) at comptime and point a Ctx at it to erase it (see
/// cast, and Job's job_ctx_vtable_erased).
pub fn VTable(T: type) type {
    return struct {
        pub const SpawnFn = *const fn (self: *T, task: Task, child_limit: Resources) anyerror!JobID;
        pub const StartFn = *const fn (self: *T, jid: JobID) anyerror!void;
        pub const CancelFn = *const fn (self: *T, jid: JobID) anyerror!void;
        pub const FutureFn = *const fn (self: *T, jid: JobID) anyerror!JobFuture;
        pub const InspectFn = *const fn (self: *T, jid: JobID) anyerror!JobInfo;
        pub const AwaitAnyFn = *const fn (self: *T, watching: []const JobID) anyerror!JobID;

        pub const OutputFn = *const fn (self: *T) *?jobs.Result;
        pub const ClaimFn = *const fn (self: *T, resources: Resources) jobs.ClaimError!jobs.Reservation;
        pub const InputStoreFn = *const fn (self: *T) stores.RO;
        pub const OpenLogFn = *const fn (self: *T, name: []const u8) *jobs.LogWriter;
        pub const DirFn = *const fn (self: *T) std.Io.Dir;
        pub const TaskFn = *const fn (self: *T) Task;
        pub const FQJobIDFn = *const fn (self: *T) sys.FQJobID;
        pub const SystemFn = *const fn (self: *T) *sys.System;
        pub const KillPgidFn = *const fn (self: *T) *std.atomic.Value(i32);

        spawn: SpawnFn,
        start: StartFn,
        cancel: CancelFn,
        future: FutureFn,
        inspect: InspectFn,
        await_any: AwaitAnyFn,
        output: OutputFn,
        claim: ClaimFn,
        input_store: InputStoreFn,
        open_log: OpenLogFn,
        dir: DirFn,
        task: TaskFn,
        fqid: FQJobIDFn,
        system: SystemFn,
        kill_pgid: KillPgidFn,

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
                .output = @ptrCast(self.output),
                .claim = @ptrCast(self.claim),
                .input_store = @ptrCast(self.input_store),
                .open_log = @ptrCast(self.open_log),
                .dir = @ptrCast(self.dir),
                .task = @ptrCast(self.task),
                .fqid = @ptrCast(self.fqid),
                .system = @ptrCast(self.system),
                .kill_pgid = @ptrCast(self.kill_pgid),
            };
        }
    };
}

/// spawn creates a child job but does not start it yet.
pub fn spawn(self: Ctx, child_task: Task, child_limit: Resources) !JobID {
    return try self.vtable.spawn(self.userdata, child_task, child_limit);
}

/// start starts a child job.
pub fn start(self: Ctx, child: JobID) !void {
    return try self.vtable.start(self.userdata, child);
}

/// future returns a handle to a started child job, so the parent can await
/// the child's Result without a Job handle. An unknown id reports
/// error.InvalidJobID; a child that was never started reports
/// error.JobNotStarted. The handle may be awaited more than once:
/// awaiting returns the recorded result.
pub fn future(self: Ctx, child_id: JobID) !JobFuture {
    return try self.vtable.future(self.userdata, child_id);
}

/// output returns the job's out-of-band result slot. An executor whose
/// program hands its result back through a syscall (the wasm executor's
/// `output`) writes the Result here; the executor returns it once the
/// program finishes. The Job owns the slot, so a Ctx stays a plain
/// by-value handle.
pub fn output(self: Ctx) *?Result {
    return self.vtable.output(self.userdata);
}

/// claim reserves resources on this job, pulling from the root down. The
/// executor calls this around the work that needs the resources.
pub fn claim(self: Ctx, resources: Resources) ClaimError!Reservation {
    return self.vtable.claim(self.userdata, resources);
}

pub fn inspect(self: Ctx, id: JobID) !JobInfo {
    return try self.vtable.inspect(self.userdata, id);
}

pub fn cancel(self: Ctx, id: JobID) !void {
    return try self.vtable.cancel(self.userdata, id);
}

/// awaitAny blocks until at least one of the watched child jobs is done,
/// then returns the id of the first watched job that has completed. A job
/// that is already done is returned immediately. While it waits it runs
/// queued jobs on this thread, so a waiter never starves the pool its own
/// children need.
pub fn awaitAny(self: Ctx, watching: []const JobID) !JobID {
    return try self.vtable.await_any(self.userdata, watching);
}

/// post stores `data` in the Ctx's writable store and returns its ref.
pub fn post(self: Ctx, data: []const u8) !stores.CID {
    // REFS-POSSIBLE: callers post guest-controlled raw bytes
    // (exec/wasm/syscall.zig hostPost) that can contain Refs; only the
    // op_name caller provably posts ref-less String data, so the 0 salt
    // cannot be proven correct for every caller.
    return try self.store.post(self.io, 0, data);
}

/// get reads the value `cid` from the Ctx's store, falling back to the
/// job's input store, into `buf`, returning the number of bytes read.
pub fn get(self: Ctx, cid: stores.CID, buf: []u8) !u32 {
    if (self.store.get(self.io, cid, buf)) |len| {
        return len;
    } else |_| {
        return try self.inputStore().get(self.io, cid, buf);
    }
}

/// inputStore returns the store the job's task input was posted to.
pub fn inputStore(self: Ctx) stores.RO {
    return self.vtable.input_store(self.userdata);
}

/// openLog opens a log stream and returns its LogWriter. Programs that only
/// want buffered writes call `openLog(name).writer()`; host-side code (e.g. a
/// container's stdio plumbing) can reach the open file through the returned
/// LogWriter.
pub fn openLog(self: Ctx, name: []const u8) *LogWriter {
    return self.vtable.open_log(self.userdata, name);
}

/// dir returns the job's private scratch directory.
pub fn dir(self: Ctx) std.Io.Dir {
    return self.vtable.dir(self.userdata);
}

/// task returns the job's task.
pub fn task(self: Ctx) Task {
    return self.vtable.task(self.userdata);
}

/// fqid returns the fully-qualified id of the root job this job belongs to.
pub fn fqid(self: Ctx) FQJobID {
    return self.vtable.fqid(self.userdata);
}

/// system returns the System the job runs in.
pub fn system(self: Ctx) *sys.System {
    return self.vtable.system(self.userdata);
}

/// kill_pgid is the process group of the long-running container this job's
/// executor is currently waiting on (0 = none). Host-side code sets it
/// around a blocking wait so cancellation can kill the container first.
pub fn kill_pgid(self: Ctx) *std.atomic.Value(i32) {
    return self.vtable.kill_pgid(self.userdata);
}
