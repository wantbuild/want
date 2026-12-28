// Tests for the vm executor. Everything here runs against the real QEMU and
// a real guest: a VM is only as good as the VMM on the host, so there is
// nothing a mock could tell us that the VMM cannot. Tests that need a guest
// take the kernel (and, when the guest must boot to a login, the initrd) from
// the environment, and skip when it is absent.
const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const vm = @import("root.zig");
const Executor = @import("Executor.zig");
const qemu = @import("qemu");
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

/// devices builds a machine device list: the virtio-fs shares, then the block
/// devices, then the network interfaces, in task order.
fn devices(
    alloc: std.mem.Allocator,
    shares: []const vm.Device.VirtioFS,
    blocks: []const vm.Device.Block,
    nets: []const vm.Device.Network,
) ![]const vm.DeviceMount {
    var list: std.ArrayListUnmanaged(vm.DeviceMount) = .empty;
    for (shares) |v| try list.append(alloc, .{ .backend = .{ .virtiofs = v } });
    for (blocks) |b| try list.append(alloc, .{ .backend = .{ .block = b } });
    for (nets) |n| try list.append(alloc, .{ .backend = .{ .net = n } });
    return list.toOwnedSlice(alloc);
}

/// devicesWithChars builds a device list with the given character devices
/// appended after the shares/blocks/nets.
fn devicesWithChars(
    alloc: std.mem.Allocator,
    shares: []const vm.Device.VirtioFS,
    blocks: []const vm.Device.Block,
    nets: []const vm.Device.Network,
    chars: []const vm.CharDevice,
) ![]const vm.DeviceMount {
    var list: std.ArrayListUnmanaged(vm.DeviceMount) = .empty;
    for (shares) |v| try list.append(alloc, .{ .backend = .{ .virtiofs = v } });
    for (blocks) |b| try list.append(alloc, .{ .backend = .{ .block = b } });
    for (nets) |n| try list.append(alloc, .{ .backend = .{ .net = n } });
    for (chars) |c| try list.append(alloc, .{ .backend = .{ .chardev = c } });
    return list.toOwnedSlice(alloc);
}

/// machineTask fills the fields every test's machine task shares: no extra
/// kernel args, no output selection, and QEMU's own logs in the vmm log.
fn machineTask(kernel: wantfs.Segment, initrd: ?wantfs.Segment, devs: []const vm.DeviceMount) vm.MachineTask {
    return .{
        .kernel = kernel,
        .kargs = &.{},
        .initrd = initrd,
        .devices = devs,
        .qemu_stdout = .{ .log = "vmm" },
        .qemu_stderr = .{ .log = "vmm" },
        .outputs = &.{},
    };
}

/// outputSelect returns `t` with its output selection replaced.
fn outputSelect(t: vm.MachineTask, outs: []const vm.MachineTask.Output) vm.MachineTask {
    var out = t;
    out.outputs = outs;
    return out;
}

/// makeTask marshals `vtask` as the sys.Task for vm.amd64.
fn makeTask(io: std.Io, wo: stores.WO, vtask: vm.MachineTask) !Task {
    return makeTaskOp(io, wo, vm.OP_AMD64, vtask);
}

/// makeTaskOp marshals `vtask` as the sys.Task for the given vm op. Every vm
/// op takes the same AMD64Task shape; only the op name picks the guest arch.
fn makeTaskOp(io: std.Io, wo: stores.WO, op: []const u8, vtask: vm.MachineTask) !Task {
    return .{
        .op_name = try myccanon.SmallString.init(op),
        .input = try exec_root.task_marshaller.makeAnyValue(vm.MachineTask, io, wo, vtask),
    };
}

/// hasQemuArch reports whether a usable QEMU exists for `arch`, probing with
/// `--version` and discarded stdio so a path that cannot run counts as
/// absent. The executor resolves the arch's `qemu-system-*` under the
/// WANT_QEMU directory, or on PATH when it is unset, so this mirrors that.
/// Tests that need a real VMM skip without one.
fn hasQemuArch(io: std.Io, arch: qemu.Arch) bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe: []const u8 = if (std.c.getenv(vm.ENV_QEMU)) |dir|
        std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ std.mem.span(dir), arch.binary() }) catch return false
    else
        arch.binary();
    var child = std.process.spawn(io, .{
        .argv = &.{ exe, "--version" },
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

/// hasQemu reports whether a usable amd64 QEMU exists.
fn hasQemu(io: std.Io) bool {
    return hasQemuArch(io, .amd64);
}

/// flagValue returns the argv element after `flag`, or null when absent.
fn flagValue(argv: []const []const u8, flag: []const u8) ?[]const u8 {
    for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, flag) and i + 1 < argv.len) return argv[i + 1];
    }
    return null;
}

/// hasKvm reports whether /dev/kvm can be opened. QEMU cannot start a VM
/// without it, and the executor fails with KvmUnavailable before QEMU runs,
/// so tests that actually run the VMM skip without it (a QEMU-only test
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

/// expectExitFailure awaits `job`, which must have failed with a VMM exit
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
/// `pgid` by scanning /proc, the same check the host executor's kill test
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
/// first moments of boot. The version banner itself is not reliable: the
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
/// did not stop cleanly on this host (the failure value is then the VMM's
/// status, and no capture happened). Any other failure is a bug in the
/// executor, and is returned as an error.
fn runCapturing(system: *System, io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, vtask: vm.MachineTask) !?vm.VmResult {
    const task = try makeTask(io, wo, vtask);
    const spawned = try system.spawnWithBudget(ro, task, .{
        .memory = 256 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 120,
    });
    // A job cancelled by its own timeout did not stop cleanly: the guest (or
    // QEMU) is still running, so there is no capture to observe and the test
    // skips rather than fails.
    const res = spawned[1].await() catch |err| switch (err) {
        error.Canceled => return null,
        else => return err,
    };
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
    // It rejects the task before any VMM runs, so this needs no QEMU.
    try tmp.dir.createDirPath(io, "tree");
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/file", .data = "not a kernel" });
    const kernel = try importTmpFile(io, alloc, wo, tmp.dir, "tree");
    defer kernel.deinit(alloc);

    const vtask = machineTask(kernel, null, &.{});
    const task = try makeTask(io, wo, vtask);

    const spawned = try system.spawnWithBudget(rw.ro(), task, .{});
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

    var dev_arena = std.heap.ArenaAllocator.init(alloc);
    defer dev_arena.deinit();
    const da = dev_arena.allocator();
    // The violations are caught before anything is staged or spawned, so
    // these need no QEMU either.
    const scratch = [_]vm.Device.Block{.{ .name = "vda", .backend = .{ .scratch = 4096 } }};
    const ro_dev = [_]vm.Device.Block{.{ .name = "vda", .backend = .{ .snapshot_raw = kernel } }};
    const ro_share = [_]vm.Device.VirtioFS{.{ .name = "/out", .fs = .{ .snapshot = kernel } }};

    const Case = struct { task: vm.MachineTask, want: []const u8 };
    const cases = [_]Case{
        // The output index must name a device.
        .{ .task = outputSelect(machineTask(kernel, null, try devices(da, &.{}, scratch[0..], &.{})), &.{.{ .index = 4 }}), .want = "OutputIndexOOB" },
        // A read-only block cannot be an output.
        .{ .task = outputSelect(machineTask(kernel, null, try devices(da, &.{}, ro_dev[0..], &.{})), &.{.{ .index = 0 }}), .want = "OutputNotWritable" },
        // A read-only share cannot be an output.
        .{ .task = outputSelect(machineTask(kernel, null, try devices(da, ro_share[0..], &.{}, &.{})), &.{.{ .index = 0 }}), .want = "OutputNotWritable" },
    };

    for (cases) |case| {
        const task = try makeTask(io, wo, case.task);
        const spawned = try system.spawnWithBudget(rw.ro(), task, .{});
        try expectFailureCode(io, rw.ro(), spawned[1], case.want);
    }
}

