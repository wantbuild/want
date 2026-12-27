const std = @import("std");
const builtin = @import("builtin");

const sys = @import("sys");
const exec_root = @import("../root.zig");
const embedded = @import("embedded");
const myccanon = @import("myccanon");
const stores = @import("stores");
const wantfs = @import("wantfs");

const host = @import("host.zig");

const System = sys.System;
const Task = sys.Task;
const hostCost = sys.hostCost;

const payload_binary = embedded.want_payload_test;

/// importTmpFile imports the file `sub_path` within `dir` into the store.
/// wantfs.importPath requires an absolute host path, so the sub_path is
/// resolved first.
fn importTmpFile(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, dir: std.Io.Dir, sub_path: []const u8) !wantfs.Segment {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try dir.realPathFile(io, sub_path, &buf);
    return wantfs.importPath(io, alloc, wo, buf[0..n]);
}

test "host.cspawn imports payload, executes, and returns exit code" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    // Use the system's own store so cspawn can read the imported data.
    const rw = system.store.rw();
    const wo = rw.wo();

    // Write the payload to a temp file so we can import it via wantfs.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "payload", .data = payload_binary });

    // Import the payload binary into the store via wantfs.
    const root = try importTmpFile(std.testing.io, std.testing.allocator, wo, tmp.dir, "payload");

    var mounts = [_]host.CSpawnTask.Mount{
        .{ .dst = "/dev", .src = .empty_dir },
    };

    // Build a CSpawnTask with an empty_dir mount at /dev so the payload
    // can write a file there. stdout/stderr go to the job's log directory.
    const cspawn_task = host.CSpawnTask{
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
    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, std.testing.io, wo, cspawn_task);

    const task = Task{
        .op_name = op_list,
        .input = input,
    };

    // Spawn and await.
    const result = try system.spawn(rw.ro(), task);
    const job = result[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    // The result should carry the payload's exit code. With the /dev mount,
    // the payload should succeed (exit 0).
    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);
}

test "host.cspawn enforces the memory budget" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // Enforcement runs through a systemd user scope; without a user bus the
    // spawner downgrades to an uncapped container, so skip rather than assert.
    {
        const uid = std.os.linux.getuid();
        var bus_buf: [64]u8 = undefined;
        const bus = try std.fmt.bufPrint(&bus_buf, "/run/user/{d}/bus", .{uid});
        std.Io.Dir.accessAbsolute(std.testing.io, bus, .{}) catch return error.SkipZigTest;
    }

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "payload", .data = payload_binary });
    const root = try importTmpFile(std.testing.io, std.testing.allocator, wo, tmp.dir, "payload");

    // A 64 MiB job budget, with a payload that faults in 256 MiB: the kernel
    // must OOM-kill it, so the container exits non-zero.
    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = root },
        .args = &.{ "payload", "alloc", "256" },
        .env = &.{},
        .wd = "",
        .mounts = &.{},
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, std.testing.io, wo, cspawn_task);
    const task = Task{ .op_name = op_list, .input = input };

    const result = try system.spawnWithBudget(rw.ro(), task, .{ .memory = 64 * 1024 * 1024 });
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expect(cspawn_result.exit_code != 0);
}

