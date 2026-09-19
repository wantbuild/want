const std = @import("std");
const harness = @import("harness");
const Harness = harness.Harness;
const Task = harness.Task;
const Job = harness.Job;
const myc = harness.myc;

export fn _start() void {
    std.debug.print("Hello, World!\n", .{});

    var h = Harness.init();
    const io = h.io();
    _ = io;
    const rw = h.store();
    _ = rw;

    // Exercise post
    const data = "test_data";
    const cid = h.post(0, data) catch unreachable;

    // Exercise get
    var buf: [32]u8 = @splat(0);
    _ = h.get(cid, &buf) catch unreachable;

    // Exercise spawn via raw
    const op_name = "test_op";
    var dummy_input: [@sizeOf(myc.AnyValue)]u8 = @splat(0);
    const job_id = h.spawnRaw(op_name, &dummy_input) catch unreachable;

    // Exercise inspect
    const state = h.inspect(job_id) catch unreachable;
    _ = state;

    // Exercise yield
    var watching = [_]u32{job_id};
    var changed = [_]bool{false};
    h.yield(&watching, &changed) catch unreachable;

    // Exercise cancel
    h.cancel(job_id) catch unreachable;

    // Exercise Task and Job abstractions
    const current_task = h.task();
    _ = current_task;
    const dummy_any: myc.AnyValue = std.mem.zeroes(myc.AnyValue);
    const task = Task.init("test_task", dummy_any);
    const job = h.spawn(task) catch unreachable;
    _ = job.inspect() catch unreachable;
    _ = job.isDone() catch unreachable;
    job.cancel() catch unreachable;

    // Exercise output
    h.output(.{ .ok = dummy_any }) catch unreachable;
}