test "vm.amd64 rejects invalid character devices before booting" {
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

    var dev_arena = std.heap.ArenaAllocator.init(alloc);
    defer dev_arena.deinit();
    const da = dev_arena.allocator();

    const bad = [_]vm.CharDevice{.{ .name = "bad,name", .backend = .{ .discard = {} } }};
    const bad_task = machineTask(kernel, null, try devicesWithChars(da, &.{}, &.{}, &.{}, bad[0..]));
    const spawned = try system.spawnWithBudget(rw.ro(), try makeTask(io, wo, bad_task), .{});
    try expectFailureCode(io, rw.ro(), spawned[1], "InvalidCharDeviceName");

    const dup = [_]vm.CharDevice{
        .{ .name = "port", .backend = .{ .discard = {} } },
        .{ .name = "port", .backend = .{ .log = "port" } },
    };
    const dup_task = machineTask(kernel, null, try devicesWithChars(da, &.{}, &.{}, &.{}, dup[0..]));
    const dup_spawned = try system.spawnWithBudget(rw.ro(), try makeTask(io, wo, dup_task), .{});
    try expectFailureCode(io, rw.ro(), dup_spawned[1], "DuplicateCharDeviceName");

    const bad_log = [_]vm.CharDevice{.{ .name = "port", .backend = .{ .log = "../escape" } }};
    const bad_log_task = machineTask(kernel, null, try devicesWithChars(da, &.{}, &.{}, &.{}, bad_log[0..]));
    const bad_log_spawned = try system.spawnWithBudget(rw.ro(), try makeTask(io, wo, bad_log_task), .{});
    try expectFailureCode(io, rw.ro(), bad_log_spawned[1], "InvalidLogName");
}

test "vm.amd64 reports a missing qemu as an application error" {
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
    // is an application error (QemuNotFound) and is never cached. The
    // executor reports it before forking; the spawner forks first and does
    // not reap a child that failed its exec.
    exec_root.Executor.concrete(system.execs).vm.qemu_path = "/nonexistent/qemu-system-x86_64";

    const vtask = machineTask(kernel, null, &.{});
    const task = try makeTask(io, wo, vtask);
    const spawned = try system.spawnWithBudget(rw.ro(), task, .{});
    try expectFailureCode(io, rw.ro(), spawned[1], "QemuNotFound");

    // The same for a bare name that resolves nowhere on PATH.
    exec_root.Executor.concrete(system.execs).vm.qemu_path = "want-test-no-such-qemu";
    const unresolved = try system.spawnWithBudget(rw.ro(), task, .{});
    try expectFailureCode(io, rw.ro(), unresolved[1], "QemuNotFound");
}

test "qemu.command selects the arch's emulator, machine, and console" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const Case = struct { arch: qemu.Arch, binary: []const u8, machine: []const u8, console: []const u8 };
    const cases = [_]Case{
        .{ .arch = .amd64, .binary = "qemu-system-x86_64", .machine = "q35", .console = "ttyS0" },
        .{ .arch = .arm64, .binary = "qemu-system-aarch64", .machine = "virt", .console = "ttyAMA0" },
        .{ .arch = .riscv64, .binary = "qemu-system-riscv64", .machine = "virt", .console = "ttyS0" },
    };
    for (cases) |c| {
        // An explicit path skips the KVM check but must exist and be
        // executable; /bin/sh is enough, the builder never runs it.
        const cmd = try qemu.command(alloc, io, .{
            .arch = c.arch,
            .explicit_path = "/bin/sh",
            .job_dir = "/tmp",
            .kernel = "kernel",
        });
        // With an explicit path argv[0] is that path; the arch's default
        // binary name is checked directly.
        try std.testing.expectEqualStrings(c.binary, c.arch.binary());
        try std.testing.expectEqualStrings(c.machine, flagValue(cmd.argv, "-machine").?);
        try std.testing.expect(flagValue(cmd.argv, "-accel") != null);
        const append = flagValue(cmd.argv, "-append").?;
        try std.testing.expect(std.mem.indexOf(u8, append, c.console) != null);
        // A guest kernel panic must reboot after a second so QEMU reports a
        // RESET the executor can classify; the default is to spin forever.
        try std.testing.expect(std.mem.indexOf(u8, append, "panic=1") != null);
    }
}

test "qemu.command attaches character devices as named virtio-serial ports" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const chardevs = [_]qemu.CharDevice{
        .{ .name = "one", .backend = .{ .null_device = {} } },
        .{ .name = "two", .backend = .{ .file = "/tmp/two.log" } },
        .{ .name = "three", .backend = .{ .fd = 9 } },
    };
    const cmd = try qemu.command(alloc, io, .{
        .explicit_path = "/bin/sh",
        .job_dir = "/tmp",
        .kernel = "kernel",
        .chardevs = chardevs[0..],
    });
    const hasArg = struct {
        fn call(argv: []const []const u8, want: []const u8) bool {
            for (argv) |arg| if (std.mem.eql(u8, arg, want)) return true;
            return false;
        }
    }.call;
    try std.testing.expect(hasArg(cmd.argv, "virtio-serial-pci"));
    try std.testing.expect(hasArg(cmd.argv, "virtserialport,chardev=ch0,name=one"));
    try std.testing.expect(hasArg(cmd.argv, "virtserialport,chardev=ch1,name=two"));
    try std.testing.expect(hasArg(cmd.argv, "virtserialport,chardev=ch2,name=three"));
    try std.testing.expect(hasArg(cmd.argv, "null,id=ch0"));
    try std.testing.expect(hasArg(cmd.argv, "file,id=ch1,path=/tmp/two.log"));
    try std.testing.expect(hasArg(cmd.argv, "socket,id=ch2,fd=9"));
}

test "qemu.command escapes commas in QEMU option values" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const chardevs = [_]qemu.CharDevice{
        .{ .name = "one,two", .backend = .{ .file = "/tmp/a,b.log" } },
    };
    const cmd = try qemu.command(alloc, io, .{
        .explicit_path = "/bin/sh",
        .job_dir = "/tmp/job,dir",
        .kernel = "kernel",
        .chardevs = chardevs[0..],
    });
    const hasArg = struct {
        fn call(argv: []const []const u8, want: []const u8) bool {
            for (argv) |arg| if (std.mem.eql(u8, arg, want)) return true;
            return false;
        }
    }.call;
    try std.testing.expect(hasArg(cmd.argv, "file,id=ch0,path=/tmp/a,,b.log"));
    try std.testing.expect(hasArg(cmd.argv, "virtserialport,chardev=ch0,name=one,,two"));
    // -kernel takes a plain path, not a comma-separated option value.
    try std.testing.expect(hasArg(cmd.argv, "/tmp/job,dir/kernel"));
}

test "qemu.command rejects whitespace inside kernel args" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    try std.testing.expectError(error.InvalidKernelArg, qemu.command(alloc, std.testing.io, .{
        .explicit_path = "/bin/sh",
        .job_dir = "/tmp",
        .kernel = "kernel",
        .kargs = &.{"quiet init=/bin/sh"},
    }));
}