test "host.cspawn enforces the cpu budget" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // Like the memory test, enforcement runs through a systemd user scope;
    // without a user bus the spawner downgrades to an uncapped container, so
    // skip rather than assert.
    {
        const uid = std.os.linux.getuid();
        var bus_buf: [64]u8 = undefined;
        const bus = try std.fmt.bufPrint(&bus_buf, "/run/user/{d}/bus", .{uid});
        std.Io.Dir.accessAbsolute(std.testing.io, bus, .{}) catch return error.SkipZigTest;
    }

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const root = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    // The host staging dir is bind-mounted at /host so the payload can write
    // the CPU time it observed.
    var host_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const host_abs_len = try tmp.dir.realPath(io, &host_abs_buf);
    const host_abs = host_abs_buf[0..host_abs_len];

    var mounts = [_]host.CSpawnTask.Mount{
        .{ .dst = "/host", .src = try host.createHostPathMountSrc(&system, host_abs, .host_rw) },
    };

    // Spin for 1s of wall time under a quarter-core quota: an unthrottled
    // process would consume ~1000ms of CPU; the capped one near 250ms.
    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = root },
        .args = &.{ "payload", "spin", "/host/cpu.txt", "1000" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, io, wo, cspawn_task);
    const task = Task{ .op_name = op_list, .input = input };

    // A quarter of one core (250_000 microseconds per second), which fits
    // comfortably under the root's 75% budget on any host.
    const result = try system.spawnWithBudget(rw.ro(), task, .{ .memory = 256 * 1024 * 1024, .cpu = 250_000 });
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, io, alloc, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);

    var cpu_buf: [32]u8 = undefined;
    const data = try tmp.dir.readFile(io, "cpu.txt", &cpu_buf);
    const cpu_ms = try std.fmt.parseInt(u64, std.mem.trim(u8, data, " \n"), 10);

    // The quota is 25% of a core over 1s, so CPU time should be well under the
    // ~1000ms an unthrottled spin would burn. Allow slack for scheduler
    // granularity while staying below the unthrottled figure.
    try std.testing.expect(cpu_ms > 0);
    try std.testing.expect(cpu_ms < 700);
}

test "host.cspawn snapshot mount materializes wantfs root into container" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "payload", .data = payload_binary });

    const init_seg = try importTmpFile(std.testing.io, std.testing.allocator, wo, tmp.dir, "payload");

    // Build a snapshot root containing a single file.
    const io = std.testing.io;
    var writer = try wantfs.Writer.init(std.testing.allocator, wo);
    defer writer.deinit();
    try writer.startFile(io, "file.txt", 0o100644);
    try writer.appendData(io, "snapshot-ok\n");
    const snapshot_root = try writer.flush(io);

    var mounts = [_]host.CSpawnTask.Mount{
        .{ .dst = "/ci", .src = .{ .snapshot = snapshot_root } },
    };

    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = init_seg },
        .args = &.{ "payload", "check", "/ci/file.txt", "snapshot-ok\n" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, std.testing.io, wo, cspawn_task);

    const task = Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);

    // The snapshot is materialized once into a content-hash-keyed directory
    // under the executor's state dir, so later cspawns reuse it as an overlay
    // lower layer instead of re-materializing.
    var cache_dir = try tmp.dir.openDir(io, "exec/host/snapshot", .{ .iterate = true });
    defer cache_dir.close(io);
    var cache_it = cache_dir.iterate();
    var cache_entries: usize = 0;
    while (try cache_it.next(io)) |_| cache_entries += 1;
    try std.testing.expectEqual(@as(usize, 1), cache_entries);
}

test "host.cspawn output mount captures container dir into wantfs root" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "payload", .data = payload_binary });

    const init_seg = try importTmpFile(std.testing.io, std.testing.allocator, wo, tmp.dir, "payload");

    var mounts = [_]host.CSpawnTask.Mount{
        .{ .dst = "/out", .src = .output },
    };

    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = init_seg },
        .args = &.{ "payload", "/out/foo.txt" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, std.testing.io, wo, cspawn_task);

    const task = Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, std.testing.io, std.testing.allocator, rw.ro(), got);
    defer cspawn_result.output.root.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);
    try std.testing.expect(cspawn_result.output == .root);

    // Materialize the captured output tree and verify the payload's file.
    var out_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer out_tmp.cleanup();
    try wantfs.materialize(std.testing.io, std.testing.allocator, rw.ro(), cspawn_result.output.root, out_tmp.dir);

    var out_buf: [64]u8 = undefined;
    const written = try out_tmp.dir.readFile(std.testing.io, "foo.txt", &out_buf);
    try std.testing.expectEqualStrings("spawn-ok\n", written);
}

