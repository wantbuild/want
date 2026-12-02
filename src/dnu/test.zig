//! test is the host half of the kernel integration test: it boots the boot image
//! (`src/dnu/boot/riscv64.zig`) under QEMU with `testinit` and a scenario, and
//! checks the exit status of each environment the scenario created.
//!
//! A host without a usable `qemu-system-riscv64` skips instead of failing, like
//! the other QEMU tests.

const std = @import("std");
const boot_mod = @import("boot");
const boot_image = @import("boot_image");
const testinit_image = @import("testinit_image");
const user_guest = @import("user_guest");
const plan_mod = @import("plan");

/// scenario_max is the scenario region size the boot maps into `testinit`.

/// qemuExe is the QEMU the test runs: `WANT_QEMU` when set, matching the vm
/// executor's resolution, and the arch's default binary otherwise.
fn qemuExe() []const u8 {
    if (std.c.getenv("WANT_QEMU")) |p| return std.mem.span(p);
    return "qemu-system-riscv64";
}

/// hasQemu reports whether a usable `qemu-system-riscv64` exists. The probe is
/// cached: every test in the process would otherwise spawn QEMU once to ask.
var qemu_checked = false;
var qemu_available = false;
fn hasQemu(io: std.Io) bool {
    if (qemu_checked) return qemu_available;
    qemu_checked = true;
    var child = std.process.spawn(io, .{
        .argv = &.{ qemuExe(), "--version" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(io) catch return false;
    qemu_available = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    return qemu_available;
}

/// scenarioBlob builds the scenario region: the `plan` descriptor in the first
/// page, the scenario ELF at `plan.blob_off`, zero-padded to the region size so
/// every mapped page is defined.
fn scenarioBlob(a: std.mem.Allocator, elf: []const u8, plan: plan_mod.Plan) ![]u8 {
    // Only the bytes that are actually used: the boot maps the whole fixed
    // scenario region, but QEMU zeroes the pages past the loaded blob.
    const blob = try a.alloc(u8, plan_mod.blob_off + elf.len);
    @memset(blob, 0);
    const p: *plan_mod.Plan = @ptrCast(@alignCast(blob.ptr));
    p.* = plan;
    @memcpy(blob[plan_mod.blob_off..][0..elf.len], elf);
    return blob;
}

/// boot loads the kernel, `testinit`, and one scenario under QEMU and returns
/// the serial output. The image is built by `boot.createBootImage`: the host
/// picks the program's address and the scratch size, and the boot reads them
/// from the descriptor, so no size is compiled into the boot.
fn boot(a: std.mem.Allocator, io: std.Io, elf: []const u8, plan: plan_mod.Plan) ![]u8 {
    return bootSized(a, io, elf, plan, boot_mod.default_scratch);
}

/// bootSized is `boot` with an explicit PID 1 scratch size, for a scenario
/// that needs more than the default.
fn bootSized(a: std.mem.Allocator, io: std.Io, elf: []const u8, plan: plan_mod.Plan, scratch_bytes: u64) ![]u8 {
    return bootSerial(a, io, elf, plan, scratch_bytes, null);
}

/// bootSerial is `bootSized` with an explicit serial target, so a hanging guest
/// can be inspected in a file.
fn bootSerial(a: std.mem.Allocator, io: std.Io, elf: []const u8, plan: plan_mod.Plan, scratch_bytes: u64, serial: ?[]const u8) ![]u8 {
    const scenario = try scenarioBlob(a, elf, plan);
    defer a.free(scenario);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The QEMU argument strings are owned by the arena; the result below is
    // owned by `a` and returned to the caller.
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const image = try boot_mod.createBootImage(boot_image.elf, testinit_image.elf, .{ .scenario = scenario, .scratch_bytes = scratch_bytes, .serial = serial });
    const argv = try image.qemuArgs(arena_state.allocator(), tmp.dir, io, qemuExe());

    const result = try std.process.run(a, io, .{
        .argv = argv,
        // A guest that never powers off would otherwise leave the suite waiting
        // on QEMU forever.
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .boot } },
    });
    defer a.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            a.free(result.stdout);
            return error.QemuFailed;
        },
        else => {
            a.free(result.stdout);
            return error.QemuFailed;
        },
    }
    return result.stdout;
}

/// bootProgram loads the kernel with `program` as PID 1, not `testinit`, and
/// `scratch_bytes` of memory, and returns the serial output. It is how a test
/// exercises a first process the boot sizes for directly.
fn bootProgram(a: std.mem.Allocator, io: std.Io, program: []const u8, scratch_bytes: u64) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const image = try boot_mod.createBootImage(boot_image.elf, program, .{ .scratch_bytes = scratch_bytes });
    const argv = try image.qemuArgs(arena_state.allocator(), tmp.dir, io, qemuExe());

    const result = try std.process.run(a, io, .{
        .argv = argv,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .boot } },
    });
    defer a.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("bootSerial qemu exit={d} stderr={s}\n", .{ code, result.stderr });
            a.free(result.stdout);
            return error.QemuFailed;
        },
        else => {
            std.debug.print("bootSerial qemu term={any} stderr={s}\n", .{ result.term, result.stderr });
            a.free(result.stdout);
            return error.QemuFailed;
        },
    }
    return result.stdout;
}

