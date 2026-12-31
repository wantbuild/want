const std = @import("std");
const System = @import("sys.zig").System;
const Capability = @import("sys.zig").Capability;
const Executor = @import("exec.zig").Executor;
const Backend = @import("exec.zig").Backend;
const Ctx = @import("ctx.zig");
const FQJobID = @import("sys.zig").FQJobID;
const job_mod = @import("job.zig");
const JobID = job_mod.JobID;
const Task = @import("job.zig").Task;
const Result = @import("job.zig").Result;
const stores = @import("stores");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const zmyc = @import("zigcelium");
const resource = @import("resource.zig");
const hostCost = resource.hostCost;
const Cost = resource.Cost;

/// test_exec_state is the dummy userdata of the test executor (never read).
var test_exec_state: u8 = 0;

/// test_backend is a minimal Backend for the sys module's tests, so the job
/// system can be exercised without depending on an executor module. It runs
/// "mvm.identity" (returning the task input) and "test.sleep" (sleeping until
/// the job is cancelled); every other op is unknown.
const test_backend = Backend{
    .userdata = &test_exec_state,
    // io is filled in by initSystem: it must be the System's io (the shared
    // test runtime's), so patch a copy rather than bake one into the const.
    .io = undefined,
    .init = testExecInit,
    .deinit = testExecDeinit,
    .exec = testExec,
    .usesCache = testExecUsesCache,
};

fn testExecInit(userdata: *anyopaque, dir: std.Io.Dir, git: wantfs.GitImporter.Cache) anyerror!void {
    _ = userdata;
    _ = dir;
    _ = git;
}

fn testExecUsesCache(userdata: *anyopaque, ctx: *Ctx, op: []const u8, task: Task) bool {
    _ = userdata;
    _ = ctx;
    _ = op;
    _ = task;
    return false;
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
    if (std.mem.eql(u8, op, "test.heavy")) {
        // Claim the whole ceiling so a sibling requesting the same ceiling
        // parks in a claim (queuing) until this one finishes and releases it.
        ctx.claim(ctx.budget) catch return error.Canceled;
        defer ctx.release(ctx.budget);
        std.Io.sleep(ctx.io, std.Io.Duration.fromMilliseconds(50), .awake) catch return error.Canceled;
        return .{ .ok = .{ .value = task.input } };
    }
    if (std.mem.eql(u8, op, "test.hold")) {
        // Sleep until the job is cancelled; its claim is held the whole time,
        // so a sibling requesting the same ceiling stays queuing.
        ctx.claim(ctx.budget) catch return error.Canceled;
        defer ctx.release(ctx.budget);
        std.Io.sleep(ctx.io, std.Io.Duration.fromSeconds(60), .awake) catch {};
        return error.Canceled;
    }
    if (std.mem.eql(u8, op, "test.claim_alloc")) {
        // Claim the whole ceiling, then allocate it from Ctx.allocator: the
        // claim must credit the allocator rather than being charged twice.
        ctx.claim(ctx.budget) catch return error.ClaimFailed;
        defer ctx.release(ctx.budget);
        const buf = try ctx.allocator.alloc(u8, @intCast(ctx.budget.memory));
        defer ctx.allocator.free(buf);
        @memset(buf, 1);
        return .{ .ok = .{ .value = task.input } };
    }
    if (std.mem.eql(u8, op, "test.alloc_one")) {
        // Allocate one byte from the job allocator; OOM propagates as a job
        // error, exercising the allocator's non-blocking failure path.
        const buf = try ctx.allocator.alloc(u8, 1);
        defer ctx.allocator.free(buf);
        return .{ .ok = .{ .value = task.input } };
    }
    if (std.mem.eql(u8, op, "test.log")) {
        // Write a log while the body runs, so a test can read it back after
        // the job finishes and its scratch-dir handle is released.
        const lw = ctx.openLog(job_mod.logName("stderr"));
        lw.file_writer.interface.writeAll("job log\n") catch {};
        lw.file_writer.flush() catch {};
        return .{ .ok = .{ .value = task.input } };
    }
    if (std.mem.eql(u8, op, "test.shared")) {
        // Write a log and hold the flight open briefly so a second identical
        // job joins as a single-flight follower. do_not_cache keeps the result
        // out of the persistent cache, so the follower's producer can only
        // come from the shared result itself.
        const lw = ctx.openLog(job_mod.logName("stdout"));
        lw.file_writer.interface.writeAll("shared log\n") catch {};
        lw.file_writer.flush() catch {};
        std.Io.sleep(ctx.io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        return .{ .ok = .{ .value = task.input, .do_not_cache = true } };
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
/// test_backend. The backend is a copy with io patched to the shared test
/// runtime's io, matching the System's.
fn initSystem(state_dir: std.Io.Dir) !System {
    var backend = test_backend;
    backend.io = System.testIo();
    return System.initTest(state_dir, Executor.wrap(std.testing.allocator, System.testIo(), backend));
}

/// waitQueued spins until `job` parks in a claim (observable as a running job
/// with queuing_since set) or records an outcome. A job runs until it first
/// claims, so queuing is only observable once its task reaches the claim.
fn waitQueued(job: *job_mod.Job) !void {
    const io = job.system.io;
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        switch (job.info().state) {
            .running => |r| if (r.queuing_since != null) return,
            .done => return error.JobDone,
            .spawned => {},
        }
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    return error.JobNotQueued;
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

    // A root job spawned without an explicit ceiling gets both its budget and
    // its resource set from the caller-provided System.budget.
    try std.testing.expectEqual(system.budget.memory, job.budget.memory);
    try std.testing.expectEqual(system.budget.cpu, job.budget.cpu);
    try std.testing.expectEqual(system.budget.memory, system.jobs.resources.memory.capacity);
    try std.testing.expectEqual(system.budget.cpu, system.jobs.resources.cpu.capacity);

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

test "listRootJobs lists roots and never a child" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();
    const io = system.io;
    const rw = system.store.rw();

    const identity_op = try myccanon.SmallString.init("mvm.identity");
    const input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "hello"));

    // A real root, recorded in job_roots.
    const spawned = try system.spawn(rw.ro(), .{ .op_name = identity_op, .input = input });
    _ = try spawned[1].await();

    // A parent that never runs, with a child: the child is recorded in
    // job_children, never in job_roots, so it can never surface as a root.
    const started = try startParentJob(&system, "mvm.identity");
    const parent = started[0];
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }
    const child_id = try parent.spawn(started[1], try hostCost());
    const child = try parent.getChild(child_id);
    try child.start();
    _ = try child.await();

    // The root index holds exactly the root.
    const roots = try system.jobdb.listRoots(io, std.testing.allocator);
    defer std.testing.allocator.free(roots);
    try std.testing.expectEqual(@as(usize, 1), roots.len);
    try std.testing.expectEqual(spawned[0].created_at, roots[0].created_at);
    try std.testing.expectEqual(spawned[0].random, roots[0].random);

    const ids = try system.listRootJobs(std.testing.allocator);
    defer std.testing.allocator.free(ids);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqual(spawned[0].created_at, ids[0].created_at);
    try std.testing.expectEqual(spawned[0].random, ids[0].random);
}