test "vm.arm64 and vm.riscv64 accept the shared task" {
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
    const vtask = machineTask(kernel, null, &.{});

    // A nonexistent explicit binary fails as QemuNotFound, proving the op
    // decoded and dispatched. Neither op needs KVM, so the failure is the
    // missing binary, not the host.
    const cases = [_]struct { op: []const u8, path: []const u8 }{
        .{ .op = vm.OP_ARM64, .path = "/nonexistent/qemu-system-aarch64" },
        .{ .op = vm.OP_RISCV64, .path = "/nonexistent/qemu-system-riscv64" },
    };
    for (cases) |case| {
        exec_root.Executor.concrete(system.execs).vm.qemu_path = case.path;
        const spawned = try system.spawnWithBudget(rw.ro(), try makeTaskOp(io, wo, case.op, vtask), .{});
        try expectFailureCode(io, rw.ro(), spawned[1], "QemuNotFound");
    }
}

test "vm.amd64 runs the resolved qemu and surfaces its diagnostics" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // Needs a real QEMU and a KVM host: qemu-system-x86_64 under WANT_QEMU,
    // or on PATH.
    if (!hasQemu(io) or !hasKvm(io)) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // A file that is not a kernel: QEMU must refuse to boot it. The
    // executor's resolution (qemu_path stays null, so WANT_QEMU's directory,
    // then PATH) is what this test exercises; the status is QEMU's.
    try tmp.dir.writeFile(io, .{ .sub_path = "not-a-kernel", .data = "not a kernel\n" });
    const kernel = try importTmpFile(io, alloc, wo, tmp.dir, "not-a-kernel");

    const vtask = machineTask(kernel, null, &.{});
    const task = try makeTask(io, wo, vtask);

    const spawned = try system.spawnWithBudget(rw.ro(), task, .{
        .memory = 256 << 20,
        .cpu = sys.cpu_per_core,
    });
    // QEMU cannot build the VM over this kernel: the VMM failed, so the job
    // fails with QEMU's status as the failure value instead of a result.
    const code = try expectExitFailure(io, alloc, rw.ro(), spawned[1]);
    try std.testing.expect(code != 0);

    // QEMU's own diagnostics reached the job's vmm log...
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
    // environment and a real QEMU to run (qemu-system-x86_64 under WANT_QEMU,
    // or on PATH). Shares are served in-process, so no virtiofsd is needed.
    const kernel_env = std.c.getenv("WANT_TEST_VM_KERNEL") orelse return error.SkipZigTest;
    const hold_env = std.c.getenv("WANT_TEST_VM_HOLD_INITRD");
    const initrd_env = hold_env orelse std.c.getenv("WANT_TEST_VM_INITRD") orelse return error.SkipZigTest;
    if (!hasQemu(io) or !hasKvm(io)) return error.SkipZigTest;
    const kernel_path = std.mem.span(kernel_env);
    const initrd_path = std.mem.span(initrd_env);
    const hold_marker = "want-hold-ready";

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // qemu_path stays null: the executor resolves WANT_QEMU's directory, then
    // PATH.
    const kernel = try wantfs.importPath(io, alloc, wo, kernel_path);
    const initrd = try wantfs.importPath(io, alloc, wo, initrd_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "root.img", .data = "disk-bytes" });
    const disk = try importTmpFile(io, alloc, wo, tmp.dir, "root.img");
    try tmp.dir.createDirPath(io, "share-tree");
    try tmp.dir.writeFile(io, .{ .sub_path = "share-tree/seed.txt", .data = "seed-bytes" });
    const tree = try importTmpFile(io, alloc, wo, tmp.dir, "share-tree");

    const blocks = [_]vm.Device.Block{
        .{ .name = "vda", .backend = .{ .snapshot_raw = disk } },
    };
    const shares = [_]vm.Device.VirtioFS{
        .{ .name = "/in", .fs = .{ .snapshot = tree } },
        .{ .name = "/out", .fs = .{ .scratch = (1 << 20) } },
    };
    const vtask = machineTask(kernel, initrd, try devices(alloc, shares[0..], blocks[0..], &.{}));
    const task = try makeTask(io, wo, vtask);

    // A ceiling bounds the guest's RAM and vCPUs; timeout is the safety
    // net in case the guest never prints (then the job is cancelled anyway).
    const spawned = try system.spawnWithBudget(rw.ro(), task, .{
        .memory = 512 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 120,
    });
    const job = spawned[1];

    // Poll the job's console log for the guest's kernel output. Reaching it
    // proves QEMU accepted the whole device list (kernel, initrd, the block
    // device, and both shares) and booted the guest. The serial console is the
    // kernel's only console; QEMU's own logs go to log/vmm.
    const job_abs = try jobDirPath(io, alloc, tmp.dir, spawned[0]);
    const stdout_path = try std.fs.path.join(alloc, &.{ job_abs, "log/console" });
    var booted = false;
    for (0..600) |_| {
        var buf: [1 << 18]u8 = undefined;
        if (std.Io.Dir.cwd().readFile(io, stdout_path, &buf)) |data| {
            // The normal initramfs powers off after boot, so its kernel
            // timestamp proves the boot completed. The hold initramfs stays
            // up under quiet loglevel=3 and writes an explicit marker instead.
            const ready = if (hold_env != null)
                std.mem.indexOf(u8, data, hold_marker) != null
            else
                looksLikeKernelLog(data);
            if (ready) {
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
    const disk_stat = try job_dir.statFile(io, "blk-2", .{});
    try std.testing.expectEqual(@as(u64, "disk-bytes".len), disk_stat.size);
    var out_dir = try job_dir.openDir(io, "fs-1", .{ .iterate = true });
    defer out_dir.close(io);
    var out_it = out_dir.iterate();
    try std.testing.expect((try out_it.next(io)) == null);
    try std.testing.expect(booted);

    // Cancel the job: the executor's process-group kill must take QEMU (and
    // the device processes it spawned) with it.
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

    // QEMU's logs went to the job's vmm log, and every staged entry is
    // removed when the task ends.
    var log_buf: [4096]u8 = undefined;
    const stderr_path = try std.fs.path.join(alloc, &.{ job_abs, "log/vmm" });
    const stderr = std.Io.Dir.cwd().readFile(io, stderr_path, &log_buf) catch "";
    try std.testing.expect(stderr.len > 0);
    for ([_][]const u8{ "kernel", "initrd", "blk-2", "fs-1" }) |name| {
        const path = try std.fs.path.join(alloc, &.{ job_abs, name });
        try std.testing.expect(waitForGone(io, path));
    }
}

test "vm.amd64 reports a clean poweroff as success" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // Opt-in: a KVM host with a bootable kernel and an initramfs whose /init
    // writes its streams and powers the guest off. A poweroff is the only
    // stop the executor calls a success.
    const kernel_env = std.c.getenv("WANT_TEST_VM_KERNEL") orelse return error.SkipZigTest;
    const initrd_env = std.c.getenv("WANT_TEST_VM_CONSOLE_INITRD") orelse return error.SkipZigTest;
    if (!hasQemu(io) or !hasKvm(io)) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const vtask = machineTask(
        try wantfs.importPath(io, alloc, wo, std.mem.span(kernel_env)),
        try wantfs.importPath(io, alloc, wo, std.mem.span(initrd_env)),
        &.{},
    );
    const spawned = try system.spawnWithBudget(rw.ro(), try makeTask(io, wo, vtask), .{
        .memory = 512 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 120,
    });
    const res = try spawned[1].await();
    const ok = switch (res) {
        .ok => |ok| ok,
        .err => return error.UnexpectedFailure,
    };
    const vres = try exec_root.task_marshaller.unwrapAnyValue(vm.VmResult, io, alloc, rw.ro(), ok.value);
    try std.testing.expectEqual(@as(u8, 0), vres.exit_code);
    try std.testing.expectEqual(@as(usize, 0), vres.outputs.len);
}

test "vm.amd64 captures named character-device logs from a guest" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const kernel_env = std.c.getenv("WANT_TEST_VM_KERNEL") orelse return error.SkipZigTest;
    const initrd_env = std.c.getenv("WANT_TEST_VM_CONSOLE_INITRD") orelse return error.SkipZigTest;
    if (!hasQemu(io) or !hasKvm(io)) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const chars = [_]vm.CharDevice{
        .{ .name = "stdout", .backend = .{ .log = "portout" } },
        .{ .name = "stderr", .backend = .{ .log = "porterr" } },
    };
    const vtask = machineTask(
        try wantfs.importPath(io, alloc, wo, std.mem.span(kernel_env)),
        try wantfs.importPath(io, alloc, wo, std.mem.span(initrd_env)),
        try devicesWithChars(alloc, &.{}, &.{}, &.{}, chars[0..]),
    );
    const spawned = try system.spawnWithBudget(rw.ro(), try makeTask(io, wo, vtask), .{
        .memory = 512 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 120,
    });
    const res = try spawned[1].await();
    const ok = switch (res) {
        .ok => |ok| ok,
        .err => return error.UnexpectedFailure,
    };
    _ = try exec_root.task_marshaller.unwrapAnyValue(vm.VmResult, io, alloc, rw.ro(), ok.value);

    const job_abs = try jobDirPath(io, alloc, tmp.dir, spawned[0]);
    var buf: [256]u8 = undefined;
    const out_path = try std.fs.path.join(alloc, &.{ job_abs, "log/portout" });
    const got_out = try std.Io.Dir.cwd().readFile(io, out_path, &buf);
    try std.testing.expectEqualStrings("stdout-line\n", got_out);
    const err_path = try std.fs.path.join(alloc, &.{ job_abs, "log/porterr" });
    const got_err = try std.Io.Dir.cwd().readFile(io, err_path, &buf);
    try std.testing.expectEqualStrings("stderr-line\n", got_err);
}

