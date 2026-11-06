// Tests for the vm executor. Everything here runs against the real crosvm and
// a real guest: a VM is only as good as the VMM on the host, so there is
// nothing a mock could tell us that the VMM cannot. Tests that need a guest
// take the kernel (and, when the guest must boot to a login, the initrd) from
// the environment, and skip when it is absent.
const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const vm = @import("root.zig");
const stores = @import("stores");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");

const System = sys.System;
const Task = sys.Task;

/// importTmpFile imports `sub_path` within `dir` (a file or a directory) into
/// the store. wantfs.importPath requires an absolute host path, so the
/// sub_path is resolved first.
fn importTmpFile(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, dir: std.Io.Dir, sub_path: []const u8) !wantfs.Segment {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try dir.realPathFile(io, sub_path, &buf);
    return wantfs.importPath(io, alloc, wo, buf[0..n]);
}

/// dirPath resolves `dir` to an absolute host path owned by `alloc`.
fn dirPath(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try dir.realPath(io, &buf);
    return alloc.dupe(u8, buf[0..n]);
}

/// makeTask marshals `vtask` as the sys.Task for vm.amd64.
fn makeTask(io: std.Io, wo: stores.WO, vtask: vm.AMD64Task) !Task {
    return .{
        .op_name = try myccanon.SmallString.init(vm.OP_AMD64),
        .input = try exec_root.task_marshaller.makeAnyValue(vm.AMD64Task, io, wo, vtask),
    };
}

/// crosvmExe is the crosvm the executor resolves: WANT_CROSVM when set,
/// "crosvm" otherwise (looked up on PATH by the spawner).
fn crosvmExe() []const u8 {
    if (std.c.getenv(vm.ENV_CROSVM)) |p| return std.mem.span(p);
    return "crosvm";
}

/// hasCrosvm reports whether a usable crosvm exists at the resolved path,
/// probing with `crosvm version` and discarded stdio so a path that cannot
/// run counts as absent. Tests that need a real VMM skip without one.
fn hasCrosvm(io: std.Io) bool {
    var child = std.process.spawn(io, .{
        .argv = &.{ crosvmExe(), "version" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(io) catch return false;
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// hasKvm reports whether /dev/kvm can be opened. crosvm cannot start a VM
/// without it, and the executor fails with KvmUnavailable before crosvm runs,
/// so tests that actually run the VMM skip without it (a crosvm-only test
/// would otherwise report the host's missing hypervisor as a failure).
fn hasKvm(io: std.Io) bool {
    const f = std.Io.Dir.openFileAbsolute(io, "/dev/kvm", .{ .mode = .read_write }) catch return false;
    f.close(io);
    return true;
}

/// expectFailureCode awaits `job`, which must have failed, and checks the code
/// of the Failure value the exec root marshalled from the returned error.
fn expectFailureCode(io: std.Io, ro: stores.RO, job: *sys.Job, want: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const res = try job.await();
    const val = switch (res) {
        .err => |v| v,
        .ok => return error.UnexpectedOk,
    };
    const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
    const fail = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, io, alloc, ro, val);
    try std.testing.expectEqualStrings(want, fail.code);
}

/// expectExitFailure awaits `job`, which must have failed with a crosvm exit
/// status, and returns that status. A non-zero status is the failure value,
/// never a VmResult.
fn expectExitFailure(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, job: *sys.Job) !u8 {
    const res = try job.await();
    const val = switch (res) {
        .err => |v| v,
        .ok => return error.UnexpectedOk,
    };
    return exec_root.task_marshaller.unwrapAnyValue(u8, io, alloc, ro, val);
}

/// readFlatSegment returns the bytes of the single file a flat Segment holds
/// (the shape importPath produces for a file, e.g. a captured disk image).
fn readFlatSegment(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, seg: wantfs.Segment) ![]u8 {
    var it = try wantfs.Iter.init(io, alloc, ro, seg, wantfs.Iter.PathSpan.unit(""));
    defer it.deinit();
    const first = (try it.next(io)) orelse return error.MissingInfoEntry;
    if (first.value != .info) return error.MissingInfoEntry;
    var out: std.ArrayList(u8) = .empty;
    while (try it.next(io)) |entry| {
        const ext = switch (entry.value) {
            .extent => |ext| ext,
            .info => return error.UnexpectedInfoEntry,
        };
        const at = out.items.len;
        try out.resize(alloc, at + ext.len);
        const got = try ro.get(io, ext.ref, out.items[at..]);
        if (got != ext.len) return error.InvalidLoadSize;
    }
    return out.toOwnedSlice(alloc);
}

/// jobDirPath is the absolute scratch dir of job `fqid`, under state dir `dir`.
fn jobDirPath(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, fqid: sys.FQJobID) ![]u8 {
    const hex = fqid.toString();
    const dir_abs = try dirPath(io, alloc, dir);
    defer alloc.free(dir_abs);
    return std.fmt.allocPrint(alloc, "{s}/job/{s}", .{ dir_abs, hex[0..] });
}

/// liveGroupMembers counts the live (non-zombie) processes in process group
/// `pgid` by scanning /proc, the same check the linux executor's kill test
/// uses.
fn liveGroupMembers(io: std.Io, pgid: i32) !usize {
    var live: usize = 0;
    var proc_dir = try std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true });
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
        _ = it.next(); // comm
        const state = it.next() orelse continue;
        _ = it.next(); // ppid
        const pgrp_str = it.next() orelse continue;
        const pgrp = std.fmt.parseInt(i32, pgrp_str, 10) catch continue;
        if (pgrp != pgid) continue;
        if (state.len == 1 and state[0] == 'Z') continue;
        live += 1;
    }
    return live;
}