/// twoEnv is a plan with two roles and a shared page.
fn twoEnv(first: u64, second: u64) plan_mod.Plan {
    var plan = plan_mod.Plan{ .num_envs = 2, .flags = plan_mod.Plan.flag_shared };
    plan.roles[0] = first;
    plan.roles[1] = second;
    return plan;
}

test "prog15: linuxemu runs a Go program" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // The scenario is linuxemu hosting a statically linked Go program built for
    // `linux/riscv64`. `testinit` is the host: it gives linuxemu a large heap,
    // and linuxemu creates a dnu environment for the Go binary, forwards its
    // ecalls, and emulates them. The Go runtime starts, prints a line, and
    // exits.
    const plan = plan_mod.Plan{
        .num_envs = 1,
        .flags = plan_mod.Plan.flag_mem | plan_mod.Plan.flag_console,
        .wait_mask = 1,
    };
    const out = try bootSized(a, io, user_guest.prog15, plan, 128 << 20);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "hello from go") != null);
}

test "createBootImage sizes the first process's memory" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // `prog14` is PID 1 directly. It writes a page pattern across 32 MiB of the
    // scratch the descriptor asked for, verifies it, and exits 0x77. The boot a
    // test used to link gave PID 1 a fixed 1 MiB scratch, so this only passes
    // because the size now comes from the image.
    const out = try bootProgram(a, io, user_guest.prog14, 64 << 20);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "init status = 0x77") != null);
}

test "prog1: two environments synchronize on a shared page" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // Role 0 waits for the cell; role 1 writes it and notifies.
    const out = try boot(a, io, user_guest.prog1, twoEnv(0, 1));
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "dnu init: riscv64 qemu virt") != null);
    // The waiter observed the notifier's value; the notifier exited cleanly.
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0xfeed") != null);
}

test "prog2: the std.Io futex pair synchronizes two environments" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // The same roles through `std.Io`'s futex wrappers instead of the raw
    // syscalls, so the user interface is exercised end to end.
    const out = try boot(a, io, user_guest.prog2, twoEnv(0, 1));
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0xfeed") != null);
}

test "prog11: a wake through the capability service releases a raw waiter" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // The notifier wakes through the kernel's capability service instead of the
    // raw NOTIFY, so its child environment needs a capability server of its own.
    const out = try boot(a, io, user_guest.prog11, twoEnv(0, 1));
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0xfeed") != null);
}

test "prog12: a forwarded ecall is answered by the parent" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // The child makes an ordinary ecall, checks the `op + a0` the parent
    // answers with, and exits 0x5a only when it matched. The parent owns that
    // EXIT too: it records the status and destroys the child. The child is not
    // awaited, because its EXIT is itself a forwarded ecall.
    const plan = plan_mod.Plan{ .num_envs = 1, .flags = plan_mod.Plan.flag_ecall, .wait_mask = 0 };
    const out = try boot(a, io, user_guest.prog12, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0x5a") != null);
}

test "prog13: linuxemu runs a Linux/RISC-V guest" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // `prog13` is linuxemu: it creates a child environment, loads an embedded
    // Linux ELF into it, and emulates the guest's syscalls. The guest writes to
    // its stdout (which linuxemu forwards to the console), maps a page, reads
    // the clock, and exits 0. A DynMem heap and a console are its resources.
    const plan = plan_mod.Plan{
        .num_envs = 1,
        .flags = plan_mod.Plan.flag_mem | plan_mod.Plan.flag_console,
        .wait_mask = 1,
    };
    const out = try boot(a, io, user_guest.prog13, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "linuxemu: hello from linux") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "linuxemu: done") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0x0") != null);
}

test "prog5: the hosted DynMem service backs the allocator" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // Role 2 allocates a page, writes inside it, and exits with the byte it
    // wrote. The DynMem server runs in `testinit`: it mints over its own
    // scratch and reseals the capability for the child.
    var plan = plan_mod.Plan{ .num_envs = 1, .flags = plan_mod.Plan.flag_mem };
    plan.roles[0] = 2;
    const out = try boot(a, io, user_guest.prog5, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0x1") != null);
}

test "prog3: the hosted clock answers a sleep" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // prog3 asks the clock service directly: read, sleep one microsecond, exit
    // with the time it woke at. `testinit` advances the clock to the earliest
    // deadline, so the answer is the deterministic 1000ns.
    const plan = plan_mod.Plan{ .num_envs = 1, .flags = plan_mod.Plan.flag_time };
    const out = try boot(a, io, user_guest.prog3, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0x3e8") != null);
}