test "host.cspawn maps subordinate ids when the host has them" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "payload", .data = payload_binary });

    const init_seg = try importTmpFile(std.testing.io, std.testing.allocator, wo, tmp.dir, "payload");

    // The payload switches to container id 1/1: mapped only when the executor
    // installed the caller's subordinate-id range. This is the id an image
    // with a non-root USER (e.g. postgres uid 999) needs.
    var mounts = [_]host.CSpawnTask.Mount{};
    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = init_seg },
        .args = &.{ "payload", "become", "1", "1" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, std.testing.io, wo, cspawn_task);

    const task = Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, std.testing.io, std.testing.allocator, rw.ro(), got);
    // Exit 2 means id 1 is unmapped: the host has no /etc/subuid range or no
    // newuidmap/newgidmap, so the executor fell back to the single-id mapping.
    if (cspawn_result.exit_code == 2) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);
}

test "host.cspawn binds port-backed stdin/stdout" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "payload", .data = payload_binary });

    const init_seg = try importTmpFile(std.testing.io, std.testing.allocator, wo, tmp.dir, "payload");

    // The ports borrow these interfaces; the test frame keeps them alive. They
    // back onto /dev/null and the test's tmp dir, never the real process stdio:
    // a port that borrowed fd 0/1 would let container I/O land in the test
    // runner's protocol stream (see DEV.md).
    var stdin_file = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{});
    defer stdin_file.close(std.testing.io);
    var stdin_buf: [4096]u8 = undefined;
    var stdin_reader = std.Io.File.Reader.init(stdin_file, std.testing.io, &stdin_buf);
    var stdout_file = try tmp.dir.createFile(std.testing.io, "port-stdout.txt", .{});
    defer stdout_file.close(std.testing.io);
    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(stdout_file, std.testing.io, &stdout_buf);
    const stdin_port = try system.add_port(.{ .bytes_in = &stdin_reader.interface });
    const stdout_port = try system.add_port(.{ .bytes_out = &stdout_writer.interface });

    var mounts = [_]host.CSpawnTask.Mount{
        .{ .dst = "/dev", .src = .empty_dir },
    };

    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = init_seg },
        .args = &.{ "payload", "/dev/out.txt" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .{ .port = stdin_port },
        .stderr = .log,
        .stdout = .{ .port = stdout_port },
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, std.testing.io, wo, cspawn_task);

    const task = Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, std.testing.io, std.testing.allocator, rw.ro(), got);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);
}

test "host.cspawn container is killed when the job is cancelled" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const root = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    // The host staging dir is bind-mounted at /host so the payload can mark
    // that it is up (host-visible) and the test can observe it.
    var host_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const host_abs_len = try tmp.dir.realPath(io, &host_abs_buf);
    const host_abs = host_abs_buf[0..host_abs_len];

    var mounts = [_]host.CSpawnTask.Mount{
        .{ .dst = "/dev", .src = .empty_dir },
        .{ .dst = "/host", .src = try host.createHostPathMountSrc(&system, host_abs, .host_rw) },
    };

    // The payload touches /host/up.txt (host-visible) and then loops until
    // it is killed, so the test can observe the container running.
    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = root },
        .args = &.{ "payload", "sleep", "/host/up.txt", "60" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, io, wo, cspawn_task);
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

test "host.cspawn job is cancelled after exceeding timeout" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const root = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    var mounts = [_]host.CSpawnTask.Mount{
        .{ .dst = "/dev", .src = .empty_dir },
    };

    // The payload loops until killed, so only the job's timeout can end
    // it (well before its own 60-second deadline).
    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = root },
        .args = &.{ "payload", "sleep", "/dev/up.txt", "60" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, io, wo, cspawn_task);
    const task = Task{ .op_name = op_list, .input = input };

    // A one-second ceiling, far shorter than the payload's 60-second loop.
    var budget = try hostCost();
    budget.timeout = 1;

    const result = try system.spawnWithBudget(rw.ro(), task, budget);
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