/// looksLikeKernelLog reports whether the console log holds a kernel-style
/// line (`[<timestamp>] ...`), the form every Linux guest prints within the
/// first moments of boot. The version banner itself is not reliable: crosvm's
/// serial device comes up just after the kernel's earliest messages, so they
/// never reach the host.
fn looksLikeKernelLog(data: []const u8) bool {
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        if (data[i] != '[') continue;
        var j = i + 1;
        while (j < data.len and (data[j] == ' ' or std.ascii.isDigit(data[j]) or data[j] == '.')) j += 1;
        if (j > i + 1 and j < data.len and data[j] == ']') return true;
    }
    return false;
}

/// waitForPath polls until `path` exists, or gives up. Cleanup runs as the
/// executor's wait returns, so a cancellation test polls rather than races it.
fn waitForGone(io: std.Io, path: []const u8) bool {
    for (0..500) |_| {
        if (std.Io.Dir.accessAbsolute(io, path, .{})) |_| {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
        } else |_| {
            return true;
        }
    }
    return false;
}

/// runCapturing runs `vtask` and returns its VmResult, or null when the guest
/// did not stop cleanly on this host (the failure value is then crosvm's
/// status, and no capture happened). Any other failure is a bug in the
/// executor, and is returned as an error.
fn runCapturing(system: *System, io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, vtask: vm.AMD64Task) !?vm.VmResult {
    const task = try makeTask(io, wo, vtask);
    const spawned = try system.spawnWithLimit(ro, task, .{
        .memory = 256 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 120,
    });
    const res = try spawned[1].await();
    const ok = switch (res) {
        .ok => |ok| ok,
        .err => |val| {
            _ = exec_root.task_marshaller.unwrapAnyValue(u8, io, alloc, ro, val) catch return error.UnexpectedFailure;
            return null;
        },
    };
    return try exec_root.task_marshaller.unwrapAnyValue(vm.VmResult, io, alloc, ro, ok.value);
}

