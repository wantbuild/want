const std = @import("std");
const builtin = @import("builtin");
const System = @import("sys.zig").System;
const Task = @import("job.zig").Task;
const stores = @import("stores");
const wantfs = @import("wantfs");
const linux = @import("../exec/linux/linux.zig");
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

    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    try std.testing.expectEqual(input.ref.cid, got.ref.cid);
    try std.testing.expectEqual(input._type.ref.cid, got._type.ref.cid);
    try std.testing.expectEqual(input._type.type2.code, got._type.type2.code);
    try std.testing.expectEqual(input._type.type2.data, got._type.type2.data);
}

test "linux.cspawn imports payload, executes, and returns exit code" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const payload_binary = @embedFile("../embedded/want-payload-test");

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    // Use the system's own store so cspawn can read the imported data.
    const rw = system.fsstore.rw();
    const wo = rw.wo();

    // Write the payload to a temp file so we can import it via wantfs.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "payload", .data = payload_binary });
    var payload_file = try tmp.dir.openFile(std.testing.io, "payload", .{});
    defer payload_file.close(std.testing.io);

    // Import the payload binary into the store via wantfs.
    const root = try wantfs.importFile(std.testing.io, wo, payload_file);

    var mounts = [_]linux.CSpawnTask.Mount{
        .{ .dst = "/dev", .src = .empty_dir },
    };

    // Build a CSpawnTask with an empty_dir mount at /dev so the payload
    // can write a file there. stdout/stderr go to the job's log directory.
    const cspawn_task = linux.CSpawnTask{
        .init = root,
        .args = &.{ "payload", "/dev/out.txt" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    // Marshal the task.
    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, "linux.cspawn");
    const input = try zmyc.makeAnyValue(linux.CSpawnTask, std.testing.io, wo, cspawn_task);

    const task = Task{
        .op_name = op_list,
        .input = input,
    };

    // Spawn and await.
    const result = try system.spawn(rw.ro(), task);
    const job = result[1];
    const res = job.await() catch |err| {
        std.debug.print("cspawn job failed: {s}\n", .{@errorName(err)});
        return err;
    };
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    // The result should be a u8 exit code. With the /dev mount, the
    // payload should succeed (exit 0).
    const exit_code = try zmyc.unwrapAnyValue(u8, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 0), exit_code);
}