// dirGone reports whether `name` under `dir` no longer exists.
fn dirGone(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    if (dir.openDir(io, name, .{})) |d| {
        d.close(io);
        return false;
    } else |err| {
        return err == error.FileNotFound;
    }
}

test "host.cspawn drive mounts are host-backed and cleaned up" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const root = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    // Two drives exercise the numbered scratch naming (drive-0, drive-1).
    var mounts = [_]host.CSpawnTask.Mount{
        .{ .dst = "/d0", .src = .{ .drive = 8 * 1024 * 1024 } },
        .{ .dst = "/d1", .src = .{ .drive = 8 * 1024 * 1024 } },
    };

    // The payload marks /d0/up.txt and then loops until killed, so the test can
    // observe the write on the host side and end the job deterministically.
    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = root },
        .args = &.{ "payload", "sleep", "/d0/up.txt", "60" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, io, wo, cspawn_task);
    const task = Task{ .op_name = op_list, .input = input };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];
    // Reach the scratch dir through the job's public Ctx, not Job internals;
    // dir() blocks until the delayed setup completes.
    const jc = job.ctx();
    const job_dir = try jc.dir();

    // The container's write must land in the job's host-backed scratch dir
    // (drive-0), proving the drive is a disk bind rather than tmpfs.
    var observed = false;
    for (0..250) |_| {
        var up_buf: [8]u8 = undefined;
        if (job_dir.readFile(io, "drive-0/up.txt", &up_buf)) |data| {
            if (std.mem.eql(u8, data, "up\n")) {
                observed = true;
                break;
            }
        } else |_| {}
        _ = std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .awake) catch {};
    }
    try std.testing.expect(observed);

    // End the container deterministically; the executor's cleanup then removes
    // both numbered drive dirs. The job releases its own dir handle when it
    // finishes, so the wait reopens the job's dir from the state dir each
    // round instead of holding the job's handle.
    job.cancel();

    const hex = job.fqid.toString();
    var path_buf: [4 + 32 + 1]u8 = undefined;
    const job_path = try std.fmt.bufPrint(&path_buf, "job/{s}", .{hex[0..]});

    var cleaned = false;
    for (0..500) |_| {
        const dir = try system.state_dir.openDir(io, job_path, .{});
        defer dir.close(io);
        if (dirGone(io, dir, "drive-0") and dirGone(io, dir, "drive-1")) {
            cleaned = true;
            break;
        }
        _ = std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    if (!cleaned) {
        // Name what survived: a drive dir that stays behind is either still
        // mounted (the container was not fully killed) or held by a file the
        // host cannot remove (a mapped subordinate id wrote it). Open the job
        // dir fresh: the job released its own handle when it finished.
        const left = system.state_dir.openDir(io, job_path, .{}) catch null;
        if (left) |dir| {
            defer dir.close(io);
            std.debug.print("drive cleanup timed out: drive-0 gone={} drive-1 gone={}\n", .{
                dirGone(io, dir, "drive-0"),
                dirGone(io, dir, "drive-1"),
            });
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                std.debug.print("  left behind: {s} ({s})\n", .{ entry.name, @tagName(entry.kind) });
            }
        }
    }
    try std.testing.expect(cleaned);

    // The final check opens the job dir again: the job's own handle was
    // released when it finished.
    const check_dir = try system.state_dir.openDir(io, job_path, .{});
    defer check_dir.close(io);
    try std.testing.expectError(error.FileNotFound, check_dir.openDir(io, "drive-0", .{}));
    try std.testing.expectError(error.FileNotFound, check_dir.openDir(io, "drive-1", .{}));
}