test "vm.amd64 rejects a tree segment as the kernel" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // A directory imports as a tree Segment; the executor only accepts files.
    // It rejects the task before any VMM runs, so this needs no crosvm.
    try tmp.dir.createDirPath(io, "tree");
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/file", .data = "not a kernel" });
    const kernel = try importTmpFile(io, alloc, wo, tmp.dir, "tree");
    defer kernel.deinit(alloc);

    const vtask = vm.AMD64Task{
        .kernel = kernel,
        .kargs = &.{},
        .initrd = null,
        .block = &.{},
        .fs = &.{},
    };
    const task = try makeTask(io, wo, vtask);

    const spawned = try system.spawnWithLimit(rw.ro(), task, .{});
    try expectFailureCode(io, rw.ro(), spawned[1], "NotAFile");
}

test "vm.amd64 rejects task output violations" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "vmlinuz", .data = "kernel-bytes" });
    const kernel = try importTmpFile(io, alloc, wo, tmp.dir, "vmlinuz");

    // The violations are caught before anything is staged or spawned, so
    // these need no crosvm either.
    const out_dev = [_]vm.BlockDev{.{ .read_only = false, .source = .{ .output = 4096 } }};
    const out_share = [_]vm.FSDev{.{ .output = .{ .size = 4096 } }};
    const ro_dev = [_]vm.BlockDev{.{ .read_only = true, .source = .{ .output = 4096 } }};
    const zero_dev = [_]vm.BlockDev{.{ .read_only = false, .source = .{ .output = 0 } }};
    const zero_share = [_]vm.FSDev{.{ .output = .{ .size = 0 } }};

    const Case = struct { task: vm.AMD64Task, want: []const u8 };
    const cases = [_]Case{
        // One output per task: a block output and a share output together.
        .{ .task = .{ .kernel = kernel, .kargs = &.{}, .initrd = null, .block = out_dev[0..], .fs = out_share[0..] }, .want = "TooManyOutputs" },
        // An output device is writable whatever the task says.
        .{ .task = .{ .kernel = kernel, .kargs = &.{}, .initrd = null, .block = ro_dev[0..], .fs = &.{} }, .want = "OutputNotWritable" },
        // A zero-sized output is a task bug.
        .{ .task = .{ .kernel = kernel, .kargs = &.{}, .initrd = null, .block = zero_dev[0..], .fs = &.{} }, .want = "InvalidOutputSize" },
        .{ .task = .{ .kernel = kernel, .kargs = &.{}, .initrd = null, .block = &.{}, .fs = zero_share[0..] }, .want = "InvalidOutputSize" },
    };

    for (cases) |case| {
        const task = try makeTask(io, wo, case.task);
        const spawned = try system.spawnWithLimit(rw.ro(), task, .{});
        try expectFailureCode(io, rw.ro(), spawned[1], case.want);
    }
}

test "vm.amd64 reports a missing crosvm as an application error" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "vmlinuz", .data = "kernel-bytes" });
    const kernel = try importTmpFile(io, alloc, wo, tmp.dir, "vmlinuz");

    // An explicit path that does not exist: the failure is the host's, so it
    // is an application error (CrosvmNotFound) and is never cached. The
    // executor reports it before forking; the spawner forks first and does
    // not reap a child that failed its exec.
    exec_root.Executor.concrete(system.execs).vm.crosvm_path = "/nonexistent/crosvm";

    const vtask = vm.AMD64Task{
        .kernel = kernel,
        .kargs = &.{},
        .initrd = null,
        .block = &.{},
        .fs = &.{},
    };
    const task = try makeTask(io, wo, vtask);
    const spawned = try system.spawnWithLimit(rw.ro(), task, .{});
    try expectFailureCode(io, rw.ro(), spawned[1], "CrosvmNotFound");

    // The same for a bare name that resolves nowhere on PATH.
    exec_root.Executor.concrete(system.execs).vm.crosvm_path = "want-test-no-such-crosvm";
    const unresolved = try system.spawnWithLimit(rw.ro(), task, .{});
    try expectFailureCode(io, rw.ro(), unresolved[1], "CrosvmNotFound");
}

