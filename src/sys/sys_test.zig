const std = @import("std");
const System = @import("sys.zig").System;
const Executor = @import("sys.zig").Executor;
const Ctx = @import("ctx.zig");
const FQJobID = @import("sys.zig").FQJobID;
const job_mod = @import("job.zig");
const Task = @import("job.zig").Task;
const Result = @import("job.zig").Result;
const stores = @import("stores");
const lmdb = @import("lmdb");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const zmyc = @import("zigcelium");
const systemLimit = @import("resource.zig").systemLimit;

/// test_exec_state is the dummy userdata of the test executor (never read).
var test_exec_state: u8 = 0;

/// test_executor is a minimal Executor for the sys module's tests, so the job
/// system can be exercised without depending on an executor module. It runs
/// "mvm.identity" (returning the task input) and "test.sleep" (sleeping until
/// the job is cancelled); every other op is unknown.
const test_executor = Executor{
    .userdata = &test_exec_state,
    .init = testExecInit,
    .deinit = testExecDeinit,
    .exec = testExec,
};

fn testExecInit(userdata: *anyopaque, dir: std.Io.Dir, lmdb_env: lmdb.Environment) anyerror!void {
    _ = userdata;
    _ = dir;
    _ = lmdb_env;
}

fn testExecDeinit(userdata: *anyopaque) void {
    _ = userdata;
}

fn testExec(userdata: *anyopaque, system: *System, ctx: *Ctx, task: Task) anyerror!Result {
    _ = userdata;
    _ = system;
    // Copy the packed field out before slicing: a pointer into the packed
    // Task cannot coerce to a normal pointer in Zig 0.17.
    const op_name = task.op_name;
    const op = op_name.str();
    if (std.mem.eql(u8, op, "mvm.identity")) {
        return .{ .ok = .{ .value = task.input } };
    }
    if (std.mem.eql(u8, op, "test.sleep")) {
        std.Io.sleep(ctx.io, std.Io.Duration.fromSeconds(60), .awake) catch {};
        return error.Canceled;
    }
    if (std.mem.eql(u8, op, "test.hook")) {
        // Deliberately never unhooks: the Job must clear a leftover state
        // when the body returns (see Job.runAsync).
        ctx.hook(@ptrCast(&test_hook_state));
        return .{ .ok = .{ .value = task.input } };
    }
    return error.UnknownOp;
}

/// TestState is the state shape the task-state tests hook and view.
const TestState = struct { n: u32 = 0, label: []const u8 = "" };

/// test_hook_state is the global "test.hook" hooks; the test reads it back
/// through Job.viewTaskState.
var test_hook_state: TestState = .{ .n = 7 };

/// readTestState is a Job.viewTaskState callback: it copies the state out.
fn readTestState(out: *TestState, state: *const TestState) anyerror!void {
    out.* = state.*;
}

/// initSystem builds a System for the sys module's tests, backed by
/// test_executor.
fn initSystem(state_dir: std.Io.Dir) !System {
    return System.initTest(state_dir, test_executor);
}

test "system spawns mvm.identity task and awaits result" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();
    const wo = mem.wo();

    const op_name = "mvm.identity";
    const op_list = try myccanon.SmallString.init(op_name);

    const input = try zmyc.makeAnyValue([]const u8, std.testing.io, wo, @as([]const u8, "hello"));

    const task = Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(mem.ro(), task);
    const job = result[1];

    // A root job spawned without an explicit ceiling gets both its limit and
    // its resource set from the caller-provided System.limits.
    try std.testing.expectEqual(system.limits.memory, job.limit.memory);
    try std.testing.expectEqual(system.limits.cpu, job.limit.cpu);
    try std.testing.expectEqual(system.limits.memory, job.budget.memory.capacity);
    try std.testing.expectEqual(system.limits.cpu, job.budget.cpu.capacity);

    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    try std.testing.expectEqual(input.ref.cid, got.ref.cid);
    try std.testing.expectEqual(input._type.ref.cid, got._type.ref.cid);
    try std.testing.expectEqual(input._type.type2.code, got._type.type2.code);
    try std.testing.expectEqual(input._type.type2.data, got._type.type2.data);
}

/// startParentJob builds a job directly (without System.spawn, which starts
/// root jobs immediately) and opens a state directory for it, so a test can
/// spawn children before the parent's task runs.
fn startParentJob(system: *System, op_name: []const u8) !struct { *job_mod.Job, Task } {
    const io = system.io;
    const rw = system.fsstore.rw();
    const op_list = try myccanon.SmallString.init(op_name);
    const task = Task{ .op_name = op_list, .input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "hello")) };

    const fqid = FQJobID.init(io);
    const hex = fqid.toString();
    var path_buf: [4 + 32 + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "job/{s}", .{hex[0..]});
    try system.state_dir.createDirPath(io, path);
    const dir = try system.state_dir.openDir(io, path, .{ .iterate = true });
    const parent = try system.alloc.create(job_mod.Job);
    parent.* = try job_mod.Job.init(system, null, .initReady(dir), rw.ro(), task, fqid, try systemLimit());
    return .{ parent, task };
}