test "spawning into a done job fails" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();
    const io = system.io;
    const rw = system.store.rw();

    const op_list = try myccanon.SmallString.init("mvm.identity");
    const input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "hello"));
    const task = Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), task);
    const job = spawned[1];
    _ = try job.await();

    // A job that has an outcome accepts no children: it has already cancelled
    // whatever children it had and can never await a new one.
    try std.testing.expectError(error.JobDone, job.spawn(task, try hostCost()));
}

/// startParentJob builds a job directly (without System.spawn, which starts
/// root jobs immediately) and opens a state directory for it, so a test can
/// spawn children before the parent's task runs.
fn startParentJob(system: *System, op_name: []const u8) !struct { *job_mod.Job, Task } {
    return startParentJobWithBudget(system, op_name, try hostCost());
}

fn startParentJobWithBudget(system: *System, op_name: []const u8, budget: Cost) !struct { *job_mod.Job, Task } {
    const io = system.io;
    const rw = system.store.rw();
    const op_list = try myccanon.SmallString.init(op_name);
    const task = Task{ .op_name = op_list, .input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "hello")) };

    const fqid = FQJobID.init(io);
    const hex = fqid.toString();
    var path_buf: [4 + 32 + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "job/{s}", .{hex[0..]});
    try system.state_dir.createDirPath(io, path);
    const dir = try system.state_dir.openDir(io, path, .{ .iterate = true });
    const parent = try system.alloc.create(job_mod.Job);
    parent.* = try job_mod.Job.init(system, null, .initReady(dir), rw.ro(), task, fqid, budget);
    // A real spawn records the job before it runs; doing it here lets
    // loadJob restore the tree this test builds.
    try system.jobdb.putJob(io, fqid, .{
        .task = task,
        .budget = parent.budget,
        .spawned_at = parent.spawned_at,
        .done = null,
    });
    return .{ parent, task };
}

test "the children record is the handle table and restores with its handles" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const io = system.io;

    const started = try startParentJob(&system, "mvm.identity");
    const parent = started[0];
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }

    // Handles are the in-memory indices...
    const budget = try hostCost();
    var ids: [3]JobID = undefined;
    for (0..3) |i| ids[i] = try parent.spawn(started[1], budget);
    try std.testing.expectEqual(@as(JobID, 0), ids[0]);
    try std.testing.expectEqual(@as(JobID, 1), ids[1]);
    try std.testing.expectEqual(@as(JobID, 2), ids[2]);

    // ...and the same relations in JobDB, in the same order.
    const refs = try system.jobdb.children(io, system.alloc, parent.fqid);
    defer system.alloc.free(refs);
    try std.testing.expectEqual(@as(usize, 3), refs.len);
    for (ids, 0..) |id, i| {
        const child = try parent.getChild(id);
        try std.testing.expectEqual(@as(JobID, @intCast(i)), child.parent_handle);
        try std.testing.expectEqual(@as(u32, @intCast(i)), refs[i].handle);
        try std.testing.expectEqual(child.fqid, refs[i].child);
    }

    // Start the children so their done records exist, then load the tree back:
    // every restored child keeps its original handle.
    for (ids) |id| {
        const child = try parent.getChild(id);
        try child.start();
        _ = try child.await();
    }
    {
        const tree = try system.loadJob(parent.fqid, system.alloc);
        defer {
            tree.deinit();
            system.alloc.destroy(tree);
        }
        try std.testing.expectEqual(@as(usize, 3), tree.children.?.jobs.items.len);
        for (tree.children.?.jobs.items, 0..) |child, i| {
            try std.testing.expectEqual(@as(JobID, @intCast(i)), child.parent_handle);
        }
    }

    // A child whose record is gone is skipped, and the ones after it keep
    // their recorded handles.
    const missing = FQJobID{ .created_at = 1, .random = 0xdead_beef };
    try system.jobdb.putChild(io, parent.fqid, 1, missing);

    const tree = try system.loadJob(parent.fqid, system.alloc);
    defer {
        tree.deinit();
        system.alloc.destroy(tree);
    }
    try std.testing.expectEqual(@as(usize, 2), tree.children.?.jobs.items.len);
    try std.testing.expectEqual(@as(JobID, 0), tree.children.?.jobs.items[0].parent_handle);
    try std.testing.expectEqual(@as(JobID, 2), tree.children.?.jobs.items[1].parent_handle);
}

