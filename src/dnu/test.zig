//! test is the host half of the kernel integration test: it boots the boot image
//! (`src/dnu/boot/riscv64.zig`) under QEMU with `testinit` and a scenario, and
//! checks the exit status of each environment the scenario created.
//!
//! A host without a usable `qemu-system-riscv64` skips instead of failing, like
//! the other QEMU tests.

const std = @import("std");
const boot_image = @import("boot_image");
const testinit_image = @import("testinit_image");
const user_guest = @import("user_guest");
const plan_mod = @import("plan");

/// load_addr is where the host loads the `testinit` blob. The boot reads
/// `testinit` at `load_addr + page_bytes`.
const load_addr: u64 = 0x8400_0000;
/// page_bytes is the descriptor page ahead of `testinit` the boot skips.
const page_bytes: usize = 4096;
/// scenario_addr is where the host loads the scenario blob; the boot maps it
/// into `testinit`.
const scenario_addr: u64 = 0x8500_0000;
/// scenario_max is the scenario region size the boot maps.
const scenario_max: usize = 1 << 20;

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
    const blob = try a.alloc(u8, scenario_max);
    @memset(blob, 0);
    const p: *plan_mod.Plan = @ptrCast(@alignCast(blob.ptr));
    p.* = plan;
    @memcpy(blob[plan_mod.blob_off..][0..elf.len], elf);
    return blob;
}

/// boot loads the kernel, `testinit`, and one scenario under QEMU and returns
/// the serial output.
fn boot(a: std.mem.Allocator, io: std.Io, elf: []const u8, plan: plan_mod.Plan) ![]u8 {
    const user = try a.alloc(u8, page_bytes + testinit_image.elf.len);
    defer a.free(user);
    @memset(user, 0);
    @memcpy(user[page_bytes..], testinit_image.elf);

    const scenario = try scenarioBlob(a, elf, plan);
    defer a.free(scenario);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "kernel.elf", .data = boot_image.elf });
    try tmp.dir.writeFile(io, .{ .sub_path = "user.bin", .data = user });
    try tmp.dir.writeFile(io, .{ .sub_path = "scenario.bin", .data = scenario });
    var kernel_buf: [std.fs.max_path_bytes]u8 = undefined;
    const kernel_len = try tmp.dir.realPathFile(io, "kernel.elf", &kernel_buf);
    var user_buf: [std.fs.max_path_bytes]u8 = undefined;
    const user_len = try tmp.dir.realPathFile(io, "user.bin", &user_buf);
    var scen_buf: [std.fs.max_path_bytes]u8 = undefined;
    const scen_len = try tmp.dir.realPathFile(io, "scenario.bin", &scen_buf);

    const user_loader = try std.fmt.allocPrint(a, "loader,file={s},addr=0x{x},force-raw=on", .{ user_buf[0..user_len], load_addr });
    defer a.free(user_loader);
    const scen_loader = try std.fmt.allocPrint(a, "loader,file={s},addr=0x{x},force-raw=on", .{ scen_buf[0..scen_len], scenario_addr });
    defer a.free(scen_loader);

    const result = try std.process.run(a, io, .{
        .argv = &.{
            qemuExe(),   "-machine",    "virt",
            "-cpu",      "rv64,zkr=on", "-bios",
            "none",      "-kernel",     kernel_buf[0..kernel_len],
            "-device",   user_loader,   "-device",
            scen_loader, "-display",    "none",
            "-monitor",  "none",        "-serial",
            "stdio",     "-no-reboot",
        },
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

/// twoEnv is a plan with two roles and a shared page.
fn twoEnv(first: u64, second: u64) plan_mod.Plan {
    var plan = plan_mod.Plan{ .num_envs = 2, .flags = plan_mod.Plan.flag_shared };
    plan.roles[0] = first;
    plan.roles[1] = second;
    return plan;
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