test "a successful job with a running child fails ChildrenStillRunning" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const started = try startParentJob(&system, "mvm.identity");
    const parent = started[0];
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }

    // The child is spawned but never started, so it cannot be done when the
    // parent's task exits.
    const child_id = try parent.spawn(started[1], try systemLimit());
    const child = try parent.getChild(child_id);

    try parent.start();
    try std.testing.expectError(error.ChildrenStillRunning, parent.await());
    // The exiting parent cancelled the child, so the subtree is quiescent.
    try std.testing.expectError(error.Canceled, child.await());
}

test "an unstarted job reports spawned" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const started = try startParentJob(&system, "mvm.identity");
    const job = started[0];
    defer {
        job.deinit();
        system.alloc.destroy(job);
    }

    // Never started: the job exists but has not been admitted to the queue.
    try std.testing.expect(!job.started());
    const info = job.info();
    switch (info.state) {
        .spawned => {},
        .queued, .running, .done => return error.JobNotSpawned,
    }
}

test "a job reports queued until a worker pops it" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const started = try startParentJob(&system, "mvm.identity");
    const job = started[0];
    defer {
        job.deinit();
        system.alloc.destroy(job);
    }

    // Enqueue the job without waking the pool: linking the node by hand leaves
    // it queued, because no worker thread exists to pop it.
    system.jobs.mutex.lockUncancelable(io);
    system.jobs.ready.append(&job.queue_node);
    job.queued = true;
    system.jobs.waiting += 1;
    system.jobs.mutex.unlock(io);

    const info = job.info();
    switch (info.state) {
        .queued => {},
        .spawned, .running, .done => return error.JobNotQueued,
    }

    // Unlink before deinit: cancel must not walk a node that is not listed.
    system.jobs.mutex.lockUncancelable(io);
    system.jobs.ready.remove(&job.queue_node);
    job.queued = false;
    system.jobs.waiting -= 1;
    system.jobs.mutex.unlock(io);
}

/// enqueueWithoutWaking links `job` into the ready list by hand, without
/// waking the pool: no worker thread exists to pop it, so only a helping wait
/// can run it. Mirrors the setup in "a job reports queued until a worker pops
/// it" for tests that need a queued job they can deterministically run
/// themselves.
fn enqueueWithoutWaking(system: *System, job: *job_mod.Job) void {
    const io = system.io;
    system.jobs.mutex.lockUncancelable(io);
    system.jobs.ready.append(&job.queue_node);
    job.queued = true;
    system.jobs.waiting += 1;
    system.jobs.mutex.unlock(io);
}

test "awaitAny runs queued work on the waiting thread" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const started = try startParentJob(&system, "mvm.identity");
    const parent = started[0];
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }

    const child_id = try parent.spawn(started[1], try systemLimit());
    const child = try parent.getChild(child_id);
    enqueueWithoutWaking(&system, child);

    const jc = parent.ctx();

    // Nothing but this thread can run the child, so awaitAny must drain the
    // ready list itself before it can observe the child's outcome.
    const got = try jc.awaitAny(&.{child_id});
    try std.testing.expectEqual(child_id, got);

    // The wait ran the child on this thread, so its result is recorded.
    const res = try child.await();
    switch (res) {
        .ok => {},
        .err => return error.Unexpected,
    }
}

test "awaitAny returns an already-done watched job" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const started = try startParentJob(&system, "mvm.identity");
    const parent = started[0];
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }

    // One child has already finished...
    const done_id = try parent.spawn(started[1], try systemLimit());
    const done_child = try parent.getChild(done_id);
    try done_child.start();
    switch (try done_child.await()) {
        .ok => {},
        .err => return error.Unexpected,
    }

    // ...while a second is queued and can only run on this thread. awaitAny
    // returns the finished job immediately, without running the queued one.
    const queued_id = try parent.spawn(started[1], try systemLimit());
    const queued_child = try parent.getChild(queued_id);
    enqueueWithoutWaking(&system, queued_child);

    const jc = parent.ctx();
    const got = try jc.awaitAny(&.{ queued_id, done_id });
    try std.testing.expectEqual(done_id, got);
    try std.testing.expect(!queued_child.finished());
}

test "a failed job keeps its error and cancels its children" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    // An op with no executor route: the task fails with an application error.
    const started = try startParentJob(&system, "tests.no_such_op");
    const parent = started[0];
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }

    const child_id = try parent.spawn(started[1], try systemLimit());
    const child = try parent.getChild(child_id);

    try parent.start();
    // The task's failure takes precedence over the live child.
    try std.testing.expectError(error.UnknownOp, parent.await());
    // The children are cancelled as cleanup.
    try std.testing.expectError(error.Canceled, child.await());
}

