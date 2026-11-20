const std = @import("std");
const sys = @import("sys");
const stores = @import("stores");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const zwasm = @import("zwasm");

pub fn defineSyscalls(linker: *zwasm.Linker, jc: *sys.Ctx) !void {
    try linker.defineFuncCtx("env", "sys_spawn", jc, fn (*zwasm.Caller, u32, u32, u32, u32) u32, hostSpawn);
    try linker.defineFuncCtx("env", "sys_inspect", jc, fn (*zwasm.Caller, u32, u32) u32, hostInspect);
    try linker.defineFuncCtx("env", "sys_cancel", jc, fn (*zwasm.Caller, u32) u32, hostCancel);
    try linker.defineFuncCtx("env", "sys_await_any", jc, fn (*zwasm.Caller, u32, u32, u32) u32, hostAwaitAny);
    try linker.defineFuncCtx("env", "sys_post", jc, fn (*zwasm.Caller, u32, u32, u32) u32, hostPost);
    try linker.defineFuncCtx("env", "sys_get", jc, fn (*zwasm.Caller, u32, u32, u32, u32) u32, hostGet);
    try linker.defineFuncCtx("env", "sys_log", jc, fn (*zwasm.Caller, u32, u32, u32, u32) u32, hostLog);
    try linker.defineFuncCtx("env", "sys_task", jc, fn (*zwasm.Caller, u32, u32, u32, u32) u32, hostTask);
    try linker.defineFuncCtx("env", "sys_output", jc, fn (*zwasm.Caller, u32, u32) u32, hostOutput);
}

fn hostSpawn(caller: *zwasm.Caller, op_name_ptr: u32, op_name_len: u32, input_ptr: u32, out_job_id_ptr: u32) u32 {
    const jc = caller.data(sys.Ctx);
    const mem = caller.memory() orelse return 1;
    const op_name_bytes = mem.sliceAt(op_name_ptr, op_name_len) catch return 1;

    const op_name_small = myccanon.SmallString.init(op_name_bytes) catch return 1;

    const any_value_bytes = mem.sliceAt(input_ptr, @sizeOf(myc.AnyValue)) catch return 1;
    var input_any_value: myc.AnyValue = undefined;
    @memcpy(std.mem.asBytes(&input_any_value), any_value_bytes);

    const task = sys.Task{
        .op_name = op_name_small,
        .input = input_any_value,
    };

    const job_id = jc.spawn(task, jc.budget) catch return 1;
    // Spawning a job through the port admits it immediately, matching the mvm
    // job port: a guest that awaits a child expects it to run.
    jc.start(job_id) catch return 1;
    mem.write(out_job_id_ptr, job_id) catch return 1;
    return 0;
}

fn hostInspect(caller: *zwasm.Caller, job_id: u32, out_ptr: u32) u32 {
    const jc = caller.data(sys.Ctx);
    const mem = caller.memory() orelse return 1;

    const info = jc.inspect(job_id) catch return 1;
    const is_done: u8 = switch (info.state) {
        .done => 1,
        .spawned, .running => 0,
    };
    mem.write(out_ptr, @as(u8, is_done)) catch return 1;
    return 0;
}

fn hostCancel(caller: *zwasm.Caller, job_id: u32) u32 {
    const jc = caller.data(sys.Ctx);
    jc.cancel(job_id) catch return 1;
    return 0;
}