test "root jobs are recorded and listed chronologically from JobDB" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const io = system.io;
    const rw = system.store.rw();
    const op = try myccanon.SmallString.init("mvm.identity");
    const t1 = Task{ .op_name = op, .input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "a")) };
    const t2 = Task{ .op_name = op, .input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "b")) };
    const r1 = try system.spawn(rw.ro(), t1);
    const r2 = try system.spawn(rw.ro(), t2);
    _ = try r1[1].await();
    _ = try r2[1].await();

    // The store's root index holds both, chronologically.
    const roots = try system.jobdb.listRoots(io, system.alloc);
    defer system.alloc.free(roots);
    try std.testing.expectEqual(@as(usize, 2), roots.len);
    try std.testing.expect(roots[0].created_at <= roots[1].created_at);
    var found1 = false;
    var found2 = false;
    for (roots) |id| {
        if (std.meta.eql(id, r1[0])) found1 = true;
        if (std.meta.eql(id, r2[0])) found2 = true;
    }
    try std.testing.expect(found1 and found2);

    // listRootJobs includes both (cache plus store), deduped.
    const listed = try system.listRootJobs(system.alloc);
    defer system.alloc.free(listed);
    try std.testing.expectEqual(@as(usize, 2), listed.len);
}

test "a finished job persists its done record for replay" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const io = system.io;
    const rw = system.store.rw();
    const op_list = try myccanon.SmallString.init("mvm.identity");
    const input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "hello"));
    const result = try system.spawn(rw.ro(), Task{ .op_name = op_list, .input = input });
    const job = result[1];
    const res = try job.await();
    switch (res) {
        .ok => {},
        .err => return error.Unexpected,
    }
    try waitDoneRecord(&system, job.fqid);

    const tree = try system.loadJob(job.fqid, system.alloc);
    defer {
        tree.deinit();
        system.alloc.destroy(tree);
    }
    try std.testing.expect(tree.restored);
    const rec = tree.done_record orelse return error.MissingDoneRecord;
    try std.testing.expectEqual(job.spawned_at.nanoseconds, rec.spawned_at.nanoseconds);
    try std.testing.expect(rec.running_at.nanoseconds != 0);
    try std.testing.expect(rec.running_at.nanoseconds != 0);
    try std.testing.expect(rec.done_at.nanoseconds != 0);
    // The identity job never parks in a claim, so it queued for no time.
    try std.testing.expectEqual(@as(i96, 0), rec.queued_acc.nanoseconds);
    // The record carries the job's budget, so a replayed tree reports them.
    try std.testing.expectEqual(job.budget.memory, rec.budget.memory);
    switch (rec.outcome) {
        .ok => |ok| {
            try std.testing.expectEqual(input.ref.cid, ok.value.ref.cid);
            try std.testing.expectEqual(@as(?FQJobID, null), ok.computed_by);
            try std.testing.expect(!ok.do_not_cache);
        },
        .err, .sys_error => return error.Unexpected,
    }
}

test "a single-flight follower records the leader as its producer" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const io = system.io;
    const rw = system.store.rw();
    const op_name = try myccanon.SmallString.init("test.shared");
    const input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "shared-value"));
    const task = Task{ .op_name = op_name, .input = input };

    // Spawn both before awaiting either, so the second joins the first's
    // single-flight computation while test.shared is sleeping.
    const first = try system.spawn(rw.ro(), task);
    const second = try system.spawn(rw.ro(), task);
    const res1 = try first[1].await();
    const res2 = try second[1].await();

    const ok1 = switch (res1) {
        .ok => |ok| ok,
        .err => return error.Unexpected,
    };
    const ok2 = switch (res2) {
        .ok => |ok| ok,
        .err => return error.Unexpected,
    };
    // Exactly one job computed the task; the other followed it and names the
    // leader as the producer so its log reads can find the leader's job dir.
    const leader = if (ok1.computed_by == null) first[1] else second[1];
    const follower_ok = if (ok1.computed_by == null) ok2 else ok1;
    try std.testing.expectEqual(leader.fqid, follower_ok.computed_by.?);

    const bytes = try system.collectJobLogs(system.alloc, io, follower_ok.computed_by.?, job_mod.logName("stdout"));
    var buf: [64]u8 = undefined;
    const n = try myc.readString(io, rw.ro(), bytes, &buf);
    try std.testing.expectEqualStrings("shared log\n", buf[0..n]);
}

test "a cancelled running job persists a sys_error record" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const io = system.io;
    const rw = system.store.rw();
    const op_list = try myccanon.SmallString.init("test.sleep");
    const input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, ""));
    const result = try system.spawn(rw.ro(), Task{ .op_name = op_list, .input = input });
    const job = result[1];

    // The body blocks in sleep until the cancellation arrives; runAsync then
    // records the Canceled outcome and persists it.
    job.cancel();
    try std.testing.expectError(error.Canceled, job.await());
    try waitDoneRecord(&system, job.fqid);

    const tree = try system.loadJob(job.fqid, system.alloc);
    defer {
        tree.deinit();
        system.alloc.destroy(tree);
    }
    const rec = tree.done_record orelse return error.MissingDoneRecord;
    switch (rec.outcome) {
        .sys_error => |s| try std.testing.expectEqualStrings("Canceled", s.name()),
        .ok, .err => return error.Unexpected,
    }
}

