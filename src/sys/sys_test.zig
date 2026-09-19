const std = @import("std");
const builtin = @import("builtin");
const System = @import("sys.zig").System;
const Task = @import("job.zig").Task;
const stores = @import("stores");
const wantfs = @import("wantfs");
const linux = @import("../exec/linux/linux.zig");
const zmyc = @import("zigcelium");
const exec_root = @import("../exec/root.zig");

/// importTmpFile imports the file `sub_path` within `dir` into the store.
/// wantfs.importPath requires an absolute host path, so the sub_path is
/// resolved first.
fn importTmpFile(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, dir: std.Io.Dir, sub_path: []const u8) !wantfs.Root {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try dir.realPathFile(io, sub_path, &buf);
    return wantfs.importPath(io, alloc, wo, buf[0..n]);
}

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

    // Import the payload binary into the store via wantfs.
    const root = try importTmpFile(std.testing.io, std.testing.allocator, wo, tmp.dir, "payload");

    var mounts = [_]linux.CSpawnTask.Mount{
        .{ .dst = "/dev", .src = .empty_dir },
    };

    // Build a CSpawnTask with an empty_dir mount at /dev so the payload
    // can write a file there. stdout/stderr go to the job's log directory.
    const cspawn_task = linux.CSpawnTask{
        .init = .{ .memfd = root },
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
    const input = try exec_root.task_marshaller.makeAnyValue(linux.CSpawnTask, std.testing.io, wo, cspawn_task);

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

    // The result should carry the payload's exit code. With the /dev mount,
    // the payload should succeed (exit 0).
    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(linux.CSpawnResult, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);
}

test "linux.cspawn snapshot mount materializes wantfs root into container" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const payload_binary = @embedFile("../embedded/want-payload-test");

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "payload", .data = payload_binary });

    const init_root = try importTmpFile(std.testing.io, std.testing.allocator, wo, tmp.dir, "payload");

    // Build a snapshot root containing a single file.
    const io = std.testing.io;
    var writer = wantfs.Writer.init(std.testing.allocator, wo);
    defer writer.deinit();
    try writer.startFile(io, "file.txt", 0o100644);
    try writer.appendData(io, "snapshot-ok\n");
    const snapshot_root = try writer.flush(io);

    var mounts = [_]linux.CSpawnTask.Mount{
        .{ .dst = "/ci", .src = .{ .snapshot = snapshot_root } },
    };

    const cspawn_task = linux.CSpawnTask{
        .init = .{ .memfd = init_root },
        .args = &.{ "payload", "check", "/ci/file.txt", "snapshot-ok\n" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, "linux.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(linux.CSpawnTask, std.testing.io, wo, cspawn_task);

    const task = Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(linux.CSpawnResult, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);

    // The snapshot is materialized once into a content-hash-keyed directory
    // under the executor's runtime dir, so later cspawns reuse it as an overlay
    // lower layer instead of re-materializing.
    var cache_dir = try tmp.dir.openDir(io, "exec/linux/snapshots/v1", .{ .iterate = true });
    defer cache_dir.close(io);
    var cache_it = cache_dir.iterate();
    var cache_entries: usize = 0;
    while (try cache_it.next(io)) |_| cache_entries += 1;
    try std.testing.expectEqual(@as(usize, 1), cache_entries);
}

test "linux.cspawn output mount captures container dir into wantfs root" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const payload_binary = @embedFile("../embedded/want-payload-test");

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "payload", .data = payload_binary });

    const init_root = try importTmpFile(std.testing.io, std.testing.allocator, wo, tmp.dir, "payload");

    var mounts = [_]linux.CSpawnTask.Mount{
        .{ .dst = "/out", .src = .output },
    };

    const cspawn_task = linux.CSpawnTask{
        .init = .{ .memfd = init_root },
        .args = &.{ "payload", "/out/foo.txt" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, "linux.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(linux.CSpawnTask, std.testing.io, wo, cspawn_task);

    const task = Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(linux.CSpawnResult, std.testing.io, std.testing.allocator, rw.ro(), got);
    defer std.testing.allocator.free(cspawn_result.outputs);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);
    try std.testing.expectEqual(@as(usize, 1), cspawn_result.outputs.len);

    // Materialize the captured output tree and verify the payload's file.
    var out_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer out_tmp.cleanup();
    try wantfs.materialize(std.testing.io, std.testing.allocator, rw.ro(), cspawn_result.outputs[0], out_tmp.dir);

    var out_buf: [64]u8 = undefined;
    const written = try out_tmp.dir.readFile(std.testing.io, "foo.txt", &out_buf);
    try std.testing.expectEqualStrings("spawn-ok\n", written);
}