fn hostAwaitAny(caller: *zwasm.Caller, watching_ptr: u32, len: u32, out_job_id_ptr: u32) u32 {
    const jc = caller.data(sys.Ctx);
    const mem = caller.memory() orelse return 1;

    var arena = std.heap.ArenaAllocator.init(jc.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const watching = alloc.alloc(u32, len) catch return 1;
    for (watching, 0..) |*w, i| {
        w.* = mem.read(u32, watching_ptr + @as(u32, @intCast(i * 4))) catch return 1;
    }

    const done = jc.awaitAny(watching) catch return 1;
    mem.write(out_job_id_ptr, done) catch return 1;
    return 0;
}

fn hostPost(caller: *zwasm.Caller, data_ptr: u32, data_len: u32, out_cid_ptr: u32) u32 {
    const jc = caller.data(sys.Ctx);
    const mem = caller.memory() orelse return 1;

    const data_bytes = mem.sliceAt(data_ptr, data_len) catch return 1;
    // REFS-POSSIBLE: the guest controls these raw bytes and they may contain
    // Refs, so the 0 salt cannot be proven correct.
    const cid = jc.store.post(jc.io, 0, data_bytes) catch return 1;

    const out_cid_bytes = mem.sliceAt(out_cid_ptr, @sizeOf(stores.CID)) catch return 1;
    @memcpy(out_cid_bytes, std.mem.asBytes(&cid));
    return 0;
}

fn hostGet(caller: *zwasm.Caller, cid_ptr: u32, out_buf_ptr: u32, out_buf_len: u32, out_len_ptr: u32) u32 {
    const jc = caller.data(sys.Ctx);
    const mem = caller.memory() orelse return 1;

    const cid_bytes = mem.sliceAt(cid_ptr, @sizeOf(stores.CID)) catch return 1;
    var cid: stores.CID = undefined;
    @memcpy(std.mem.asBytes(&cid), cid_bytes);

    const out_buf = mem.sliceAt(out_buf_ptr, out_buf_len) catch return 1;
    // A CID may live in the writable store (posted by the guest) or in the
    // task's input store; serve writable-store misses from the input store.
    const len = len_blk: {
        if (jc.store.get(jc.io, cid, out_buf)) |n| break :len_blk n else |_| {}
        break :len_blk jc.input().store.get(jc.io, cid, out_buf) catch |err| {
            std.debug.print("hostGet error: {any} for cid={x} out_buf_len={d}\n", .{ err, cid, out_buf_len });
            return 1;
        };
    };

    mem.write(out_len_ptr, @as(u32, len)) catch return 1;
    return 0;
}

fn hostLog(caller: *zwasm.Caller, name_ptr: u32, name_len: u32, data_ptr: u32, data_len: u32) u32 {
    const jc = caller.data(sys.Ctx);
    const mem = caller.memory() orelse return 1;

    const name_bytes = mem.sliceAt(name_ptr, name_len) catch return 1;
    const data_bytes = mem.sliceAt(data_ptr, data_len) catch return 1;

    // A guest-supplied name is bounded to a LogName (31 bytes); an over-long
    // name is rejected rather than creating a stray log stream.
    const name = sys.LogName.init(name_bytes) catch return 1;
    const w = jc.openLog(name).writer();
    w.writeAll(data_bytes) catch return 1;
    w.flush() catch return 1;
    return 0;
}

fn hostTask(caller: *zwasm.Caller, op_name_ptr: u32, max_op_name_len: u32, out_op_name_len_ptr: u32, out_input_ptr: u32) u32 {
    const jc = caller.data(sys.Ctx);
    const mem = caller.memory() orelse return 1;

    const input = jc.input();
    const task = input.task;

    // Copy the packed field out before slicing: a pointer into the packed
    // Task cannot coerce to a normal pointer in Zig 0.17.
    const task_op_name = task.op_name;
    const op_name_slice = task_op_name.str();
    const to_copy = @min(op_name_slice.len, max_op_name_len);
    if (to_copy > 0 and op_name_ptr != 0) {
        const dest = mem.sliceAt(op_name_ptr, @as(u32, @intCast(to_copy))) catch return 1;
        @memcpy(dest, op_name_slice[0..to_copy]);
    }

    if (out_op_name_len_ptr != 0) {
        mem.write(out_op_name_len_ptr, @as(u32, @intCast(to_copy))) catch return 1;
    }

    if (out_input_ptr != 0) {
        var input_val = task.input;
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const wasm_mod = @import("wasm.zig");
        if (wasm_mod.Task.fromAnyValue(alloc, jc.io, input.store, task.input)) |wt| {
            input_val = wt.input;
        } else |_| {}

        const input_dest = mem.sliceAt(out_input_ptr, @sizeOf(myc.AnyValue)) catch return 1;
        @memcpy(input_dest, std.mem.asBytes(&input_val));
    }

    return 0;
}

fn hostOutput(caller: *zwasm.Caller, tag: u32, any_value_ptr: u32) u32 {
    const jc = caller.data(sys.Ctx);
    const mem = caller.memory() orelse return 1;

    const any_value_bytes = mem.sliceAt(any_value_ptr, @sizeOf(myc.AnyValue)) catch return 1;
    var av: myc.AnyValue = undefined;
    @memcpy(std.mem.asBytes(&av), any_value_bytes);

    const res: sys.Result = switch (tag) {
        0 => .{ .ok = .{ .value = av } },
        1 => .{ .err = av },
        else => return 1,
    };
    jc.setOutput(res);
    return 0;
}