/// waitDoneRecord blocks until `id`'s done record is recorded in JobDB. The
/// record is written after the job's outcome is published (await returns
/// first), so a test that loads the record right after await must wait.
fn waitDoneRecord(system: *System, id: FQJobID) !void {
    const io = system.io;
    for (0..1000) |_| {
        if (try system.jobdb.getJob(io, id)) |rec| {
            if (rec.done != null) return;
        }
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake);
    }
    return error.DoneRecordTimeout;
}

/// lazyDouble is a Lazy(u32) setup proc: it doubles the counter it points at.
fn lazyDouble(user: *anyopaque, _: std.Io) anyerror!u32 {
    const n: *u32 = @ptrCast(@alignCast(user));
    n.* *= 2;
    return n.*;
}

/// lazyFail is a Lazy(u32) setup proc that always fails.
fn lazyFail(_: *anyopaque, _: std.Io) anyerror!u32 {
    return error.LazySetupFailed;
}

test "Lazy.hasRun reports whether setup ran" {
    var n: u32 = 21;
    var lazy = job_mod.Lazy(u32).init(&n, lazyDouble);
    try std.testing.expect(!lazy.hasRun(std.testing.io));

    try std.testing.expectEqual(@as(u32, 42), try lazy.unwrap(std.testing.io));
    try std.testing.expect(lazy.hasRun(std.testing.io));
    // The payload is cached: a second unwrap does not run setup again.
    try std.testing.expectEqual(@as(u32, 42), try lazy.unwrap(std.testing.io));
    try std.testing.expectEqual(@as(u32, 42), n);

    // take releases the payload; setup runs again on the next unwrap.
    try std.testing.expectEqual(@as(u32, 42), lazy.take(std.testing.io).?);
    try std.testing.expect(!lazy.hasRun(std.testing.io));
    try std.testing.expectEqual(@as(u32, 84), try lazy.unwrap(std.testing.io));
    try std.testing.expectEqual(@as(u32, 84), n);

    // A failed setup counts as run: the error is recorded, not retried.
    var failed = job_mod.Lazy(u32).init(undefined, lazyFail);
    try std.testing.expect(!failed.hasRun(std.testing.io));
    try std.testing.expectError(error.LazySetupFailed, failed.unwrap(std.testing.io));
    try std.testing.expect(failed.hasRun(std.testing.io));
    try std.testing.expectError(error.LazySetupFailed, failed.unwrap(std.testing.io));

    // initReady is the already-set-up case.
    var ready = job_mod.Lazy(u32).initReady(7);
    try std.testing.expect(ready.hasRun(std.testing.io));
    try std.testing.expectEqual(@as(u32, 7), try ready.unwrap(std.testing.io));
}

test "a finished job releases its scratch-dir handle" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const io = system.io;
    const rw = system.store.rw();
    const op_list = try myccanon.SmallString.init("test.log");
    const input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, ""));
    const result = try system.spawn(rw.ro(), Task{ .op_name = op_list, .input = input });
    const job = result[1];

    switch (try job.await()) {
        .ok => {},
        .err => return error.Unexpected,
    }

    // The body set the dir up and wrote a log; finishing released the handle
    // before the outcome was published. (hasRun is the Lazy's query for
    // "does it still hold a payload"; take clears it on the release.)
    try std.testing.expect(!job.dir.hasRun(io));

    // The log is still readable after the release: the reader opens the dir
    // for the read and does not take a lasting handle.
    const lr = job.openLogReader(job_mod.logName("stderr")) orelse return error.NoLogReader;
    var buf: [64]u8 = undefined;
    const n = try lr.readPositional(io, &buf, 0);
    try std.testing.expectEqualStrings("job log\n", buf[0..n]);

    // The tree itself stays on disk.
    const hex = result[0].toString();
    var path_buf: [4 + 32 + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "job/{s}", .{hex[0..]});
    var dir = try system.state_dir.openDir(io, path, .{});
    dir.close(io);
}

test "cancelling a queuing job releases its scratch-dir handle" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    // A parent that stays alive while its children run: its budget is what
    // the children's claims pull from.
    const started = try startParentJob(&system, "test.sleep");
    const parent = started[0];
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }
    try parent.start();

    // The holder claims the parent's whole ceiling and keeps it until it is
    // cancelled, so the victim stays queuing instead of being admitted.
    const budget = try hostCost();
    const hold = Task{ .op_name = try myccanon.SmallString.init("test.hold"), .input = started[1].input };
    const holder_id = try parent.spawn(hold, budget);
    const holder = try parent.getChild(holder_id);
    try holder.start();
    // A distinct input keeps the victim from collapsing into the holder under
    // single-flight: the test is about queuing, not deduplication.
    const hold_victim = Task{ .op_name = try myccanon.SmallString.init("test.hold"), .input = try zmyc.makeAnyValue([]const u8, system.io, system.store.rw().wo(), @as([]const u8, "victim")) };
    const victim_id = try parent.spawn(hold_victim, budget);
    const victim = try parent.getChild(victim_id);
    try victim.start();

    try waitQueued(victim);

    // Force the delayed setup so the handle exists when cancel runs. The
    // job's Ctx is the public way to reach its scratch dir.
    const io = system.io;
    const victim_ctx = victim.ctx();
    _ = try victim_ctx.dir();
    try std.testing.expect(victim.dir.hasRun(io));

    // The parked body is cancelled; joining its task waits for runAsync to
    // release the scratch-dir handle.
    victim.cancel();
    victim.joinTask();
    try std.testing.expect(!victim.dir.hasRun(io));
    try std.testing.expectError(error.Canceled, victim.await());

    parent.cancel();
    try std.testing.expectError(error.Canceled, parent.await());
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
    const child_id = try parent.spawn(started[1], try hostCost());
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
        .running, .done => return error.JobNotSpawned,
    }
}