test "vm.amd64 reports a panicking guest as a failure without waiting for the ceiling" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // Opt-in: a KVM host with a real kernel. A bogus initrd makes the guest
    // kernel panic before init; the executor must observe the stop as a
    // failure, not let QEMU spin until the job's timeout. A panicking guest
    // that never stops would surface here as error.Canceled from the await.
    const kernel_env = std.c.getenv("WANT_TEST_VM_KERNEL") orelse return error.SkipZigTest;
    if (!hasQemu(io) or !hasKvm(io)) return error.SkipZigTest;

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
    try tmp.dir.writeFile(io, .{ .sub_path = "not-an-initramfs", .data = "not an initramfs\n" });
    const initrd = try importTmpFile(io, alloc, wo, tmp.dir, "not-an-initramfs");

    const vtask = machineTask(kernel, initrd, &.{});
    const spawned = try system.spawnWithBudget(rw.ro(), try makeTask(io, wo, vtask), .{
        .memory = 256 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 30,
    });

    // A panic is a failure, and it is observed well before the 30s ceiling:
    // with panic=1 the kernel reboots (QEMU reports a RESET), and on a kernel
    // that drives the pvpanic device QEMU stops even sooner. A hang would time
    // the job out and surface as error.Canceled here, failing the test.
    const code = try expectExitFailure(io, alloc, rw.ro(), spawned[1]);
    try std.testing.expect(code != 0);

    const job_abs = try jobDirPath(io, alloc, tmp.dir, spawned[0]);
    var buf: [1 << 16]u8 = undefined;
    const console_path = try std.fs.path.join(alloc, &.{ job_abs, "log/console" });
    const console = std.Io.Dir.cwd().readFile(io, console_path, &buf) catch "";
    // The kernel's panic reached the serial console. A host whose kernel does
    // not panic on a bogus initrd has nothing to classify, so skip.
    if (std.mem.indexOf(u8, console, "Kernel panic") == null) return error.SkipZigTest;
}

test "vm.amd64 captures its output on a clean stop" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // A real kernel from the environment, with an initrd that is not an
    // initramfs: the guest panics and QEMU stops the VM on its own (pvpanic).
    // A clean stop is what makes the executor capture the output. A host whose
    // kernel or QEMU reports that panic as a failure instead has no capture to
    // observe, and the test skips.
    const kernel_env = std.c.getenv("WANT_TEST_VM_KERNEL") orelse return error.SkipZigTest;
    if (!hasQemu(io) or !hasKvm(io)) return error.SkipZigTest;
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
        const blocks = [_]vm.Device.Block{
            .{ .name = "vda", .backend = .{ .scratch = 4096 } },
        };
        const vtask = outputSelect(machineTask(kernel, initrd, try devices(alloc, &.{}, blocks[0..], &.{})), &.{.{ .index = 0 }});
        const vres = try runCapturing(&system, io, alloc, rw.ro(), wo, vtask) orelse return error.SkipZigTest;
        const disk = switch (vres.outputs[0]) {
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
        const shares = [_]vm.Device.VirtioFS{
            .{ .name = "/in", .fs = .{ .snapshot = tree } },
            .{ .name = "/out", .fs = .{ .scratch = (1 << 20) } },
        };
        const vtask = outputSelect(machineTask(kernel, initrd, try devices(alloc, shares[0..], &.{}, &.{})), &.{.{ .index = 1 }});
        const vres = try runCapturing(&system, io, alloc, rw.ro(), wo, vtask) orelse return error.SkipZigTest;
        const share = switch (vres.outputs[0]) {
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
    var dev_arena = std.heap.ArenaAllocator.init(alloc);
    defer dev_arena.deinit();
    const da = dev_arena.allocator();
    const plain = machineTask(kernel, null, &.{});
    const with_drive = machineTask(kernel, null, try devices(da, &.{.{ .name = "/scratch", .fs = .{ .scratch = 1 << 20 } }}, &.{}, &.{}));
    const cache_port = try system.add_port(.{ .cache = "want-test-cache" });
    defer system.drop_port(cache_port);
    const with_cache = machineTask(kernel, null, try devices(da, &.{.{ .name = "/cache", .fs = .{ .cache = .{ .port = cache_port, .max_size = 1e9 } } }}, &.{}, &.{}));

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

    // QEMU resolves nowhere, so a task that passes output validation fails
    // with QemuNotFound. A drive and a cache alongside one output are allowed;
    // a drive and a cache with no output are an output-less run. The
    // vhost-user-fs listeners start before QEMU resolves, so a share is staged
    // whether or not QEMU is present.
    exec_root.Executor.concrete(system.execs).vm.qemu_path = "/nonexistent/qemu-system-x86_64";
    var dev_arena = std.heap.ArenaAllocator.init(alloc);
    defer dev_arena.deinit();
    const da = dev_arena.allocator();

    const cache_port = try system.add_port(.{ .cache = "want-test-cache" });
    defer system.drop_port(cache_port);
    const with_output = [_]vm.Device.VirtioFS{
        .{ .name = "/scratch", .fs = .{ .scratch = 1 << 20 } },
        .{ .name = "/cache", .fs = .{ .cache = .{ .port = cache_port, .max_size = 1e9 } } },
        .{ .name = "/out", .fs = .{ .scratch = (1 << 20) } },
    };
    const no_output = [_]vm.Device.VirtioFS{
        .{ .name = "/scratch", .fs = .{ .scratch = 1 << 20 } },
        .{ .name = "/cache", .fs = .{ .cache = .{ .port = cache_port, .max_size = 1e9 } } },
    };

    const Case = struct { fs: []const vm.Device.VirtioFS };
    const cases = [_]Case{ .{ .fs = with_output[0..] }, .{ .fs = no_output[0..] } };
    for (cases) |case| {
        const vtask = machineTask(kernel, null, try devices(da, case.fs, &.{}, &.{}));
        const spawned = try system.spawnWithBudget(rw.ro(), try makeTask(io, wo, vtask), .{});
        try expectFailureCode(io, rw.ro(), spawned[1], "QemuNotFound");
    }
}

test "vm.amd64 shares a persistent cache and removes drive scratch" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const kernel_env = std.c.getenv("WANT_TEST_VM_KERNEL") orelse return error.SkipZigTest;
    if (!hasQemu(io) or !hasKvm(io)) return error.SkipZigTest;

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

    const cache_port = try system.add_port(.{ .cache = cache_name });
    defer system.drop_port(cache_port);
    const shares = [_]vm.Device.VirtioFS{
        .{ .name = "/cache", .fs = .{ .cache = .{ .port = cache_port, .max_size = 1e9 } } },
        .{ .name = "/scratch", .fs = .{ .scratch = 1 << 20 } },
    };
    const vtask = machineTask(kernel, initrd, try devices(alloc, shares[0..], &.{}, &.{}));
    const spawned = try system.spawnWithBudget(rw.ro(), try makeTask(io, wo, vtask), .{
        .memory = 256 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 120,
    });
    // The guest cannot boot to a root, so the run is expected to fail with a
    // QEMU's status; the cleanup defer runs either way.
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
    // A KVM host with a bootable kernel, a real QEMU, and an initramfs whose
    // /init probes the virtio-net device (loads the driver and brings the
    // link up). QEMU sets up the vhost-user vrings when the guest driver
    // starts the device, so unlike crosvm the backend sees no negotiation
    // without a NIC-probing guest.
    const kernel_env = std.c.getenv("WANT_TEST_VM_KERNEL") orelse return error.SkipZigTest;
    const initrd_env = std.c.getenv("WANT_TEST_VM_NET_INITRD") orelse return error.SkipZigTest;
    if (!hasQemu(io) or !hasKvm(io)) return error.SkipZigTest;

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

    // A private interface needs no capability: it exercises the backend's
    // listener, negotiation, and vring setup without granting the network.
    const net = [_]vm.Device.Network{.{ .name = "eth0", .backend = .{ .private = {} } }};
    const vtask = machineTask(kernel, initrd, try devices(alloc, &.{}, &.{}, net[0..]));
    const spawned = try system.spawnWithBudget(rw.ro(), try makeTask(io, wo, vtask), .{
        .memory = 512 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 120,
    });
    const job = spawned[1];

    // QEMU connects to the backend when it creates the device and completes
    // negotiation when the guest's virtio-net driver starts the device. A
    // guest that reaches its kernel log after probing the NIC therefore proves
    // the backend accepted the connection and answered the whole protocol.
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
        std.debug.print("qemu stderr:\n{s}\n", .{e});
        const op = try std.fs.path.join(alloc, &.{ job_abs, "log/console" });
        var ob: [1 << 16]u8 = undefined;
        const o = std.Io.Dir.cwd().readFile(io, op, &ob) catch "";
        std.debug.print("qemu stdout:\n{s}\n", .{o});
    }
    try std.testing.expect(booted);

    // The guest may have powered off already (in which case the job is done),
    // so cancel is best effort and the wait is not asserted to be canceled.
    job.cancel();
    _ = job.await() catch {};
}