test "vm.amd64 runs the resolved crosvm and surfaces its diagnostics" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // Needs a real crosvm and a KVM host: WANT_CROSVM, or "crosvm" on PATH.
    if (!hasCrosvm(io) or !hasKvm(io)) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // A file that is not a kernel: crosvm must refuse to boot it. The
    // executor's resolution (crosvm_path stays null, so WANT_CROSVM, then
    // PATH) is what this test exercises; the status is crosvm's.
    try tmp.dir.writeFile(io, .{ .sub_path = "not-a-kernel", .data = "not a kernel\n" });
    const kernel = try importTmpFile(io, alloc, wo, tmp.dir, "not-a-kernel");

    const vtask = vm.AMD64Task{
        .kernel = kernel,
        .kargs = &.{},
        .initrd = null,
        .block = &.{},
        .fs = &.{},
    };
    const task = try makeTask(io, wo, vtask);

    const spawned = try system.spawnWithLimit(rw.ro(), task, .{
        .memory = 256 << 20,
        .cpu = sys.cpu_per_core,
    });
    // crosvm cannot build the VM over this kernel: the VMM failed, so the job
    // fails with crosvm's status as the failure value instead of a result.
    const code = try expectExitFailure(io, alloc, rw.ro(), spawned[1]);
    try std.testing.expect(code != 0);

    // crosvm's own diagnostics reached the job's vmm log...
    const job_abs = try jobDirPath(io, alloc, tmp.dir, spawned[0]);
    var buf: [4096]u8 = undefined;
    const stderr_path = try std.fs.path.join(alloc, &.{ job_abs, "log/vmm" });
    const stderr = std.Io.Dir.cwd().readFile(io, stderr_path, &buf) catch "";
    try std.testing.expect(stderr.len > 0);

    // ...and the staged kernel is cleaned up even though the run failed.
    const kernel_path = try std.fs.path.join(alloc, &.{ job_abs, "kernel" });
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, kernel_path, .{}));
}