test "admission queues a job whose request does not fit" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    // A parent that stays alive while its children run: its budget is what
    // the children's claims pull from.
    const started = try startParentJob(&system, "test.sleep");
    const parent = started[0];
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }
    try parent.start();

    // Each heavy child requests the parent's whole ceiling, so the first is
    // admitted and the second stays queuing instead of blocking in a claim.
    const budget = try hostCost();
    const heavy = Task{ .op_name = try myccanon.SmallString.init("test.heavy"), .input = started[1].input };
    const first_id = try parent.spawn(heavy, budget);
    const first = try parent.getChild(first_id);
    try first.start();
    // A distinct input keeps the second from collapsing into the first under
    // single-flight: the test is about queue admission, not deduplication.
    const heavy_second = Task{ .op_name = try myccanon.SmallString.init("test.heavy"), .input = try zmyc.makeAnyValue([]const u8, system.io, system.store.rw().wo(), @as([]const u8, "second")) };
    const second_id = try parent.spawn(heavy_second, budget);
    const second = try parent.getChild(second_id);
    try second.start();

    try waitQueued(second);

    // The first child's finish releases the reservation; the queue admits the
    // second, which then runs to completion too.
    switch (try first.await()) {
        .ok => {},
        .err => return error.Unexpected,
    }
    switch (try second.await()) {
        .ok => {},
        .err => return error.Unexpected,
    }

    // The second child spent its wait parked in the claim, and its recorded
    // outcome carries that time as queued_acc.
    switch (second.info().state) {
        .done => |d| try std.testing.expect(d.queued_acc.nanoseconds > 0),
        else => return error.Unexpected,
    }

    parent.cancel();
    try std.testing.expectError(error.Canceled, parent.await());
}

test "awaitAny returns a started job's outcome" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const started = try startParentJob(&system, "test.sleep");
    const parent = started[0];
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }
    try parent.start();

    const identity = Task{ .op_name = try myccanon.SmallString.init("mvm.identity"), .input = started[1].input };
    const id_a = try parent.spawn(identity, try hostCost());
    const a = try parent.getChild(id_a);
    try a.start();
    const id_b = try parent.spawn(identity, try hostCost());
    const b = try parent.getChild(id_b);
    try b.start();

    const jc = parent.ctx();
    const got = try jc.awaitAny(&.{ id_a, id_b });
    try std.testing.expect(got == id_a or got == id_b);

    switch (try a.await()) {
        .ok => {},
        .err => return error.Unexpected,
    }
    switch (try b.await()) {
        .ok => {},
        .err => return error.Unexpected,
    }

    parent.cancel();
    try std.testing.expectError(error.Canceled, parent.await());
}

test "awaitAny returns an already-done watched job" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const started = try startParentJob(&system, "test.sleep");
    const parent = started[0];
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }
    try parent.start();

    // One child has already finished...
    const identity = Task{ .op_name = try myccanon.SmallString.init("mvm.identity"), .input = started[1].input };
    const done_id = try parent.spawn(identity, try hostCost());
    const done_child = try parent.getChild(done_id);
    try done_child.start();
    switch (try done_child.await()) {
        .ok => {},
        .err => return error.Unexpected,
    }

    // ...while a second is still sleeping when awaitAny runs.
    const slow = Task{ .op_name = try myccanon.SmallString.init("test.heavy"), .input = started[1].input };
    const slow_id = try parent.spawn(slow, try hostCost());
    const slow_child = try parent.getChild(slow_id);
    try slow_child.start();

    const jc = parent.ctx();
    const got = try jc.awaitAny(&.{ slow_id, done_id });
    try std.testing.expectEqual(done_id, got);

    switch (try slow_child.await()) {
        .ok => {},
        .err => return error.Unexpected,
    }
    parent.cancel();
    try std.testing.expectError(error.Canceled, parent.await());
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

    const child_id = try parent.spawn(started[1], try hostCost());
    const child = try parent.getChild(child_id);

    try parent.start();
    // The task's failure takes precedence over the live child.
    try std.testing.expectError(error.UnknownOp, parent.await());
    // The children are cancelled as cleanup.
    try std.testing.expectError(error.Canceled, child.await());
}

test "spawning a child with a zero resource budget is rejected" {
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

    // A child needs a positive memory and cpu ceiling: a zero on either is
    // rejected at spawn, before the child is registered.
    try std.testing.expectError(error.ZeroResourceLimit, parent.spawn(started[1], .{ .memory = 1 << 20 }));
    try std.testing.expectError(error.ZeroResourceLimit, parent.spawn(started[1], .{ .cpu = resource.cpu_per_core }));
    try std.testing.expectError(error.ZeroResourceLimit, parent.spawn(started[1], .{}));
}