test "job is cancelled after exceeding max_duration" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    // test.sleep blocks until the job's max_duration cancels it.
    const op_list = try myccanon.SmallString.init("test.sleep");
    const input = try zmyc.makeAnyValue([]const u8, io, wo, @as([]const u8, ""));
    const task = Task{ .op_name = op_list, .input = input };

    var limit = try systemLimit();
    limit.max_duration = 1;

    const result = try system.spawnWithLimit(rw.ro(), task, limit);
    const job = result[1];

    // The ceiling elapses and the job is cancelled automatically; its result
    // is error.Canceled, not a completed task.
    try std.testing.expectError(error.Canceled, job.await());
}

test "add_port interns a secret capability value" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    var secret_buf = [_]u8{ 'h', 'u', 'n', 't', 'e', 'r', '2' };
    const token = try system.add_port(.{ .secret = &secret_buf });

    // A secret is an ordinary capability token: non-zero and resolvable.
    try std.testing.expect(token.token != 0);

    // The system keeps its own interned copy, so overwriting the caller's
    // buffer afterwards does not change what the token resolves to.
    @memset(&secret_buf, 0);
    const got = system.get_port(token) orelse return error.UnknownPort;
    const secret = switch (got) {
        .secret => |s| s,
        else => return error.NotSecret,
    };
    try std.testing.expectEqualStrings("hunter2", secret);
}

test "drop_port frees the bytes the port owns" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const secret_token = try system.add_port(.{ .secret = "hunter2" });
    const path_token = try system.add_port(.{ .host_rw = "/tmp/drop-port-test" });
    try std.testing.expect(system.get_port(secret_token) != null);
    try std.testing.expect(system.get_port(path_token) != null);

    // Dropping removes each port and frees its duped bytes. The testing
    // allocator fails the test if either allocation leaks.
    system.drop_port(secret_token);
    system.drop_port(path_token);
    try std.testing.expect(system.get_port(secret_token) == null);
    try std.testing.expect(system.get_port(path_token) == null);
}

test "add_port interns a secrets map" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    var secrets = std.StringHashMap([]const u8).init(alloc);
    defer secrets.deinit();
    try secrets.put("user", "brendon");
    try secrets.put("token", "hunter2");

    const token = try system.add_port(.{ .secrets = secrets });

    // The system keeps its own copy: adding to the caller's map afterwards
    // does not change what the token resolves to.
    try secrets.put("extra", "nope");

    const got = system.get_port(token) orelse return error.UnknownPort;
    switch (got) {
        .secrets => |m| {
            try std.testing.expectEqual(@as(usize, 2), m.count());
            try std.testing.expectEqualStrings("brendon", m.get("user").?);
            try std.testing.expectEqualStrings("hunter2", m.get("token").?);
            try std.testing.expect(m.get("extra") == null);
        },
        else => return error.NotSecrets,
    }

    // Dropping frees every interned key and value; the testing allocator
    // reports a leak if any of them is missed.
    system.drop_port(token);
    try std.testing.expect(system.get_port(token) == null);
}

test "task state hooks, views, replaces, and unhooks" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const started = try startParentJob(&system, "mvm.identity");
    const job = started[0];
    defer {
        job.deinit();
        system.alloc.destroy(job);
    }

    const jc = job.ctx();
    var got: TestState = .{};

    // Nothing hooked yet: the view reports no state.
    try std.testing.expect(!try job.viewTaskState(TestState, &got, readTestState));

    var state = TestState{ .n = 41, .label = "hello" };
    jc.hook(@ptrCast(&state));
    try std.testing.expect(try job.viewTaskState(TestState, &got, readTestState));
    try std.testing.expectEqual(@as(u32, 41), got.n);
    try std.testing.expectEqualStrings("hello", got.label);

    // Re-hooking replaces the state.
    var other = TestState{ .n = 7, .label = "other" };
    jc.hook(@ptrCast(&other));
    try std.testing.expect(try job.viewTaskState(TestState, &got, readTestState));
    try std.testing.expectEqual(@as(u32, 7), got.n);
    try std.testing.expectEqualStrings("other", got.label);

    jc.unhook();
    try std.testing.expect(!try job.viewTaskState(TestState, &got, readTestState));
}

test "a finished job clears state its body left hooked" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const op_list = try myccanon.SmallString.init("test.hook");
    const input = try zmyc.makeAnyValue([]const u8, std.testing.io, rw.wo(), @as([]const u8, ""));
    const result = try system.spawn(rw.ro(), Task{ .op_name = op_list, .input = input });
    const job = result[1];

    switch (try job.await()) {
        .ok => {},
        .err => return error.Unexpected,
    }
    // test.hook deliberately left the state hooked; the job clears it when
    // the body returns, so a viewer never sees state for a done job.
    var got: TestState = .{};
    try std.testing.expect(!try job.viewTaskState(TestState, &got, readTestState));
}
