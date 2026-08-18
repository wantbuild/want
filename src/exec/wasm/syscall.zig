const std = @import("std");
const sys = @import("../../sys/root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const zwasm = @import("zwasm");

pub fn defineSyscalls(linker: *zwasm.Linker, jc: *sys.JobCtx) !void {
    try linker.defineFuncCtx("env", "sys_spawn", jc, fn (*zwasm.Caller, u32, u32, u32, u32) u32, hostSpawn);
    try linker.defineFuncCtx("env", "sys_inspect", jc, fn (*zwasm.Caller, u32, u32) u32, hostInspect);
    try linker.defineFuncCtx("env", "sys_cancel", jc, fn (*zwasm.Caller, u32) u32, hostCancel);
    try linker.defineFuncCtx("env", "sys_yield", jc, fn (*zwasm.Caller, u32, u32, u32) u32, hostYield);
    try linker.defineFuncCtx("env", "sys_post", jc, fn (*zwasm.Caller, u32, u32, u32) u32, hostPost);
    try linker.defineFuncCtx("env", "sys_get", jc, fn (*zwasm.Caller, u32, u32, u32, u32) u32, hostGet);
}

fn hostSpawn(caller: *zwasm.Caller, op_name_ptr: u32, op_name_len: u32, input_ptr: u32, out_job_id_ptr: u32) u32 {
    const jc = caller.data(sys.JobCtx);
    const mem = caller.memory() orelse return 1;
    const op_name_bytes = mem.sliceAt(op_name_ptr, op_name_len) catch return 1;
    
    const op_name_cid = jc.post(op_name_bytes) catch return 1;
    const op_name_list = myc.String{ .ref = .{ .cid = op_name_cid }, .len = op_name_len };

    const any_value_bytes = mem.sliceAt(input_ptr, @sizeOf(myc.AnyValue)) catch return 1;
    var input_any_value: myc.AnyValue = undefined;
    @memcpy(std.mem.asBytes(&input_any_value), any_value_bytes);

    const task = sys.Task{
        .op_name = op_name_list,
        .input = input_any_value,
    };

    const job_id = jc.spawn(task) catch return 1;
    mem.write(out_job_id_ptr, job_id) catch return 1;
    return 0;
}

fn hostInspect(caller: *zwasm.Caller, job_id: u32, out_ptr: u32) u32 {
    const jc = caller.data(sys.JobCtx);
    const mem = caller.memory() orelse return 1;
    
    const info = jc.inspect(job_id) catch return 1;
    const is_done: u8 = switch (info.state) {
        .done => 1,
        .running => 0,
    };
    mem.write(out_ptr, @as(u8, is_done)) catch return 1;
    return 0;
}

fn hostCancel(caller: *zwasm.Caller, job_id: u32) u32 {
    const jc = caller.data(sys.JobCtx);
    jc.cancel(job_id) catch return 1;
    return 0;
}

fn hostYield(caller: *zwasm.Caller, watching_ptr: u32, changed_ptr: u32, len: u32) u32 {
    const jc = caller.data(sys.JobCtx);
    const mem = caller.memory() orelse return 1;

    var arena = std.heap.ArenaAllocator.init(jc.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const watching = alloc.alloc(u32, len) catch return 1;
    for (watching, 0..) |*w, i| {
        w.* = mem.read(u32, watching_ptr + @as(u32, @intCast(i * 4))) catch return 1;
    }

    const changed = alloc.alloc(u1, len) catch return 1;
    jc.yield_jobs(watching, changed) catch return 1;

    for (changed, 0..) |c, i| {
        mem.write(changed_ptr + @as(u32, @intCast(i)), @as(u8, @intCast(c))) catch return 1;
    }
    return 0;
}

fn hostPost(caller: *zwasm.Caller, data_ptr: u32, data_len: u32, out_cid_ptr: u32) u32 {
    const jc = caller.data(sys.JobCtx);
    const mem = caller.memory() orelse return 1;
    
    const data_bytes = mem.sliceAt(data_ptr, data_len) catch return 1;
    const cid = jc.post(data_bytes) catch return 1;
    
    const out_cid_bytes = mem.sliceAt(out_cid_ptr, @sizeOf(stores.CID)) catch return 1;
    @memcpy(out_cid_bytes, std.mem.asBytes(&cid));
    return 0;
}

fn hostGet(caller: *zwasm.Caller, cid_ptr: u32, out_buf_ptr: u32, out_buf_len: u32, out_len_ptr: u32) u32 {
    const jc = caller.data(sys.JobCtx);
    const mem = caller.memory() orelse return 1;
    
    const cid_bytes = mem.sliceAt(cid_ptr, @sizeOf(stores.CID)) catch return 1;
    var cid: stores.CID = undefined;
    @memcpy(std.mem.asBytes(&cid), cid_bytes);
    
    const out_buf = mem.sliceAt(out_buf_ptr, out_buf_len) catch return 1;
    const len = jc.get(cid, out_buf) catch return 1;
    
    mem.write(out_len_ptr, @as(u32, len)) catch return 1;
    return 0;
}