test "a child asking for more than its parent is rejected" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const parent_budget = Cost{ .memory = 1 << 30, .cpu = 2 * resource.cpu_per_core, .timeout = 60 };
    const started = try startParentJobWithBudget(&system, "mvm.identity", parent_budget);
    const parent = started[0];
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }

    // A child may not widen its parent's ceiling; the WANT module is the only
    // thing that narrows a budget, and it does so in src/want before spawning.
    try std.testing.expectError(error.ResourceLimitExceeded, parent.spawn(started[1], .{
        .memory = 4 << 30,
        .cpu = 2 * resource.cpu_per_core,
        .timeout = 60,
    }));
    try std.testing.expectError(error.ResourceLimitExceeded, parent.spawn(started[1], .{
        .memory = 1 << 30,
        .cpu = 8 * resource.cpu_per_core,
        .timeout = 60,
    }));

    // A child at or under the ceiling is accepted.
    const child_id = try parent.spawn(started[1], parent_budget);
    const child = try parent.getChild(child_id);
    try std.testing.expectEqual(parent_budget.memory, child.budget.memory);
    try std.testing.expectEqual(parent_budget.cpu, child.budget.cpu);
}

test "job is cancelled after exceeding timeout" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // test.sleep blocks until the job's timeout cancels it.
    const op_list = try myccanon.SmallString.init("test.sleep");
    const input = try zmyc.makeAnyValue([]const u8, io, wo, @as([]const u8, ""));
    const task = Task{ .op_name = op_list, .input = input };

    var budget = try hostCost();
    budget.timeout = 1;

    const result = try system.spawnWithBudget(rw.ro(), task, budget);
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

test "cache ports are derived from the cache name" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const zig_token = try system.add_port(.{ .cache = "zig" });
    const expected = stores.hash(0, "want-cache-zig");
    try std.testing.expectEqual(expected, zig_token.token);

    // The same cache name always resolves to the same token, without
    // replacing or duplicating the interned capability.
    const again = try system.add_port(.{ .cache = "zig" });
    try std.testing.expectEqual(zig_token.token, again.token);
    const got = system.get_port(zig_token) orelse return error.UnknownPort;
    try std.testing.expectEqualStrings("zig", got.cache);

    const go_token = try system.add_port(.{ .cache = "go" });
    try std.testing.expectEqual(stores.hash(0, "want-cache-go"), go_token.token);
    try std.testing.expect(go_token.token != zig_token.token);

    // Dropping and reopening re-derives the same token.
    system.drop_port(zig_token);
    try std.testing.expect(system.get_port(zig_token) == null);
    const reopened = try system.add_port(.{ .cache = "zig" });
    try std.testing.expectEqual(zig_token.token, reopened.token);
}

test "cache ports can be opened and resolved concurrently" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const Stress = struct {
        fn run(sys: *System, worker: usize) anyerror!void {
            var name_buf: [32]u8 = undefined;
            for (0..500) |i| {
                const name = try std.fmt.bufPrint(&name_buf, "cache-{d}", .{(i + worker) % 8});
                const token = try sys.add_port(.{ .cache = name });
                const port = sys.get_port(token) orelse return error.UnknownPort;
                switch (port) {
                    .cache => |got| if (!std.mem.eql(u8, got, name)) return error.WrongCache,
                    else => return error.NotCache,
                }
            }
        }
    };

    var futures: [8]std.Io.Future(anyerror!void) = undefined;
    for (&futures, 0..) |*f, i| {
        f.* = std.Io.async(system.io, Stress.run, .{ &system, i });
    }
    var first_err: ?anyerror = null;
    for (&futures) |*f| {
        f.await(system.io) catch |err| {
            if (first_err == null) first_err = err;
        };
    }
    if (first_err) |err| return err;
}

test "drop_port releases the resources the port owns" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const io = system.io;
    const secret_token = try system.add_port(.{ .secret = "hunter2" });
    var host_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer host_dir.close(io);
    const fs_token = try system.add_port(.{ .fs = Capability.FS.init(host_dir, false) });
    try std.testing.expect(system.get_port(secret_token) != null);
    try std.testing.expect(system.get_port(fs_token) != null);
    // The fs port holds its own dup of the caller's handle.
    const fs_port = system.get_port(fs_token) orelse return error.UnknownPort;
    try std.testing.expect(fs_port.fs.handle != @as(u32, @intCast(host_dir.handle)));

    // Dropping removes each port and releases its resources. The testing
    // allocator fails the test if the bytes allocation leaks.
    system.drop_port(secret_token);
    system.drop_port(fs_token);
    try std.testing.expect(system.get_port(secret_token) == null);
    try std.testing.expect(system.get_port(fs_token) == null);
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

    const rw = system.store.rw();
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

test "cancelRootJobs cancels every running root job" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const rw = system.store.rw();
    const task = Task{
        .op_name = try myccanon.SmallString.init("test.sleep"),
        .input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "")),
    };

    const a = (try system.spawn(rw.ro(), task))[1];
    const b = (try system.spawn(rw.ro(), task))[1];

    // One call takes the whole root set down, which is what the CLI's signal
    // watcher relies on for a single ^C to cancel a build.
    try std.testing.expectEqual(@as(usize, 2), system.cancelRootJobs());
    try std.testing.expectError(error.Canceled, a.await());
    try std.testing.expectError(error.Canceled, b.await());
}