test "linux.cspawn binds port-backed stdin/stdout" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const payload_binary = @embedFile("../embedded/want-payload-test");

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "payload", .data = payload_binary });

    const init_root = try importTmpFile(std.testing.io, std.testing.allocator, wo, tmp.dir, "payload");

    const stdin_port = try system.add_port(.{ .stdin = std.Io.File.stdin() });
    const stdout_port = try system.add_port(.{ .stdout = std.Io.File.stdout() });

    var mounts = [_]linux.CSpawnTask.Mount{
        .{ .dst = "/dev", .src = .empty_dir },
    };

    const cspawn_task = linux.CSpawnTask{
        .init = .{ .memfd = init_root },
        .args = &.{ "payload", "/dev/out.txt" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .{ .port = stdin_port },
        .stderr = .log,
        .stdout = .{ .port = stdout_port },
    };

    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, "linux.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(linux.CSpawnTask, std.testing.io, wo, cspawn_task);

    const task = Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(linux.CSpawnResult, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);
}

test "linux.cspawn container is killed when the job is cancelled" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const payload_binary = @embedFile("../embedded/want-payload-test");
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.init(alloc, io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const root = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    // The host staging dir is bind-mounted at /host so the payload can mark
    // that it is up (host-visible) and the test can observe it.
    var host_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const host_abs_len = try tmp.dir.realPath(io, &host_abs_buf);
    const host_abs = host_abs_buf[0..host_abs_len];

    var mounts = [_]linux.CSpawnTask.Mount{
        .{ .dst = "/dev", .src = .empty_dir },
        .{ .dst = "/host", .src = try linux.createHostPathMountSrc(&system, host_abs, .host_rw) },
    };

    // The payload touches /host/up.txt (host-visible) and then loops until
    // it is killed, so the test can observe the container running.
    const cspawn_task = linux.CSpawnTask{
        .init = .{ .memfd = root },
        .args = &.{ "payload", "sleep", "/host/up.txt", "60" },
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

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];

    // Wait until the container is up and the executor has registered the
    // kill target.
    for (0..250) |_| {
        if (job.kill_pgid.load(.seq_cst) != 0) break;
        var up_buf: [8]u8 = undefined;
        if (tmp.dir.readFile(io, "up.txt", &up_buf)) |data| {
            if (std.mem.startsWith(u8, data, "up\n")) break;
        } else |_| {}
        _ = std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .awake) catch {};
    }
    const pgid = job.kill_pgid.load(.seq_cst);
    try std.testing.expect(pgid != 0);

    // Cancelling the job must kill the container: the shim's process group
    // is SIGKILLed and the blocked wait in the executor returns.
    job.cancel();

    // The executor clears the kill target once its wait has returned.
    for (0..500) |_| {
        if (job.kill_pgid.load(.seq_cst) == 0) break;
        _ = std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(@as(i32, 0), job.kill_pgid.load(.seq_cst));

    // The killed process group must have no LIVE members: killed processes
    // may linger briefly as zombies (state Z) awaiting reap, which is not a
    // leak — the kernel reaps them once their parent exits.
    var gone = false;
    for (0..500) |_| {
        var live: usize = 0;
        var proc_dir = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch unreachable;
        defer proc_dir.close(io);
        var pit = proc_dir.iterate();
        while (try pit.next(io)) |entry| {
            var path_buf: [64]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buf, "/proc/{s}/stat", .{entry.name});
            var stat_buf: [4096]u8 = undefined;
            const f = std.Io.Dir.openFileAbsolute(io, path, .{}) catch continue;
            defer f.close(io);
            const n = f.readStreaming(io, &.{&stat_buf}) catch continue;
            var it = std.mem.tokenizeAny(u8, stat_buf[0..n], " ");
            _ = it.next(); // pid
            _ = it.next(); // comm (may contain spaces — handle simply)
            const state = it.next() orelse continue;
            _ = it.next(); // ppid
            const pgrp_str = it.next() orelse continue;
            const pgrp = std.fmt.parseInt(i32, pgrp_str, 10) catch continue;
            if (pgrp != pgid) continue;
            if (state.len == 1 and state[0] == 'Z') continue;
            live += 1;
        }
        if (live == 0) {
            gone = true;
            break;
        }
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(gone);
}