test "host.cspawn removes subuid-owned scratch through the cleanup shim" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const root = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    var mounts = [_]host.CSpawnTask.Mount{
        .{ .dst = "/d0", .src = .{ .drive = 8 * 1024 * 1024 } },
    };

    // The payload chowns a directory under the drive to container id 1 (the
    // host's first subordinate id) and writes a file inside it. On the host
    // that directory is owned by the subuid and mode 0700, so the caller
    // cannot descend into it; only a process in the container's id mapping
    // can remove it.
    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = root },
        .args = &.{ "payload", "subid-scratch", "/d0/scratch" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, io, wo, cspawn_task);
    const task = Task{ .op_name = op_list, .input = input };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];
    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, io, alloc, rw.ro(), got);

    // Exit 2 means id 1 is unmapped: the host has no /etc/subuid range or no
    // newuidmap/newgidmap, so the container cannot create subuid-owned scratch.
    if (cspawn_result.exit_code == 2) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);

    // The executor's cleanup ran before the job completed and must have removed
    // the whole drive, subuid-owned directory included. The job released its
    // own handle when it finished, so dir() reopens the tree for the check.
    const jc = job.ctx();
    const job_dir = try jc.dir();
    try std.testing.expect(dirGone(io, job_dir, "drive-0"));
}

/// runPayload spawns the embedded test payload through host.cspawn with
/// `mounts` and `args`, awaits the container, and returns its exit code.
fn runPayload(system: *System, root: wantfs.Segment, mounts: []host.CSpawnTask.Mount, args: []const []const u8) !u8 {
    const io = std.testing.io;
    const rw = system.store.rw();
    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = root },
        .args = args,
        .env = &.{},
        .wd = "",
        .mounts = mounts,
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };
    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, io, rw.wo(), cspawn_task);
    const task = Task{ .op_name = op_list, .input = input };
    const result = try system.spawn(rw.ro(), task);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, io, std.testing.allocator, rw.ro(), got);
    return cspawn_result.exit_code;
}

test "host.cspawn cache mounts persist in dirty mode and reset in empty mode" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    // The executor persists named caches by default, so naming a cache is the
    // task's explicit opt-in to sharing state across runs.
    try std.testing.expectEqual(host.CacheMode.dirty, exec_root.Executor.concrete(system.execs).host.cache_mode);

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const root = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    const cache_port = try system.add_port(.{ .cache = "it-cache" });
    defer system.drop_port(cache_port);
    var mounts = [_]host.CSpawnTask.Mount{
        .{ .dst = "/c", .src = .{ .cache = cache_port } },
    };

    // The first dirty run writes a file under the cache mount.
    const write_args = [_][]const u8{ "payload", "/c/state.txt" };
    try std.testing.expectEqual(@as(u8, 0), try runPayload(&system, root, &mounts, write_args[0..]));

    // The write landed in the host executor's state dir, not in the job dir.
    var host_buf: [16]u8 = undefined;
    const host_data = try tmp.dir.readFile(io, "exec/host/cache/v1/it-cache/state.txt", &host_buf);
    try std.testing.expectEqualStrings("spawn-ok\n", host_data);

    // A second dirty run observes the persisted file.
    const check_args = [_][]const u8{ "payload", "check", "/c/state.txt", "spawn-ok\n" };
    try std.testing.expectEqual(@as(u8, 0), try runPayload(&system, root, &mounts, check_args[0..]));

    // Empty mode gives a fresh empty directory, so the same check fails. The
    // task is bit-identical to the dirty check above, which also proves the
    // result cache skipped it: a cached hit would have returned 0.
    exec_root.Executor.concrete(system.execs).host.cache_mode = .empty;
    try std.testing.expectEqual(@as(u8, 1), try runPayload(&system, root, &mounts, check_args[0..]));
}