test "a child cannot outlive its parent's timeout" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const rw = system.store.rw();
    const task = Task{
        .op_name = try myccanon.SmallString.init("test.sleep"),
        .input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "")),
    };

    var own = try hostCost();
    own.timeout = 5;
    const parent = (try system.spawnWithBudget(rw.ro(), task, own))[1];

    // A zero timeout is "unset", not "unlimited": a helper that spawns a
    // container with its own Cost (see linux.runWith) inherits the parent's,
    // so a module WANT's .budget.timeout still bounds every descendant.
    const base = Cost{ .memory = 1 << 20, .cpu = resource.cpu_per_core };
    const inherited_id = try parent.spawn(task, base);
    try std.testing.expectEqual(@as(u64, 5), (try parent.getChild(inherited_id)).budget.timeout);

    // A shorter timeout stays; a longer one is capped to the parent's.
    var shorter = base;
    shorter.timeout = 2;
    const shorter_id = try parent.spawn(task, shorter);
    try std.testing.expectEqual(@as(u64, 2), (try parent.getChild(shorter_id)).budget.timeout);

    var longer = base;
    longer.timeout = 100;
    const longer_id = try parent.spawn(task, longer);
    try std.testing.expectEqual(@as(u64, 5), (try parent.getChild(longer_id)).budget.timeout);

    _ = system.cancelRootJobs();
    try std.testing.expectError(error.Canceled, parent.await());
}

test "gc keeps surviving cache roots and sweeps the rest" {
    const io = System.testIo();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const rw = system.store.rw();
    const keep_av = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "keep-me"));
    const drop_av = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "drop-me"));

    const fqid = FQJobID{ .created_at = 1, .random = 2 };

    // An IO entry survives the purge and roots `keep_av`.
    const io_task = Task{
        .op_name = try myccanon.SmallString.init("download.file"),
        .input = keep_av,
    };
    try system.execs.cache.put(io, io_task, fqid, keep_av);

    // A compute entry is purged, leaving `drop_av` unreachable.
    const compute_task = Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = drop_av,
    };
    try system.execs.cache.put(io, compute_task, fqid, drop_av);

    const removed = try system.purgeCache(struct {
        fn keep(op: []const u8) bool {
            return std.mem.eql(u8, op, "download.file");
        }
    }.keep);
    try std.testing.expectEqual(@as(usize, 1), removed);

    const stats = try system.gc();
    try std.testing.expect(stats.deleted >= 1);

    var keep_cids = [_]stores.CID{keep_av.ref.cid};
    try std.testing.expect(try system.store.exists(io, &keep_cids));
    var drop_cids = [_]stores.CID{drop_av.ref.cid};
    try std.testing.expect(!try system.store.exists(io, &drop_cids));
}

test "gc walks opaque Segment closures and drops unreachable ones" {
    const io = System.testIo();
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();
    const rw = system.store.rw();

    // Two filesystem segments, written straight to the System store. Their
    // node and extent blobs live in the store; only the kept one is rooted.
    var keep_w = try wantfs.Writer.init(alloc, rw.wo());
    defer keep_w.deinit();
    try keep_w.putFile(io, "keep.txt", 0o100644, "keep");
    const keep_seg = try keep_w.flush(io);

    var drop_w = try wantfs.Writer.init(alloc, rw.wo());
    defer drop_w.deinit();
    try drop_w.putFile(io, "drop.txt", 0o100644, "drop");
    const drop_seg = try drop_w.flush(io);

    // The kept segment travels as an opaque ref inside the cache entry's
    // value. Marking it forces the GC's opaque handler to walk its closure.
    const av = try wantfs.Segment.marshaller.makeAnyValue(wantfs.Segment, io, rw.wo(), keep_seg);
    const task = Task{
        .op_name = try myccanon.SmallString.init("download.git_commit_tree"),
        .input = av,
    };
    const fqid = FQJobID{ .created_at = 1, .random = 2 };
    try system.execs.cache.put(io, task, fqid, av);

    _ = try system.gc();

    // The kept segment's node blob and the dropped one's must be handled
    // oppositely: the kept node survives, the dropped node is swept.
    var keep_node = [_]stores.CID{keep_seg.index.ref};
    try std.testing.expect(try system.store.exists(io, &keep_node));
    var drop_node = [_]stores.CID{drop_seg.index.ref};
    try std.testing.expect(!try system.store.exists(io, &drop_node));
}

test "prune removes old uncached jobs and keeps recent or cached ones" {
    const io = System.testIo();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();
    const rw = system.store.rw();

    const old_av = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "old"));
    const cached_av = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "cached"));
    const recent_av = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "recent"));

    const now_ms: u64 = @intCast(std.Io.Timestamp.now(io, .real).toMilliseconds());
    const old_ms = now_ms - 2 * 60 * 60 * 1000;
    const cutoff_ms = now_ms - 60 * 60 * 1000;

    const base_budget = Cost{ .memory = 1, .cpu = 1, .timeout = 0 };

    // An old job with no cache entry: its input/output roots must go.
    const old_id = FQJobID{ .created_at = old_ms, .random = 1 };
    const old_task = Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = old_av,
    };
    try system.jobdb.putJob(io, old_id, .{
        .task = old_task,
        .budget = base_budget,
        .spawned_at = .fromNanoseconds(0),
        .done = .{
            .budget = base_budget,
            .spawned_at = .fromNanoseconds(0),
            .running_at = .fromNanoseconds(0),
            .done_at = .fromNanoseconds(0),
            .queued_acc = std.Io.Duration.zero,
            .outcome = .{ .ok = .{ .value = old_av, .computed_by = null, .do_not_cache = false } },
        },
    });

    // An old job whose task is cached: the cache preserves its result, so the
    // record stays even though it is old.
    const cached_id = FQJobID{ .created_at = old_ms, .random = 2 };
    const cached_task = Task{
        .op_name = try myccanon.SmallString.init("download.file"),
        .input = cached_av,
    };
    try system.execs.cache.put(io, cached_task, cached_id, cached_av);
    try system.jobdb.putJob(io, cached_id, .{
        .task = cached_task,
        .budget = base_budget,
        .spawned_at = .fromNanoseconds(0),
        .done = null,
    });

    // A recent job with no cache entry: too young to prune.
    const recent_id = FQJobID{ .created_at = now_ms, .random = 3 };
    const recent_task = Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = recent_av,
    };
    try system.jobdb.putJob(io, recent_id, .{
        .task = recent_task,
        .budget = base_budget,
        .spawned_at = .fromNanoseconds(0),
        .done = null,
    });

    const pruned = try system.pruneJobs(cutoff_ms);
    try std.testing.expectEqual(@as(usize, 1), pruned);
    try std.testing.expect((try system.jobdb.getJob(io, old_id)) == null);
    try std.testing.expect((try system.jobdb.getJob(io, cached_id)) != null);
    try std.testing.expect((try system.jobdb.getJob(io, recent_id)) != null);

    _ = try system.gc();

    var old_cids = [_]stores.CID{old_av.ref.cid};
    try std.testing.expect(!try system.store.exists(io, &old_cids));
    var cached_cids = [_]stores.CID{cached_av.ref.cid};
    try std.testing.expect(try system.store.exists(io, &cached_cids));
    var recent_cids = [_]stores.CID{recent_av.ref.cid};
    try std.testing.expect(try system.store.exists(io, &recent_cids));
}