test "vm.amd64 boots a real guest, stages its shares, and dies when cancelled" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // Opt-in: a KVM host with a bootable kernel and initrd set in the
    // environment, and a real crosvm to run (WANT_CROSVM, or "crosvm" on
    // PATH --- e.g. the artifact `want build build/crosvm` produces).
    const kernel_env = std.c.getenv("WANT_VM_TEST_KERNEL") orelse return error.SkipZigTest;
    const initrd_env = std.c.getenv("WANT_VM_TEST_INITRD") orelse return error.SkipZigTest;
    if (!hasCrosvm(io) or !hasKvm(io)) return error.SkipZigTest;
    const kernel_path = std.mem.span(kernel_env);
    const initrd_path = std.mem.span(initrd_env);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // crosvm_path stays null: the executor resolves WANT_CROSVM, then PATH.
    const kernel = try wantfs.importPath(io, alloc, wo, kernel_path);
    const initrd = try wantfs.importPath(io, alloc, wo, initrd_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "root.img", .data = "disk-bytes" });
    const disk = try importTmpFile(io, alloc, wo, tmp.dir, "root.img");
    try tmp.dir.createDirPath(io, "share-tree");
    try tmp.dir.writeFile(io, .{ .sub_path = "share-tree/seed.txt", .data = "seed-bytes" });
    const tree = try importTmpFile(io, alloc, wo, tmp.dir, "share-tree");

    const blocks = [_]vm.BlockDev{
        .{ .read_only = false, .source = .{ .raw = disk } },
    };
    const shares = [_]vm.FSDev{
        .{ .snapshot = tree },
        .{ .output = .{ .size = 1 << 20 } },
    };
    const vtask = vm.AMD64Task{
        .kernel = kernel,
        .kargs = &.{},
        .initrd = initrd,
        .block = blocks[0..],
        .fs = shares[0..],
    };
    const task = try makeTask(io, wo, vtask);

    // A ceiling bounds the guest's RAM and vCPUs; timeout is the safety
    // net in case the guest never prints (then the job is cancelled anyway).
    const spawned = try system.spawnWithLimit(rw.ro(), task, .{
        .memory = 512 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 120,
    });
    const job = spawned[1];

    // Poll the job's console log for the guest's kernel output. Reaching it
    // proves crosvm accepted the whole device list (kernel, initrd, the block
    // device, and both shares) and booted the guest. The serial console is the
    // kernel's only console: the guest process's stdout/stderr go to the
    // vhost-user-console ports (log/stdout and log/stderr), and crosvm's own
    // logs go to log/vmm.
    const job_abs = try jobDirPath(io, alloc, tmp.dir, spawned[0]);
    const stdout_path = try std.fs.path.join(alloc, &.{ job_abs, "log/console" });
    var booted = false;
    for (0..600) |_| {
        var buf: [1 << 18]u8 = undefined;
        if (std.Io.Dir.cwd().readFile(io, stdout_path, &buf)) |data| {
            if (looksLikeKernelLog(data)) {
                booted = true;
                break;
            }
        } else |_| {}
        _ = std.Io.sleep(io, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
    }

    // While the guest is up, the job's scratch dir holds exactly what the task
    // staged: the read-write disk copy, the snapshot share with its write bits
    // cleared, and the output share, still empty.
    var job_dir = try std.Io.Dir.openDirAbsolute(io, job_abs, .{ .iterate = true });
    defer job_dir.close(io);
    const disk_stat = try job_dir.statFile(io, "blk-0", .{});
    try std.testing.expectEqual(@as(u64, "disk-bytes".len), disk_stat.size);
    var share_dir = try job_dir.openDir(io, "fs-0", .{});
    defer share_dir.close(io);
    const seed_stat = try share_dir.statFile(io, "seed.txt", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0), seed_stat.permissions.toMode() & 0o222);
    var out_dir = try job_dir.openDir(io, "fs-1", .{ .iterate = true });
    defer out_dir.close(io);
    var out_it = out_dir.iterate();
    try std.testing.expect((try out_it.next(io)) == null);
    try std.testing.expect(booted);

    // Cancel the job: the executor's process-group kill must take the VMM (and
    // its jailed device processes) with it.
    const pgid = job.kill_pgid.load(.seq_cst);
    try std.testing.expect(pgid != 0);
    job.cancel();
    try std.testing.expectError(error.Canceled, job.await());
    var gone = false;
    for (0..500) |_| {
        if (try liveGroupMembers(io, pgid) == 0) {
            gone = true;
            break;
        }
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(gone);

    // crosvm's logs went to the job's vmm log, and every staged entry is
    // removed when the task ends.
    var log_buf: [4096]u8 = undefined;
    const stderr_path = try std.fs.path.join(alloc, &.{ job_abs, "log/vmm" });
    const stderr = std.Io.Dir.cwd().readFile(io, stderr_path, &log_buf) catch "";
    try std.testing.expect(stderr.len > 0);
    for ([_][]const u8{ "kernel", "initrd", "blk-0", "fs-0", "fs-1" }) |name| {
        const path = try std.fs.path.join(alloc, &.{ job_abs, name });
        try std.testing.expect(waitForGone(io, path));
    }
}

test "vm.amd64 routes guest stdout and stderr to separate log streams" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // Opt-in: a KVM host with a bootable kernel and an initramfs whose /init
    // writes "stdout-line" to the virtio-console port named "stdout" and
    // "stderr-line" to the port named "stderr", then powers off.
    const kernel_env = std.c.getenv("WANT_VM_TEST_KERNEL") orelse return error.SkipZigTest;
    const initrd_env = std.c.getenv("WANT_VM_TEST_CONSOLE_INITRD") orelse return error.SkipZigTest;
    if (!hasCrosvm(io) or !hasKvm(io)) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const kernel = try wantfs.importPath(io, alloc, wo, std.mem.span(kernel_env));
    const initrd = try wantfs.importPath(io, alloc, wo, std.mem.span(initrd_env));
    const vtask = vm.AMD64Task{
        .kernel = kernel,
        .kargs = &.{},
        .initrd = initrd,
        .block = &.{},
        .fs = &.{},
    };
    const spawned = try system.spawnWithLimit(rw.ro(), try makeTask(io, wo, vtask), .{
        .memory = 512 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 120,
    });
    const job = spawned[1];
    const res = try job.await();
    switch (res) {
        .ok => {},
        .err => return error.UnexpectedFailure,
    }

    const job_abs = try jobDirPath(io, alloc, tmp.dir, spawned[0]);
    var out_buf: [4096]u8 = undefined;
    const stdout_path = try std.fs.path.join(alloc, &.{ job_abs, "log/stdout" });
    const stdout = std.Io.Dir.cwd().readFile(io, stdout_path, &out_buf) catch "";
    var err_buf: [4096]u8 = undefined;
    const stderr_path = try std.fs.path.join(alloc, &.{ job_abs, "log/stderr" });
    const stderr = std.Io.Dir.cwd().readFile(io, stderr_path, &err_buf) catch "";
    try std.testing.expect(std.mem.indexOf(u8, stdout, "stdout-line") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr, "stderr-line") != null);
}