test "host.cspawn overlay mount round-trips through the marshaller" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();
    const wo = mem.wo();

    // The layers are recursive mount sources carried as AnyValues; the round
    // trip proves the descriptor nesting composes and each layer decodes back.
    const Src = host.CSpawnTask.Mount.Src;
    const rlayer = try exec_root.task_marshaller.makeAnyValue(Src, io, wo, Src{ .drive = 1 });
    const wlayer = try exec_root.task_marshaller.makeAnyValue(Src, io, wo, Src{ .drive = 2 });
    const src = Src{ .overlay = .{ .rlayer = rlayer, .wlayer = wlayer } };

    const av = try exec_root.task_marshaller.makeAnyValue(Src, io, wo, src);
    const back = try exec_root.task_marshaller.unwrapAnyValue(Src, io, alloc, mem.ro(), av);
    try std.testing.expect(back == .overlay);
    const r = try exec_root.task_marshaller.unwrapAnyValue(Src, io, alloc, mem.ro(), back.overlay.rlayer);
    const w = try exec_root.task_marshaller.unwrapAnyValue(Src, io, alloc, mem.ro(), back.overlay.wlayer);
    try std.testing.expect(r == .drive and r.drive == 1);
    try std.testing.expect(w == .drive and w.drive == 2);
}

test "host.cspawn overlay serves a snapshot lower with a tmpfs upper" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const root = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    // The read-only lower is a snapshot holding seed.txt; the writable upper is
    // a tmpfs. `cat` reading the seed through the overlay and writing a copy to
    // the upper proves both layers work (exit 0), without needing write access
    // to the snapshot.
    try tmp.dir.createDirPath(io, "lower");
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/seed.txt", .data = "seeded\n" });
    const lower = try importTmpFile(io, alloc, wo, tmp.dir, "lower");
    defer lower.deinit(alloc);
    const rlayer = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask.Mount.Src, io, wo, host.CSpawnTask.Mount.Src{ .snapshot = lower });
    const wlayer = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask.Mount.Src, io, wo, host.CSpawnTask.Mount.Src{ .tmpfs = 64 * 1024 * 1024 });

    var mounts = [_]host.CSpawnTask.Mount{
        .{ .dst = "/mnt", .src = .{ .overlay = .{ .rlayer = rlayer, .wlayer = wlayer } } },
    };
    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = root },
        .args = &.{ "payload", "cat", "/mnt/seed.txt", "/mnt/out.txt" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, io, wo, cspawn_task);
    const task = Task{ .op_name = op_list, .input = input };

    const result = try system.spawn(rw.ro(), task);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, io, alloc, rw.ro(), got);
    if (cspawn_result.exit_code != 0) {
        var log_buf: [2048]u8 = undefined;
        // The job released its own handle when it finished; dir() reopens the
        // tree for the diagnostic read.
        const jc = result[1].ctx();
        const job_dir = try jc.dir();
        if (job_dir.readFile(io, "log/stderr", &log_buf)) |data| {
            std.debug.print("overlay container stderr:\n{s}\n", .{data});
        } else |_| {}
    }
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);
}