test "gc marks Segments nested in a struct root" {
    const io = System.testIo();
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();
    const rw = system.store.rw();

    var wa = try wantfs.Writer.init(alloc, rw.wo());
    defer wa.deinit();
    try wa.putFile(io, "a.txt", 0o100644, "aaaa");
    const seg_a = try wa.flush(io);

    var wb = try wantfs.Writer.init(alloc, rw.wo());
    defer wb.deinit();
    try wb.putFile(io, "b.txt", 0o100644, "bbbbbbbb");
    const seg_b = try wb.flush(io);

    const Outer = struct { a: wantfs.Segment, b: wantfs.Segment, n: u32 };
    const m: zmyc.Marshaller = .{ .marshalRefOpaque = wantfs.ref_opaque };
    const av = try m.makeAnyValue(Outer, io, rw.wo(), .{ .a = seg_a, .b = seg_b, .n = 7 });

    const task = Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = av,
    };
    try system.execs.cache.put(io, task, FQJobID{ .created_at = 1, .random = 2 }, av);

    _ = try system.gc();

    // Re-emit each segment; Writer.push fails with ExtentRefIntegrity if a
    // referenced extent blob was swept.
    try reemitSegment(&system, io, alloc, seg_a);
    try reemitSegment(&system, io, alloc, seg_b);
}

fn reemitSegment(system: *System, io: std.Io, alloc: std.mem.Allocator, seg: wantfs.Segment) !void {
    var it = try wantfs.Iter.init(io, alloc, system.store.rw().ro(), seg, .{});
    defer it.deinit();
    var w = try wantfs.Writer.init(alloc, system.store.rw().wo());
    defer w.deinit();
    while (try it.next(io)) |ent| {
        try w.push(io, ent);
    }
    _ = try w.flush(io);
}

test "gc keeps reachable filesystem-tier blobs" {
    const io = System.testIo();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    // Force every blob to the filesystem tier, whose on-disk name keeps only
    // the low 128 bits of the CID. The sweep must still recognize the full
    // CID as marked and keep the blob.
    system.store.setCutoff(0);
    const rw = system.store.rw();
    const av = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "fs-resident"));

    const task = Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = av,
    };
    try system.execs.cache.put(io, task, FQJobID{ .created_at = 1, .random = 2 }, av);

    _ = try system.gc();

    var cids = [_]stores.CID{av.ref.cid};
    try std.testing.expect(try system.store.exists(io, &cids));
}


test "claim credits the allocator so it can use the reserved budget" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const io = system.io;
    const rw = system.store.rw();
    const op = try myccanon.SmallString.init("test.claim_alloc");
    const task = Task{ .op_name = op, .input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "ok")) };
    const budget = Cost{ .memory = 1 << 20, .cpu = resource.cpu_per_core };
    const spawned = try system.spawnWithBudget(rw.ro(), task, budget);
    const res = try spawned[1].await();
    switch (res) {
        .ok => {},
        .err => return error.Unexpected,
    }
}

test "allocator returns OutOfMemory immediately when the parent queue is full" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try initSystem(tmp.dir);
    defer system.deinit();

    const io = system.io;
    const rw = system.store.rw();
    const budget = Cost{ .memory = 1 << 20, .cpu = resource.cpu_per_core };
    const started = try startParentJobWithBudget(&system, "test.sleep", budget);
    const parent = started[0];
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }
    try parent.start();

    const hold_op = try myccanon.SmallString.init("test.hold");
    const hold_task = Task{ .op_name = hold_op, .input = started[1].input };
    const holder_id = try parent.spawn(hold_task, budget);
    const holder = try parent.getChild(holder_id);
    try holder.start();
    var spins: usize = 0;
    while (parent.children.?.queue.resources.memory.used < budget.memory and spins < 2000) : (spins += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(budget.memory, parent.children.?.queue.resources.memory.used);

    const alloc_op = try myccanon.SmallString.init("test.alloc_one");
    const alloc_task = Task{
        .op_name = alloc_op,
        .input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "victim")),
    };
    const victim_id = try parent.spawn(alloc_task, budget);
    const victim = try parent.getChild(victim_id);
    try victim.start();
    try std.testing.expectError(error.OutOfMemory, victim.await());

    parent.cancel();
    try std.testing.expectError(error.Canceled, parent.await());
}