test "vm.amd64 captures its output on a clean stop" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // A real kernel from the environment, with an initrd that is not an
    // initramfs: the guest panics and crosvm stops the VM on its own. A clean
    // stop is what makes the executor capture the output. A host whose kernel
    // or crosvm reports that panic as a failure instead has no capture to
    // observe, and the test skips.
    const kernel_env = std.c.getenv("WANT_VM_TEST_KERNEL") orelse return error.SkipZigTest;
    if (!hasCrosvm(io) or !hasKvm(io)) return error.SkipZigTest;
    const kernel_path = std.mem.span(kernel_env);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const kernel = try wantfs.importPath(io, alloc, wo, kernel_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "not-an-initramfs", .data = "not an initramfs\n" });
    const initrd = try importTmpFile(io, alloc, wo, tmp.dir, "not-an-initramfs");

    // An output disk comes back as a flat Segment of the declared size: the
    // guest never wrote to it, so it is all holes (zeros).
    {
        const blocks = [_]vm.BlockDev{
            .{ .read_only = false, .source = .{ .output = 4096 } },
        };
        const vtask = vm.AMD64Task{
            .kernel = kernel,
            .kargs = &.{},
            .initrd = initrd,
            .block = blocks[0..],
            .fs = &.{},
        };
        const vres = try runCapturing(&system, io, alloc, rw.ro(), wo, vtask) orelse return error.SkipZigTest;
        const disk = switch (vres.output) {
            .block => |seg| seg,
            else => return error.WrongOutputKind,
        };
        const bytes = try readFlatSegment(io, alloc, rw.ro(), disk);
        try std.testing.expectEqual(@as(usize, 4096), bytes.len);
        for (bytes) |b| try std.testing.expectEqual(@as(u8, 0), b);
    }

    // An output share comes back as a tree Segment, empty: the guest never
    // mounted it.
    {
        try tmp.dir.createDirPath(io, "share-tree");
        try tmp.dir.writeFile(io, .{ .sub_path = "share-tree/seed.txt", .data = "seed-bytes" });
        const tree = try importTmpFile(io, alloc, wo, tmp.dir, "share-tree");
        const shares = [_]vm.FSDev{
            .{ .snapshot = tree },
            .{ .output = .{ .size = 1 << 20 } },
        };
        const vtask = vm.AMD64Task{
            .kernel = kernel,
            .kargs = &.{},
            .initrd = initrd,
            .block = &.{},
            .fs = shares[0..],
        };
        const vres = try runCapturing(&system, io, alloc, rw.ro(), wo, vtask) orelse return error.SkipZigTest;
        const share = switch (vres.output) {
            .virtiofs => |seg| seg,
            else => return error.WrongOutputKind,
        };
        var mat = std.testing.tmpDir(.{ .iterate = true });
        defer mat.cleanup();
        try wantfs.materialize(io, alloc, rw.ro(), share, mat.dir);
        var it = mat.dir.iterate();
        try std.testing.expect((try it.next(io)) == null);
    }
}