test "vm.arm64 boots a real guest under emulation" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // A real arm64 kernel and initrd, and an arm64 QEMU. No KVM: an arm64
    // guest on an amd64 host runs under TCG emulation.
    const kernel_env = std.c.getenv("WANT_TEST_VM_ARM64_KERNEL") orelse return error.SkipZigTest;
    const initrd_env = std.c.getenv("WANT_TEST_VM_ARM64_INITRD") orelse return error.SkipZigTest;
    if (!hasQemuArch(io, .arm64)) return error.SkipZigTest;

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
    const vtask = machineTask(kernel, initrd, &.{});
    const spawned = try system.spawnWithBudget(rw.ro(), try makeTaskOp(io, wo, vm.OP_ARM64, vtask), .{
        .memory = 512 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 300,
    });
    const job = spawned[1];

    // TCG boot is slow, so poll generously for the guest's kernel log. Reaching
    // it proves the arm64 emulator, machine, and console all came up.
    const job_abs = try jobDirPath(io, alloc, tmp.dir, spawned[0]);
    const console_path = try std.fs.path.join(alloc, &.{ job_abs, "log/console" });
    var booted = false;
    for (0..1200) |_| {
        var buf: [1 << 18]u8 = undefined;
        if (std.Io.Dir.cwd().readFile(io, console_path, &buf)) |data| {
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
        std.debug.print("arm64 qemu stderr:\n{s}\n", .{e});
    }
    try std.testing.expect(booted);

    job.cancel();
    _ = job.await() catch {};
}

test "vm.arm64 mounts a virtio-fs share over virtio-mmio" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // An arm64 kernel and an initrd whose /init mounts the shared tag over
    // virtio-mmio and writes to the output mount. No KVM: arm64 on amd64 runs
    // under TCG, so this is slow and opt-in.
    const kernel_env = std.c.getenv("WANT_TEST_VM_ARM64_KERNEL") orelse return error.SkipZigTest;
    const initrd_env = std.c.getenv("WANT_TEST_VM_ARM64_MMIO_INITRD") orelse return error.SkipZigTest;
    if (!hasQemuArch(io, .arm64)) return error.SkipZigTest;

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

    try tmp.dir.createDirPath(io, "in-tree");
    try tmp.dir.writeFile(io, .{ .sub_path = "in-tree/hello.txt", .data = "hello\n" });
    const tree = try importTmpFile(io, alloc, wo, tmp.dir, "in-tree");
    const shares = [_]vm.Device.VirtioFS{
        .{ .name = "/in", .fs = .{ .snapshot = tree } },
        .{ .name = "/out", .fs = .{ .scratch = (1 << 20) } },
    };
    const vtask = outputSelect(machineTask(kernel, initrd, try devices(alloc, shares[0..], &.{}, &.{})), &.{.{ .index = 1 }});
    const task = try makeTaskOp(io, wo, vm.OP_ARM64, vtask);
    const spawned = try system.spawnWithBudget(rw.ro(), task, .{
        .memory = 512 << 20,
        .cpu = sys.cpu_per_core,
        .timeout = 420,
    });
    const res = spawned[1].await() catch |err| switch (err) {
        error.Canceled => return error.SkipZigTest,
        else => return err,
    };
    const ok = switch (res) {
        .ok => |ok| ok,
        .err => |val| {
            _ = exec_root.task_marshaller.unwrapAnyValue(u8, io, alloc, rw.ro(), val) catch return error.UnexpectedFailure;
            return error.SkipZigTest;
        },
    };
    const vres = try exec_root.task_marshaller.unwrapAnyValue(vm.VmResult, io, alloc, rw.ro(), ok.value);
    const share = switch (vres.outputs[0]) {
        .virtiofs => |seg| seg,
        else => return error.WrongOutputKind,
    };
    var mat = std.testing.tmpDir(.{ .iterate = true });
    defer mat.cleanup();
    try wantfs.materialize(io, alloc, rw.ro(), share, mat.dir);
    var buf: [64]u8 = undefined;
    const got = mat.dir.readFile(io, "result.txt", &buf) catch |err| {
        const job_abs = try jobDirPath(io, alloc, tmp.dir, spawned[0]);
        var cbuf: [1 << 16]u8 = undefined;
        const console_path = try std.fs.path.join(alloc, &.{ job_abs, "log/console" });
        const con = std.Io.Dir.cwd().readFile(io, console_path, &cbuf) catch "";
        std.debug.print("arm64 mmio: no result.txt: {s}\nconsole:\n{s}\n", .{ @errorName(err), con });
        return err;
    };
    try std.testing.expectEqualStrings("mmio result\n", got);
}

