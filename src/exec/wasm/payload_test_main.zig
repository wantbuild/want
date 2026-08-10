const std = @import("std");
const Harness = @import("harness.zig").Harness;

export fn _start() void {
    std.debug.print("Hello, World!\n", .{});
    
    var h = Harness.init();
    
    // Exercise post
    const data = "test_data";
    const cid = h.post(data) catch unreachable;

    // Exercise get
    var buf: [32]u8 = [_]u8{0} ** 32;
    _ = h.get(cid, &buf) catch unreachable;

    // Exercise spawn
    const op_name = "test_op";
    var dummy_input: [32]u8 = [_]u8{0} ** 32;
    const job_id = h.spawn(op_name, &dummy_input) catch unreachable;

    // Exercise inspect
    const state = h.inspect(job_id) catch unreachable;
    _ = state;

    // Exercise yield
    var watching = [_]u32{job_id};
    var changed = [_]bool{false};
    h.yield(&watching, &changed) catch unreachable;

    // Exercise cancel
    h.cancel(job_id) catch unreachable;
}