test "vm.amd64 cache shares make a task non-hermetic" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "vmlinuz", .data = "kernel-bytes" });
    const kernel = try importTmpFile(io, alloc, wo, tmp.dir, "vmlinuz");

    // A cache volume persists across runs, so a task that mounts one depends
    // on external state and must never be cached. A drive is fresh per run, so
    // it leaves the task hermetic.
    const plain = vm.AMD64Task{ .kernel = kernel, .kargs = &.{}, .initrd = null, .block = &.{}, .fs = &.{} };
    const with_drive = vm.AMD64Task{ .kernel = kernel, .kargs = &.{}, .initrd = null, .block = &.{}, .fs = &.{.{ .drive = 1 << 20 }} };
    const with_cache = vm.AMD64Task{ .kernel = kernel, .kargs = &.{}, .initrd = null, .block = &.{}, .fs = &.{.{ .cache = "want-test-cache" }} };

    try std.testing.expect(!vm.taskUsesCache(io, alloc, rw.ro(), try makeTask(io, wo, plain)));
    try std.testing.expect(!vm.taskUsesCache(io, alloc, rw.ro(), try makeTask(io, wo, with_drive)));
    try std.testing.expect(vm.taskUsesCache(io, alloc, rw.ro(), try makeTask(io, wo, with_cache)));
}

test "vm.amd64 drive and cache shares are not outputs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    try tmp.dir.writeFile(io, .{ .sub_path = "vmlinuz", .data = "kernel-bytes" });
    const kernel = try importTmpFile(io, alloc, wo, tmp.dir, "vmlinuz");

    // The binary resolves nowhere, so a task that gets past selectOutput
    // fails with CrosvmNotFound rather than TooManyOutputs. A drive and a
    // cache alongside one output are allowed; a drive and a cache with no
    // output are an output-less run.
    exec_root.Executor.concrete(system.execs).vm.crosvm_path = "/nonexistent/crosvm";

    const with_output = [_]vm.FSDev{
        .{ .drive = 1 << 20 },
        .{ .cache = "want-test-cache" },
        .{ .output = .{ .size = 1 << 20 } },
    };
    const no_output = [_]vm.FSDev{
        .{ .drive = 1 << 20 },
        .{ .cache = "want-test-cache" },
    };

    const Case = struct { fs: []const vm.FSDev };
    const cases = [_]Case{ .{ .fs = with_output[0..] }, .{ .fs = no_output[0..] } };
    for (cases) |case| {
        const vtask = vm.AMD64Task{ .kernel = kernel, .kargs = &.{}, .initrd = null, .block = &.{}, .fs = case.fs };
        const spawned = try system.spawnWithLimit(rw.ro(), try makeTask(io, wo, vtask), .{});
        try expectFailureCode(io, rw.ro(), spawned[1], "CrosvmNotFound");
    }
}

test "vm.amd64 shares a persistent cache and removes drive scratch" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const kernel_env = std.c.getenv("WANT_VM_TEST_KERNEL") orelse return error.SkipZigTest;
    if (!hasCrosvm(io) or !hasKvm(io)) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const kernel = try wantfs.importPath(io, alloc, wo, std.mem.span(kernel_env));
    // A non-initramfs initrd makes the guest stop promptly; the run's status
    // does not matter here, only the executor's staging and cleanup.
    try tmp.dir.writeFile(io, .{ .sub_path = "not-an-initramfs", .data = "not an initramfs\n" });
    const initrd = try importTmpFile(io, alloc, wo, tmp.dir, "not-an-initramfs");

    // Pre-create the cache volume with a stamp: the executor must share the
    // existing directory and leave it (and the stamp) in place afterwards.
    const cache_name = "want-vm-test-cache";
    const cache_rel = "exec/vm/cache/v1/" ++ cache_name;
    try tmp.dir.createDirPath(io, cache_rel);
    try tmp.dir.writeFile(io, .{ .sub_path = cache_rel ++ "/stamp", .data = "kept" });

    const shares = [_]vm.FSDev{
        .{ .cache = cache_name },
        .{ .drive = 1 << 20 },
    };
    const vtask = vm.AMD64Task{
        .kernel = kernel,
        .kargs = &.{},
        .initrd = initrd,
        .block = &.{},
        .fs = shares[0..],
    };
    const spawned = try system.spawnWithLimit(rw.ro(), try makeTask(io, wo, vtask), .{
        .memory = 256 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 120,
    });
    // The guest cannot boot to a root, so the run is expected to fail with a
    // crosvm status; the cleanup defer runs either way.
    _ = spawned[1].await() catch {};

    const job_abs = try jobDirPath(io, alloc, tmp.dir, spawned[0]);
    const drive_path = try std.fs.path.join(alloc, &.{ job_abs, "fs-1" });
    try std.testing.expect(waitForGone(io, drive_path));

    var cache_dir = try tmp.dir.openDir(io, cache_rel, .{});
    defer cache_dir.close(io);
    var stamp_buf: [16]u8 = undefined;
    const stamp = try cache_dir.readFile(io, "stamp", &stamp_buf);
    try std.testing.expectEqualStrings("kept", stamp);
}