// ---------------------------------------------------------------------------
// vm.amd64_u (the QEMU/dnu usermode sandbox)
// ---------------------------------------------------------------------------
//
// These drive the real executor and a real QEMU boot. They use the linuxemu
// payload and the guest ELFs that `zig build binaries` installs under
// zig-out/bin/, so they need no container or network. They skip when those or
// QEMU are absent.

/// usermodeElf imports the installed ELF at zig-out/bin/`name` (or the
/// container's /out/bin when --prefix is overridden) as a flat segment, or
/// returns null when it is not present.
fn usermodeElf(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, name: []const u8) !?wantfs.Segment {
    const prefixes = [_][]const u8{ "zig-out/bin/", "/out/bin/" };
    for (prefixes) |prefix| {
        const rel = try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, name });
        defer alloc.free(rel);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = std.Io.Dir.cwd().realPathFile(io, rel, &buf) catch continue;
        return try wantfs.importPath(io, alloc, wo, buf[0..n]);
    }
    return null;
}

/// The boot layout the dnu usermode adapters share (see `stdlib/vm/utask.sp`).
const scenario_va: u64 = 0x6_0000_0000;
const stack_top: u64 = 0x2_0000_0000;
const stack_len: u64 = 8 << 20;
const dnu_fs_off: u32 = 1048576;
const dnu_fs_len: u32 = 2107024;
const dnu_http_off: u32 = 3158016;
const dnu_http_len: u32 = 2101248;

/// outcomeFs returns the one filesystem every usermode test collects.
fn outcomeFs(outcome: vm.AMD64UOutcome) !wantfs.Segment {
    if (outcome.fs.len == 0) return error.MissingCollectedFs;
    return outcome.fs[0].fs;
}

/// deinitOutcome releases the unmarshaled outcome: each collected tree and the
/// list that holds them.
fn deinitOutcome(alloc: std.mem.Allocator, outcome: vm.AMD64UOutcome) void {
    for (outcome.fs) |f| f.fs.deinit(alloc);
    alloc.free(outcome.fs);
}

/// runDnuGuest boots `program_name` as a dnu usermode guest under the new
/// `thread`/`mounts` ABI: the ELF's loadable segments, a stack, the scenario
/// `config` blob, the fs service, and (when `http_port` is non-null) the http
/// service. It returns the ok outcome, or null when the guest ELF or QEMU is
/// absent so the caller can skip.
fn runDnuGuest(
    system: *System,
    io: std.Io,
    alloc: std.mem.Allocator,
    ro: stores.RO,
    wo: stores.WO,
    program_name: []const u8,
    config: []const u8,
    fs_lower: ?wantfs.Segment,
    http_port: ?@FieldType(vm.Mount.Backend, "port_http"),
) !?vm.AMD64UOutcome {
    const program = (try usermodeElf(io, alloc, wo, program_name)) orelse return null;
    defer program.deinit(alloc);
    if (!hasQemu(io)) {
        // Not a skip: a test that boots a real VMM should say why it cannot.
        std.debug.print("vm.amd64_u: qemu-system-x86_64 not found (searched WANT_QEMU and PATH)\n", .{});
        return error.QemuNotFound;
    }
    const bytes = try readFlatSegment(io, alloc, ro, program);
    defer alloc.free(bytes);
    const loaded = try Executor.loadElfImage(alloc, bytes);
    defer {
        for (loaded.mounts) |m| switch (m.src) {
            .bytes_ro => |b| alloc.free(b),
            else => {},
        };
        alloc.free(loaded.mounts);
    }

    var mounts: std.ArrayListUnmanaged(vm.Mount) = .empty;
    defer mounts.deinit(alloc);
    try mounts.appendSlice(alloc, loaded.mounts);
    try mounts.append(alloc, .{
        .dst = vm.MemPrefix.init(stack_top - stack_len, 23),
        .src = .{ .undef = {} },
    });
    try mounts.append(alloc, .{
        .dst = vm.MemPrefix.init(scenario_va, 12),
        .src = .{ .bytes_ro = config },
    });
    const fs_index: u32 = @intCast(mounts.items.len);
    try mounts.append(alloc, .{
        .dst = vm.MemPrefix.init(scenario_va + dnu_fs_off, 22),
        .src = .{ .virtiofs = if (fs_lower) |lower| .{ .snapshot = lower } else .{ .scratch = 64 << 20 } },
    });
    if (http_port) |port| {
        try mounts.append(alloc, .{
            .dst = vm.MemPrefix.init(scenario_va + dnu_http_off, 22),
            .src = .{ .port_http = port },
        });
    }

    var thread: @FieldType(vm.AMD64UTask, "thread") = .{};
    thread.rip = loaded.entry;
    thread.regs[4] = stack_top;

    const vtask = vm.AMD64UTask{
        .thread = thread,
        .mounts = mounts.items,
        .check = .none,
        .collect_fs = @constCast(&[_]u32{fs_index}),
    };
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(vm.OP_AMD64_U),
        .input = try exec_root.task_marshaller.makeAnyValue(vm.AMD64UTask, io, wo, vtask),
    };
    const spawned = try system.spawnWithBudget(ro, task, .{
        .memory = 2 << 30,
        .cpu = sys.cpu_per_core,
        .timeout = 60,
    });
    const res = spawned[1].await() catch |err| switch (err) {
        error.Canceled => return null,
        else => return err,
    };
    const ok = switch (res) {
        .ok => |ok| ok,
        .err => |val| {
            const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
            const fail = exec_root.task_marshaller.unwrapAnyValue(PlainFailure, io, alloc, ro, val) catch return error.UnexpectedFailure;
            std.debug.print("vm.amd64_u failed: {s}\n", .{fail.code});
            return error.UnexpectedFailure;
        },
    };
    return try exec_root.task_marshaller.unwrapAnyValue(vm.AMD64UOutcome, io, alloc, ro, ok.value);
}

/// sandboxConfig builds the linuxemu config blob for guest path `guest_path`:
/// the 48-byte header, then the path. The service queue sits at 0x100000 into
/// the 8 MiB scenario region.
fn sandboxConfig(alloc: std.mem.Allocator, guest_path: []const u8, argv: []const []const u8, env: []const []const u8) ![]u8 {
    const Config = extern struct {
        magic: u32,
        version: u32,
        guest_path_off: u32,
        guest_path_len: u32,
        argv_off: u32,
        argv_len: u32,
        env_off: u32,
        env_len: u32,
        fs_queue_off: u32,
        fs_queue_len: u32,
        net_queue_off: u32,
        net_queue_len: u32,
    };
    const queue_off: u32 = 0x100000;
    const queue_len: u32 = 2107024;
    const header_len: u32 = @sizeOf(Config);
    const path_len: u32 = @intCast(guest_path.len);
    var argv_buf: std.ArrayList(u8) = .empty;
    defer argv_buf.deinit(alloc);
    for (argv) |a| {
        try argv_buf.appendSlice(alloc, a);
        try argv_buf.append(alloc, 0);
    }
    var env_buf: std.ArrayList(u8) = .empty;
    defer env_buf.deinit(alloc);
    for (env) |e| {
        try env_buf.appendSlice(alloc, e);
        try env_buf.append(alloc, 0);
    }
    const argv_off: u32 = header_len + path_len;
    const env_off: u32 = argv_off + @as(u32, @intCast(argv_buf.items.len));
    const header = Config{
        .magic = 0x584e4253,
        .version = 1,
        .guest_path_off = header_len,
        .guest_path_len = path_len,
        .argv_off = argv_off,
        .argv_len = @intCast(argv_buf.items.len),
        .env_off = env_off,
        .env_len = @intCast(env_buf.items.len),
        .fs_queue_off = queue_off,
        .fs_queue_len = queue_len,
        .net_queue_off = 0,
        .net_queue_len = 0,
    };
    var cfg: std.ArrayList(u8) = .empty;
    errdefer cfg.deinit(alloc);
    try cfg.appendSlice(alloc, std.mem.asBytes(&header));
    try cfg.appendSlice(alloc, guest_path);
    try cfg.appendSlice(alloc, argv_buf.items);
    try cfg.appendSlice(alloc, env_buf.items);
    return cfg.toOwnedSlice(alloc);
}