test "host.cspawn proxies outbound TCP through a tun interface" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // The test needs the host's TUN device; skip where it is unavailable.
    {
        var tun = std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/net/tun", .{}) catch return error.SkipZigTest;
        tun.close(std.testing.io);
    }

    const net = std.Io.net;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const init_seg = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    // A host listener on loopback. The container reaches it at the interface
    // peer (10.0.2.2), which the proxy rewrites to 127.0.0.1.
    var addr = try net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.socket.close(io);
    const port = server.socket.address.getPort();

    const Serve = struct {
        fn run(io_: std.Io, s: *net.Server) std.Io.Cancelable!void {
            const stream = s.accept(io_) catch return;
            defer stream.close(io_);
            var buf: [64]u8 = undefined;
            var w = stream.writer(io_, &buf);
            w.interface.writeAll("hello-net\n") catch return;
            w.interface.flush() catch return;
        }
    };
    var fut = try io.concurrent(Serve.run, .{ io, &server });

    // The client is the container, which may never connect (e.g. when the
    // container cannot start). Cancel the accept future on every exit path,
    // including a skipped test, so the server thread never outlives the test.
    defer _ = fut.cancel(io) catch {};

    const cap = try system.add_port(.{ .internet = {} });
    var networks = [_]host.CSpawnTask.NetworkConfig{
        .{ .name = "tun0", .backend = .{ .internet = cap } },
    };
    var mounts = [_]host.CSpawnTask.Mount{
        .{ .dst = "/out", .src = .output },
    };

    var port_buf: [8]u8 = undefined;
    const port_str = try std.fmt.bufPrint(&port_buf, "{d}", .{port});

    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = init_seg },
        .args = &.{ "payload", "connect", "10.0.2.2", port_str, "/out/recv.txt" },
        .env = &.{},
        .wd = "",
        .mounts = mounts[0..],
        .network = networks[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, io, wo, cspawn_task);
    const task = Task{ .op_name = op_list, .input = input };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];
    const res = try job.await();

    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, io, alloc, rw.ro(), got);
    defer cspawn_result.output.root.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);

    var out_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer out_tmp.cleanup();
    try wantfs.materialize(io, alloc, rw.ro(), cspawn_result.output.root, out_tmp.dir);

    var out_buf: [64]u8 = undefined;
    const written = try out_tmp.dir.readFile(io, "recv.txt", &out_buf);
    try std.testing.expectEqualStrings("hello-net\n", written);
}

test "host.cspawn log backend summarizes packets and forwards nothing" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    {
        var tun = std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/net/tun", .{}) catch return error.SkipZigTest;
        tun.close(std.testing.io);
    }

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const init_seg = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    var log_file = try tmp.dir.createFile(io, "net.log", .{});
    defer log_file.close(io);
    var log_writer_buf: [4096]u8 = undefined;
    var log_writer = std.Io.File.Writer.init(log_file, io, &log_writer_buf);
    const cap = try system.add_port(.{ .bytes_out = &log_writer.interface });

    var networks = [_]host.CSpawnTask.NetworkConfig{
        .{ .name = "tun0", .backend = .{ .log = cap } },
    };

    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = init_seg },
        .args = &.{ "payload", "udp", "10.0.2.2", "53" },
        .env = &.{},
        .wd = "",
        .mounts = &.{},
        .network = networks[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, io, wo, cspawn_task);
    const task = Task{ .op_name = op_list, .input = input };

    const result = try system.spawn(rw.ro(), task);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, io, alloc, rw.ro(), got);
    try std.testing.expect(cspawn_result.output == .none);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);

    // Egress is logged; nothing is generated inbound.
    var log_buf: [8192]u8 = undefined;
    const log_data = try tmp.dir.readFile(io, "net.log", &log_buf);
    try std.testing.expect(std.mem.indexOf(u8, log_data, "udp 10.0.2.15:") != null);
    try std.testing.expect(std.mem.indexOf(u8, log_data, "-> 10.0.2.2:53") != null);
    try std.testing.expect(std.mem.indexOf(u8, log_data, "-> 10.0.2.15:") == null);
}

test "host.cspawn wires no network unless --net is set" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    {
        var tun = std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/net/tun", .{}) catch return error.SkipZigTest;
        tun.close(std.testing.io);
    }

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const init_seg = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    // No net sink and no requested network: the executor must not attach
    // an interface, so tun0 is absent from the container netns.
    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = init_seg },
        .args = &.{ "payload", "noiface", "tun0" },
        .env = &.{},
        .wd = "",
        .mounts = &.{},
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, io, wo, cspawn_task);
    const task = Task{ .op_name = op_list, .input = input };

    const result = try system.spawn(rw.ro(), task);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, io, alloc, rw.ro(), got);
    try std.testing.expect(cspawn_result.output == .none);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);
}