test "vm.amd64 attaches a vhost-user-net interface and boots" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // A KVM host with a bootable kernel and a net-enabled crosvm
    // (WANT_CROSVM=/path/to/crosvm built with the `net` feature).
    const kernel_env = std.c.getenv("WANT_VM_TEST_KERNEL") orelse return error.SkipZigTest;
    if (!hasCrosvm(io) or !hasKvm(io)) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const kernel = try wantfs.importPath(io, alloc, wo, std.mem.span(kernel_env));
    // A non-initramfs initrd makes the guest stop promptly after the kernel
    // probes the virtio-net device; the backend's negotiation happens during
    // device setup, before the guest runs, which is what this exercises.
    try tmp.dir.writeFile(io, .{ .sub_path = "not-an-initramfs", .data = "not an initramfs\n" });
    const initrd = try importTmpFile(io, alloc, wo, tmp.dir, "not-an-initramfs");

    // A private interface needs no capability: it exercises the backend's
    // listener, negotiation, and vring setup without granting the network.
    const net = [_]vm.NetworkConfig{.{ .name = "eth0", .backend = .{ .private = {} } }};
    const vtask = vm.AMD64Task{
        .kernel = kernel,
        .kargs = &.{},
        .initrd = initrd,
        .block = &.{},
        .fs = &.{},
        .network = net[0..],
    };
    const spawned = try system.spawnWithLimit(rw.ro(), try makeTask(io, wo, vtask), .{
        .memory = 512 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 120,
    });
    const job = spawned[1];

    // crosvm connects to the backend while creating the device, before the
    // guest boots, and its frontend is synchronous through feature
    // negotiation. A guest that reaches its kernel log therefore proves the
    // backend accepted the connection and answered the early protocol.
    const job_abs = try jobDirPath(io, alloc, tmp.dir, spawned[0]);
    const stdout_path = try std.fs.path.join(alloc, &.{ job_abs, "log/console" });
    var booted = false;
    for (0..600) |_| {
        var buf: [1 << 18]u8 = undefined;
        if (std.Io.Dir.cwd().readFile(io, stdout_path, &buf)) |data| {
            if (looksLikeKernelLog(data)) {
                booted = true;
                break;
            }
        } else |_| {}
        _ = std.Io.sleep(io, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
    }
    if (!booted) {
        var lb: [1 << 16]u8 = undefined;
        const ep = try std.fs.path.join(alloc, &.{ job_abs, "log/vmm" });
        const e = std.Io.Dir.cwd().readFile(io, ep, &lb) catch "";
        std.debug.print("crosvm stderr:\n{s}\n", .{e});
        const op = try std.fs.path.join(alloc, &.{ job_abs, "log/console" });
        var ob: [1 << 16]u8 = undefined;
        const o = std.Io.Dir.cwd().readFile(io, op, &ob) catch "";
        std.debug.print("crosvm stdout:\n{s}\n", .{o});
    }
    try std.testing.expect(booted);

    job.cancel();
    try std.testing.expectError(error.Canceled, job.await());
}