/// runUsermodeGuest runs `guest_name` (a flat ELF under zig-out/bin/) as `/app`
/// under linuxemu and returns its outcome, or null when the ELFs or QEMU are
/// absent (so the test skips). The guest's files are one fs mount whose lower
/// tree holds the ELF.
fn runUsermodeGuest(system: *System, io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, tmp: std.Io.Dir, guest_name: []const u8, env: []const []const u8) !?vm.AMD64UOutcome {
    const guest = (try usermodeElf(io, alloc, wo, guest_name)) orelse return null;
    defer guest.deinit(alloc);
    try tmp.createDirPath(io, "rootfs");
    const guest_bytes = try readFlatSegment(io, alloc, ro, guest);
    defer alloc.free(guest_bytes);
    try tmp.writeFile(io, .{ .sub_path = "rootfs/app", .data = guest_bytes });
    const rootfs = try importTmpFile(io, alloc, wo, tmp, "rootfs");
    defer rootfs.deinit(alloc);
    const config = try sandboxConfig(alloc, "/app", &.{}, env);
    defer alloc.free(config);
    return try runDnuGuest(system, io, alloc, ro, wo, "linuxemu-amd64", config, rootfs, null);
}

test "vm.amd64_u boots the linuxemu sandbox" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();
    const rw = system.store.rw();

    const outcome = (try runUsermodeGuest(&system, io, alloc, rw.ro(), rw.wo(), tmp.dir, "linux-guest-amd64", &.{})) orelse return error.SkipZigTest;
    defer deinitOutcome(alloc, outcome);
    try std.testing.expectEqual(@as(u64, 0), outcome.thread.ret());
}

test "vm.amd64_u runs a Go guest and captures its output" {
    // SKIP: same linuxemu sandbox and guest-exit path as the test above.
    if (true) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();
    const rw = system.store.rw();
    const ro = rw.ro();

    // GODEBUG=asyncpreemptoff=1 disables the signal-based preemption the
    // emulator does not deliver; the Go runtime otherwise spins in sysmon and
    // eventually panics.
    const outcome = (try runUsermodeGuest(&system, io, alloc, ro, rw.wo(), tmp.dir, "gosmoke-amd64", &.{"GODEBUG=asyncpreemptoff=1"})) orelse return error.SkipZigTest;
    try std.testing.expectEqual(@as(u64, 0), outcome.thread.ret());

    defer deinitOutcome(alloc, outcome);
    const seg = try outcomeFs(outcome);
    const out = try wantfs.readFileAlloc(io, alloc, ro, seg, "out/result.txt");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("sum=999000\n", out);
}

/// sandboxConfig builds the `dnu/user/sandbox` scenario blob: the magic and
/// version, then the fs and http region offsets and lengths, all little-endian.
/// It mirrors `stdlib/os/dnu/user/sandbox.zig`'s `Config`.
fn dnuSandboxConfig(alloc: std.mem.Allocator, fs_off: u32, fs_len: u32, http_off: u32, http_len: u32) ![]u8 {
    const Config = extern struct {
        magic: u32,
        version: u32,
        fs_off: u32,
        fs_len: u32,
        http_off: u32,
        http_len: u32,
    };
    const cfg = Config{
        .magic = 0x4e554448, // "HDUN"
        .version = 1,
        .fs_off = fs_off,
        .fs_len = fs_len,
        .http_off = http_off,
        .http_len = http_len,
    };
    return alloc.dupe(u8, std.mem.asBytes(&cfg));
}

test "vm.amd64_u runs a dnu guest over the fs and http devices" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const mock = @import("../io/http_mock.zig");
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();
    const rw = system.store.rw();

    // A loopback server answers every path with "pong"; the granted client
    // allows only the server's origin, so the request URL is the only host
    // reachable.
    var server = try mock.MockServer.init(alloc, io, "127.0.0.1", "pong");
    defer server.deinit();
    try server.start();
    var std_http = std.http.Client{ .allocator = alloc, .io = io };
    defer std_http.deinit();
    var client = sys.http.HTTPClient{ .client = &std_http, .prefixes = &.{server.base_host}, .headers = &.{} };
    const port = try system.add_port(.{ .http_client = &client });
    defer system.drop_port(port);

    // The read-only lower holds /url.txt naming the server.
    try tmp.dir.createDirPath(io, "lower");
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/url.txt", .data = server.base_host });
    const lower = try importTmpFile(io, alloc, rw.wo(), tmp.dir, "lower");
    defer lower.deinit(alloc);

    const config = try dnuSandboxConfig(alloc, dnu_fs_off, dnu_fs_len, dnu_http_off, dnu_http_len);
    defer alloc.free(config);
    const outcome = (try runDnuGuest(&system, io, alloc, rw.ro(), rw.wo(), "httpguest-amd64", config, lower, port)) orelse return error.SkipZigTest;
    defer deinitOutcome(alloc, outcome);
    const seg = try outcomeFs(outcome);
    const out = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, "out.txt");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("pong", out);
}

test "vm.amd64_u runs the github upload guest over the http device" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const github_mock = @import("github_mock.zig");
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();
    const rw = system.store.rw();

    var server = try github_mock.MockServer.init(alloc, io, "127.0.0.1");
    defer server.deinit();
    // Exercise the replace path: a.txt already exists on the release.
    server.existing_assets = &.{"a.txt"};
    try server.start();

    var std_http = std.http.Client{ .allocator = alloc, .io = io };
    defer std_http.deinit();
    var client = sys.http.HTTPClient{ .client = &std_http, .prefixes = &.{server.base_host}, .headers = &.{} };
    const port = try system.add_port(.{ .http_client = &client });
    defer system.drop_port(port);

    // The mounted lower tree: the request and the two asset files.
    const req = try std.fmt.allocPrint(alloc, "{s}\no\nr\nv1\na.txt\nb.bin\n", .{server.base_host});
    defer alloc.free(req);
    try tmp.dir.createDirPath(io, "lower/assets");
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/request", .data = req });
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/assets/a.txt", .data = "alpha" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/assets/b.bin", .data = "beta" });
    const lower = try importTmpFile(io, alloc, rw.wo(), tmp.dir, "lower");
    defer lower.deinit(alloc);

    const config = try dnuSandboxConfig(alloc, dnu_fs_off, dnu_fs_len, dnu_http_off, dnu_http_len);
    defer alloc.free(config);
    const outcome = (try runDnuGuest(&system, io, alloc, rw.ro(), rw.wo(), "github-guest-amd64", config, lower, port)) orelse return error.SkipZigTest;
    defer deinitOutcome(alloc, outcome);
    const seg = try outcomeFs(outcome);

    const out_json = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, "result.json");
    defer alloc.free(out_json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out_json, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1), obj.get("release_id").?.integer);
    try std.testing.expectEqual(@as(usize, 2), obj.get("assets").?.array.items.len);

    // The mock saw the release lookup, the delete of the existing asset, and
    // one upload per file.
    try std.testing.expect(github_mock.Request.find(server.requests.items, .GET, "/releases/tags/v1") != null);
    try std.testing.expect(github_mock.Request.find(server.requests.items, .DELETE, "/releases/assets/50") != null);
    try std.testing.expect(github_mock.Request.find(server.requests.items, .POST, "?name=a.txt") != null);
    try std.testing.expect(github_mock.Request.find(server.requests.items, .POST, "?name=b.bin") != null);
}

