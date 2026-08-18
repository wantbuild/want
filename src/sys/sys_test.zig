const std = @import("std");
const System = @import("sys.zig").System;
const Task = @import("job.zig").Task;
const stores = @import("stores");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");

test "system spawns mvm.identity task and awaits result" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.init(std.testing.allocator, std.testing.io, tmp.dir);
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

    const result = try system.spawn(mem.ro(), task);
    const job = result[1];

    const got = try job.await();

    try std.testing.expectEqual(input.ref.cid, got.ref.cid);
    try std.testing.expectEqual(input._type.ref.cid, got._type.ref.cid);
    try std.testing.expectEqual(input._type.type2.code, got._type.type2.code);
    try std.testing.expectEqual(input._type.type2.data, got._type.type2.data);
}
