const std = @import("std");
const builtin = @import("builtin");
const System = @import("sys.zig").System;
const FQJobID = @import("sys.zig").FQJobID;
const job_mod = @import("job.zig");
const Task = @import("job.zig").Task;
const stores = @import("stores");
const wantfs = @import("wantfs");
const exec_root = @import("exec");
const linux = exec_root.linux;
const embedded = @import("embedded");
const zmyc = @import("zigcelium");
const systemLimit = @import("resource.zig").systemLimit;

/// importTmpFile imports the file `sub_path` within `dir` into the store.
/// wantfs.importPath requires an absolute host path, so the sub_path is
/// resolved first.
fn importTmpFile(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, dir: std.Io.Dir, sub_path: []const u8) !wantfs.Segment {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try dir.realPathFile(io, sub_path, &buf);
    return wantfs.importPath(io, alloc, wo, buf[0..n]);
}

test "system spawns mvm.identity task and awaits result" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    var mem = stores.Mem.init(std.testing.allocator);
    defer mem.deinit();
    const wo = mem.wo();

    const op_name = "mvm.identity";
    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, op_name);

    const input = try zmyc.makeAnyValue([]const u8, std.testing.io, wo, @as([]const u8, "hello"));

    const task = Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(mem.ro(), task, try systemLimit());
    const job = result[1];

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
    const op_list = try zmyc.marshal([]const u8, io, rw.wo(), op_name);
    const task = Task{ .op_name = op_list, .input = try zmyc.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "hello")) };

    const fqid = FQJobID.init(io);
    const hex = fqid.toString();
    var path_buf: [4 + 32 + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "job/{s}", .{hex[0..]});
    try system.state_dir.createDirPath(io, path);
    const dir = try system.state_dir.openDir(io, path, .{ .iterate = true });
    const parent = try system.alloc.create(job_mod.Job);
    parent.* = try job_mod.Job.init(system, null, dir, rw.ro(), task, fqid, try systemLimit());
    return .{ parent, task };
}

test "a successful job with a running child fails ChildrenStillRunning" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(alloc, io, tmp.dir);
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
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(alloc, io, tmp.dir);
    defer system.deinit();

    const started = try startParentJob(&system, "mvm.identity");
    const job = started[0];
    defer {
        job.deinit();
        system.alloc.destroy(job);
    }
    try system.intern_opname(system.fsstore.rw().ro(), started[1]);

    // Never started: the job exists but has not been admitted to the queue.
    try std.testing.expect(!job.started());
    const info = try job.info();
    switch (info.state) {
        .spawned => {},
        .queued, .running, .done => return error.JobNotSpawned,
    }
}

test "a job reports queued until a worker pops it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(alloc, io, tmp.dir);
    defer system.deinit();

    const started = try startParentJob(&system, "mvm.identity");
    const job = started[0];
    defer {
        job.deinit();
        system.alloc.destroy(job);
    }
    try system.intern_opname(system.fsstore.rw().ro(), started[1]);

    // Enqueue the job without waking the pool: linking the node by hand leaves
    // it queued, because no worker thread exists to pop it.
    system.jobs.mutex.lockUncancelable(io);
    system.jobs.ready.append(&job.queue_node);
    job.queued = true;
    system.jobs.waiting += 1;
    system.jobs.mutex.unlock(io);

    const info = try job.info();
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
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.init(alloc, io, tmp.dir);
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

    const jc = job_mod.JobCtx{
        .job = parent,
        .io = io,
        .allocator = alloc,
        .store = system.fsstore.rw(),
    };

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

test "yield_jobs reports done watched jobs while it runs them" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.init(alloc, io, tmp.dir);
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

    const jc = job_mod.JobCtx{
        .job = parent,
        .io = io,
        .allocator = alloc,
        .store = system.fsstore.rw(),
    };

    var changed = [_]u1{0};
    try jc.yield_jobs(&.{child_id}, &changed);
    try std.testing.expectEqual(@as(u1, 1), changed[0]);
}

test "a failed job keeps its error and cancels its children" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(alloc, io, tmp.dir);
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
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const payload_binary = embedded.want_payload_test;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(alloc, io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const root = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    var mounts = [_]linux.CSpawnTask.Mount{
        .{ .dst = "/dev", .src = .empty_dir },
    };

    // The payload loops until killed, so only the job's max_duration can end
    // it (well before its own 60-second deadline).
    const cspawn_task = linux.CSpawnTask{
        .init = .{ .memfd = root },
        .args = &.{ "payload", "sleep", "/dev/up.txt", "60" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try zmyc.marshal([]const u8, io, wo, "linux.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(linux.CSpawnTask, io, wo, cspawn_task);
    const task = Task{ .op_name = op_list, .input = input };

    // A one-second ceiling, far shorter than the payload's 60-second loop.
    var limit = try systemLimit();
    limit.max_duration = 1;

    const result = try system.spawn(rw.ro(), task, limit);
    const job = result[1];

    // Let the container register its process group so the timeout's kill has a
    // target; without this a kill before registration would leave the blocking
    // waitpid stuck until the payload's own deadline.
    for (0..250) |_| {
        if (job.kill_pgid.load(.seq_cst) != 0) break;
        _ = std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .awake) catch {};
    }

    // The ceiling elapses and the job is cancelled automatically; its result
    // is error.Canceled, not a completed task.
    try std.testing.expectError(error.Canceled, job.await());
}