test "prog4: the Io clock serves a futex timeout" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // The same clock through `std.Io`: the futex word never changes, so only
    // the deadline ends the wait.
    const plan = plan_mod.Plan{ .num_envs = 1, .flags = plan_mod.Plan.flag_time };
    const out = try boot(a, io, user_guest.prog4, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0x3e8") != null);
}

test "prog5 role 6: resize grows the block in place" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    var plan = plan_mod.Plan{ .num_envs = 1, .flags = plan_mod.Plan.flag_mem };
    plan.roles[0] = 6;
    const out = try boot(a, io, user_guest.prog5, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0x77") != null);
}

test "prog5 role 7: remap relocates and preserves contents" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    var plan = plan_mod.Plan{ .num_envs = 1, .flags = plan_mod.Plan.flag_mem };
    plan.roles[0] = 7;
    const out = try boot(a, io, user_guest.prog5, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0x88") != null);
}

test "prog5 role 3: free unmounts the block" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // After `free` the pages are unmounted, so the store faults: the kernel
    // halts the environment with the trap cause (15 is a store page fault).
    var plan = plan_mod.Plan{ .num_envs = 1, .flags = plan_mod.Plan.flag_mem };
    plan.roles[0] = 3;
    const out = try boot(a, io, user_guest.prog5, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0xf") != null);
}

test "prog5 role 0: a write before the mapping faults" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    var plan = plan_mod.Plan{ .num_envs = 1, .flags = plan_mod.Plan.flag_mem };
    plan.roles[0] = 0;
    const out = try boot(a, io, user_guest.prog5, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0xf") != null);
}

test "prog5 role 1: a write after the mapping faults" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    var plan = plan_mod.Plan{ .num_envs = 1, .flags = plan_mod.Plan.flag_mem };
    plan.roles[0] = 1;
    const out = try boot(a, io, user_guest.prog5, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0xf") != null);
}

test "prog10: a notify wakes only the environment watching the address" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // Three environments: two park on different words of the shared page with
    // AWAIT_2, and the third writes one word and notifies it once. Only the
    // watcher of that word may wake, so the other stays parked. The plan waits
    // only for the two environments expected to halt, and the run ends when a
    // pass makes no progress.
    var plan = plan_mod.Plan{ .num_envs = 3, .flags = plan_mod.Plan.flag_shared, .wait_mask = 0x6 };
    plan.roles[0] = 1; // watches B
    plan.roles[1] = 0; // watches A
    plan.roles[2] = 2; // writes A and notifies
    const out = try boot(a, io, user_guest.prog10, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0xa0") != null);
}

test "prog7: the console server writes the UART" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // Role 0 prints one formatted line to stderr. The console server runs in
    // `testinit` and writes the real UART the boot mapped in.
    const plan = plan_mod.Plan{ .num_envs = 1, .flags = plan_mod.Plan.flag_console };
    const out = try boot(a, io, user_guest.prog7, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "hello 7") != null);
}

test "prog8 role 0: two fibers released one word at a time" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // Two fibers park on different words of the shared page; the scripted host
    // writes release each. A word written before the fiber parks still reads as
    // changed, so both finish.
    var plan = plan_mod.Plan{
        .num_envs = 1,
        .flags = plan_mod.Plan.flag_mem | plan_mod.Plan.flag_shared,
        .num_actions = 2,
    };
    plan.roles[0] = 0;
    plan.actions[0] = .{ .kind = plan_mod.action_write, .offset = 0, .value = 1 };
    plan.actions[1] = .{ .kind = plan_mod.action_write, .offset = 4, .value = 1 };
    const out = try boot(a, io, user_guest.prog8, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0x2") != null);
}

test "prog8 role 1: one wake releases every fiber on the word" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // Three fibers park on one word; one write and notify releases all of them.
    var plan = plan_mod.Plan{
        .num_envs = 1,
        .flags = plan_mod.Plan.flag_mem | plan_mod.Plan.flag_shared,
        .num_actions = 1,
    };
    plan.roles[0] = 1;
    plan.actions[0] = .{ .kind = plan_mod.action_write, .offset = 0, .value = 1 };
    const out = try boot(a, io, user_guest.prog8, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0x3") != null);
}

test "prog9: fiber futex timeouts share the hosted clock" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    if (!hasQemu(io)) return error.SkipZigTest;

    // Two fibers each wait with a deadline on a word that never changes, so
    // only the clock ends them. It needs DynMem for the fiber stacks and the
    // clock service, and uses an address above the DynMem region for the pipe.
    var plan = plan_mod.Plan{ .num_envs = 1, .flags = plan_mod.Plan.flag_mem | plan_mod.Plan.flag_time | plan_mod.Plan.flag_shared };
    plan.time_pipe = 0x1_0002_0000;
    const out = try boot(a, io, user_guest.prog9, plan);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "env status = 0x2") != null);
}