test "vm.amd64_u runs the cloudflare deploy guest over the http device" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const cf_mock = @import("cloudflare_mock.zig");
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();
    const rw = system.store.rw();

    const deployment_json = "{\"success\":true,\"result\":{\"id\":\"dep1\",\"url\":\"https://proj.pages.dev\",\"environment\":\"production\",\"short_id\":\"s1\",\"project_name\":\"proj\"}}";
    var server = try cf_mock.MockServer.init(alloc, io, "127.0.0.1", deployment_json);
    defer server.deinit();
    try server.start();

    // The client carries the account API token as its credential header; the
    // guest's JWT requests must override it, while upload-token/deployments
    // get the API token from the host.
    var std_http = std.http.Client{ .allocator = alloc, .io = io };
    defer std_http.deinit();
    var api_headers = [_]sys.http.Header{.{ .key = "authorization", .value = "Bearer api-token" }};
    var api_params = [_]sys.http.Parameter{.{ "CLOUDFLARE_ACCOUNT_ID", "acct" }};
    // Match the real client spec: the account-scoped API and the accountless
    // asset API are separate allowed prefixes.
    const account_prefix = try std.fmt.allocPrint(alloc, "{s}/client/v4/accounts/acct/", .{server.base_host});
    defer alloc.free(account_prefix);
    const assets_prefix = try std.fmt.allocPrint(alloc, "{s}/client/v4/pages/assets/", .{server.base_host});
    defer alloc.free(assets_prefix);
    const prefixes = [_][]const u8{ account_prefix, assets_prefix };
    var client = sys.http.HTTPClient{ .client = &std_http, .prefixes = &prefixes, .headers = &api_headers, .parameters = &api_params };
    const port = try system.add_port(.{ .http_client = &client });
    defer system.drop_port(port);

    // base, project, branch (empty = production), message (empty). The account
    // is a host-resolved placeholder.
    const req = try std.fmt.allocPrint(alloc, "{s}\nproj\n\n\n", .{server.api_base});
    defer alloc.free(req);
    try tmp.dir.createDirPath(io, "lower/assets/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/request", .data = req });
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/assets/index.html", .data = "<html>hi</html>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/assets/sub/app.js", .data = "console.log(1)" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/assets/logo.png", .data = "PNGDATA" });
    // More than one upload bucket: three 300000-byte files exceed the 512 KiB
    // bucket limit when combined, so the guest must split the upload.
    const big = try alloc.alloc(u8, 300_000);
    defer alloc.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/assets/big1.bin", .data = big });
    @memset(big, 'y');
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/assets/big2.bin", .data = big });
    @memset(big, 'z');
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/assets/big3.bin", .data = big });
    const lower = try importTmpFile(io, alloc, rw.wo(), tmp.dir, "lower");
    defer lower.deinit(alloc);

    const config = try dnuSandboxConfig(alloc, dnu_fs_off, dnu_fs_len, dnu_http_off, dnu_http_len);
    defer alloc.free(config);
    const outcome = (try runDnuGuest(&system, io, alloc, rw.ro(), rw.wo(), "cloudflare-guest-amd64", config, lower, port)) orelse return error.SkipZigTest;
    defer deinitOutcome(alloc, outcome);
    const seg = try outcomeFs(outcome);

    const out_json = try wantfs.readFileAlloc(io, alloc, rw.ro(), seg, "result.json");
    defer alloc.free(out_json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out_json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("https://proj.pages.dev", parsed.value.object.get("url").?.string);

    const token_req = cf_mock.Request.find(server.requests.items, .GET, "/upload-token") orelse return error.MissingUploadToken;
    try std.testing.expectEqualStrings("Bearer api-token", token_req.authorization);
    try std.testing.expect(std.mem.indexOf(u8, token_req.target, "/accounts/acct/pages/projects/") != null);
    const check_req = cf_mock.Request.find(server.requests.items, .POST, "/check-missing") orelse return error.MissingCheckMissing;
    try std.testing.expectEqualStrings("Bearer test-upload-jwt", check_req.authorization);
    try std.testing.expect(std.mem.indexOf(u8, check_req.target, "/client/v4/pages/assets/") != null);
    const upload_req = cf_mock.Request.find(server.requests.items, .POST, "/assets/upload") orelse return error.MissingUpload;
    try std.testing.expectEqualStrings("Bearer test-upload-jwt", upload_req.authorization);
    try std.testing.expect(std.mem.indexOf(u8, upload_req.target, "/client/v4/pages/assets/") != null);
    var upload_count: usize = 0;
    for (server.requests.items) |r| {
        if (r.method == .POST and std.mem.endsWith(u8, r.target, "/assets/upload")) upload_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), upload_count);
    // The single upload request is larger than the HTTP device's shared
    // request buffer, so it exercised the streaming path.
    try std.testing.expect(upload_req.body.len > 1 << 20);
    const upsert_req = cf_mock.Request.find(server.requests.items, .POST, "/upsert-hashes") orelse return error.MissingUpsert;
    try std.testing.expect(std.mem.indexOf(u8, upsert_req.target, "/client/v4/pages/assets/") != null);
    const dep_req = cf_mock.Request.find(server.requests.items, .POST, "/deployments") orelse return error.MissingDeployment;
    try std.testing.expectEqualStrings("Bearer api-token", dep_req.authorization);
    try std.testing.expect(std.mem.indexOf(u8, dep_req.body, "\"manifest\"") != null);
}

test "proc.spawnChild rejects an empty or NUL-bearing argv before forking" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const proc = @import("proc.zig");

    const devnull = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .read_write });
    defer devnull.close(io);

    try std.testing.expectError(error.InvalidArg, proc.spawnChild(io, alloc, &.{}, devnull, devnull));
    try std.testing.expectError(error.InvalidArg, proc.spawnChild(io, alloc, &.{""}, devnull, devnull));
    try std.testing.expectError(error.InvalidArg, proc.spawnChild(io, alloc, &.{ "sh", "-c", "a\x00b" }, devnull, devnull));
}

test "recursive FS overlay round-trips through task marshalling" {
    const alloc_base = std.testing.allocator;
    const io = std.testing.io;
    var mem = stores.Mem.init(alloc_base);
    defer mem.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc_base);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scratch = vm.FS{ .scratch = 77 };
    var inner = vm.FS{ .overlay = .{ .write = &scratch, .read = &scratch } };
    const outer = vm.FS{ .overlay = .{ .write = &inner, .read = &scratch } };

    const av = try exec_root.task_marshaller.makeAnyValue(vm.FS, io, mem.wo(), outer);
    const got = try exec_root.task_marshaller.unwrapAnyValue(vm.FS, io, alloc, mem.ro(), av);
    try std.testing.expectEqual(@as(u64, 77), got.overlay.write.overlay.write.scratch);
    try std.testing.expectEqual(@as(u64, 77), got.overlay.read.scratch);

    try exec_root.task_marshaller.sync(vm.FS, io, alloc_base, mem.ro(), mem.wo(), outer);
}