test "host.cspawn names the tun interface from the task" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    {
        var tun = std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/net/tun", .{}) catch return error.SkipZigTest;
        tun.close(std.testing.io);
    }

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const init_seg = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    const cap = try system.add_port(.{ .internet = {} });
    var networks = [_]host.CSpawnTask.NetworkConfig{
        .{ .name = "net0", .backend = .{ .internet = cap } },
    };

    const cspawn_task = host.CSpawnTask{
        .init = .{ .memfd = init_seg },
        .args = &.{ "payload", "iface", "net0" },
        .env = &.{},
        .wd = "",
        .mounts = &.{},
        .network = networks[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = .log,
    };

    const op_list = try myccanon.SmallString.init("host.cspawn");
    const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, io, wo, cspawn_task);
    const task = Task{ .op_name = op_list, .input = input };

    const result = try system.spawn(rw.ro(), task);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const cspawn_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, io, alloc, rw.ro(), got);
    try std.testing.expect(cspawn_result.output == .none);
    try std.testing.expectEqual(@as(u8, 0), cspawn_result.exit_code);
}

test "host.cspawn loopback needs no port but must be named lo" {
    if (!exec_root.host_enabled) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "payload", .data = payload_binary });
    const init_seg = try importTmpFile(io, alloc, wo, tmp.dir, "payload");

    const runCase = struct {
        fn go(
            sys_: *System,
            ro: stores.RO,
            wo_: stores.WO,
            init: wantfs.Segment,
            name: []const u8,
        ) !sys.Result {
            var networks = [_]host.CSpawnTask.NetworkConfig{
                .{ .name = name, .backend = .loopback },
            };
            const cspawn_task = host.CSpawnTask{
                .init = .{ .memfd = init },
                .args = &.{ "payload", "iface", "lo" },
                .env = &.{},
                .wd = "",
                .mounts = &.{},
                .network = networks[0..],
                .stdin = .closed,
                .stderr = .log,
                .stdout = .log,
            };
            const op_list = try myccanon.SmallString.init("host.cspawn");
            const input = try exec_root.task_marshaller.makeAnyValue(host.CSpawnTask, std.testing.io, wo_, cspawn_task);
            const task = Task{ .op_name = op_list, .input = input };
            const result = try sys_.spawn(ro, task);
            return try result[1].await();
        }
    };

    // "lo" brings loopback up and the payload observes it.
    const ok_res = try runCase.go(&system, rw.ro(), wo, init_seg, "lo");
    const ok_val = switch (ok_res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };
    const ok_result = try exec_root.task_marshaller.unwrapAnyValue(host.CSpawnResult, io, alloc, rw.ro(), ok_val);
    try std.testing.expect(ok_result.output == .none);
    try std.testing.expectEqual(@as(u8, 0), ok_result.exit_code);

    // Any other name is rejected.
    const bad_res = try runCase.go(&system, rw.ro(), wo, init_seg, "eth0");
    try std.testing.expect(bad_res == .err);
}

// The secrets writer is shared by the host executor and the vm executor, and
// is the boundary that keeps a credential key from escaping the staging dir.
const secrets_mod = @import("../secrets.zig");

test "secrets writer rejects traversal, dot, and NUL names" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const bad = [_][]const u8{ "", ".", "..", "a/b", "../x", "x\x00y", "../../escape" };
    for (bad) |name| {
        try std.testing.expectError(error.InvalidSecretName, secrets_mod.writeFile(io, tmp.dir, name, "v"));
    }

    // A normal key lands as a file with its contents.
    try secrets_mod.writeFile(io, tmp.dir, "id_ed25519", "key\n");
    const got = try tmp.dir.readFileAlloc(io, "id_ed25519", alloc, .limited(64));
    defer alloc.free(got);
    try std.testing.expectEqualStrings("key\n", got);
}
