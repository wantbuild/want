//! test is the host half of the kernel integration test: it boots the boot image
//! (`stdlib/os/dnu/boot/riscv64.zig` or `stdlib/os/dnu/boot/amd64.zig`) under QEMU with
//! `testinit` and a scenario, and checks the exit status of each environment the
//! scenario created.
//!
//! Every scenario program runs on both architectures, except the one that hosts
//! a riscv64 Linux binary (`prog13`) and `prog14`, which drives the riscv MMIO
//! UART directly.
//!
//! The harness boots every architecture and fails if QEMU is missing rather
//! than skipping.

const std = @import("std");
const boot_mod = @import("dnu/boot");
const launch_mod = @import("dnu/launch");
const scenario_mod = @import("dnu/scenario");
const boot_image = @import("boot_image");
const boot_image_amd64 = @import("boot_image_amd64");
const testinit_image = @import("testinit_image");
const testinit_image_amd64 = @import("testinit_image_amd64");
const user_guest = @import("user_guest");
const user_guest_amd64 = @import("user_guest_amd64");
const boot_image_arm64 = @import("boot_image_arm64");
const testinit_image_arm64 = @import("testinit_image_arm64");
const user_guest_arm64 = @import("user_guest_arm64");
const elf_mod = @import("elf");
const mach = @import("dnu/mach");
const virtio = @import("dnu/dev").virtio;
const contract = @import("testdata/test_virtio.zig");

/// Arch is a machine the harness can boot.
const Arch = enum { riscv64, amd64, arm64 };

/// archs is every machine the harness tries, in order.
const archs = [_]Arch{ .riscv64, .amd64, .arm64 };

/// linux_archs is the subset that can host a Linux guest through `linuxemu`.
/// The `linux` ABI defines only the riscv64 and amd64 guest architectures, so
/// the two linuxemu scenarios stay off arm64.
const linux_archs = [_]Arch{ .riscv64, .amd64 };

/// qemuBinary is the QEMU system emulator name for `arch`.
fn qemuBinary(arch: Arch) []const u8 {
    return switch (arch) {
        .riscv64 => "qemu-system-riscv64",
        .amd64 => "qemu-system-x86_64",
        .arm64 => "qemu-system-aarch64",
    };
}

/// qemuExe is the QEMU the test runs for `arch`: the arch's `qemu-system-*`
/// under the `WANT_QEMU` directory when set, and the bare binary name
/// otherwise (resolved on PATH).
fn qemuExe(a: std.mem.Allocator, arch: Arch) ![]const u8 {
    if (std.c.getenv("WANT_QEMU")) |dir| {
        return std.fs.path.join(a, &.{ std.mem.span(dir), qemuBinary(arch) });
    }
    return qemuBinary(arch);
}

/// kernelFor and testinitFor pick the embedded images for `arch`.
fn kernelFor(arch: Arch) []const u8 {
    return switch (arch) {
        .riscv64 => boot_image.elf,
        .amd64 => boot_image_amd64.elf,
        .arm64 => boot_image_arm64.elf,
    };
}

fn testinitFor(arch: Arch) []const u8 {
    return switch (arch) {
        .riscv64 => testinit_image.elf,
        .amd64 => testinit_image_amd64.elf,
        .arm64 => testinit_image_arm64.elf,
    };
}

/// prog picks the embedded scenario program `name` for `arch`.
fn prog(arch: Arch, comptime name: []const u8) []const u8 {
    return switch (arch) {
        .riscv64 => @field(user_guest, name),
        .amd64 => @field(user_guest_amd64, name),
        // `prog13` hosts a Linux binary and only builds for the riscv64 and
        // amd64 guest ABIs; the arm64 module has no such entry, so fall back to
        // the riscv ELF. That test runs on `linux_archs`, which excludes arm64,
        // so the fallback is never booted.
        .arm64 => if (@hasDecl(user_guest_arm64, name)) @field(user_guest_arm64, name) else @field(user_guest, name),
    };
}

/// scenarioBlob builds the scenario region: the `plan` descriptor in the first
/// page, the scenario ELF at `plan.blob_off`, zero-padded to the region size so
/// every mapped page is defined.
fn scenarioBlob(a: std.mem.Allocator, elf: []const u8, plan: scenario_mod.Plan) ![]u8 {
    // Only the bytes that are actually used: the boot maps the whole fixed
    // scenario region, but QEMU zeroes the pages past the loaded blob.
    const blob = try a.alloc(u8, scenario_mod.blob_off + elf.len);
    @memset(blob, 0);
    const p: *scenario_mod.Plan = @ptrCast(@alignCast(blob.ptr));
    p.* = plan;
    @memcpy(blob[scenario_mod.blob_off..][0..elf.len], elf);
    return blob;
}

/// page_bytes is the page size the boot maps at and the adapter aligns to.
const page_bytes: u64 = 4096;
/// scenario_va is where `testinit` reads the host's scenario blob.
const scenario_va: u64 = 0x6_0000_0000;
/// stack_top is the initial stack pointer, and stack_pages its size. It is a
/// fixed guest address, above the image the host loads.
const stack_top: u64 = 0x2_0000_0000;
const stack_pages: u64 = 2048;
/// cfg_va is where the boot places the first process's `Handoff`.
const cfg_va: u64 = 0x5_0000_0000;
/// scenario_max is the scenario region the boot maps. It is larger than the
/// blob so a scenario ELF's in-memory (BSS) extent, which `testinit` mints
/// from the region, stays inside it.
const scenario_max: u64 = 8 << 20;

/// padTo appends zeros until `blob`'s length is a multiple of `align_to`.
fn padTo(blob: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, align_to: u64) !void {
    const want = std.mem.alignForward(u64, blob.items.len, align_to);
    if (want > blob.items.len) try blob.appendNTimes(a, 0, @intCast(want - blob.items.len));
}

/// imageFromProgram folds a program ELF and an optional scenario blob into the
/// `launch.Image` the boot maps. It is the host-side counterpart of the old
/// boot's guest-side ELF loading: each PT_LOAD segment becomes a `mem` mount at
/// its virtual address, the stack and the `Handoff` are boot-provided, and
/// the initial thread is `mach.setEntry` for the guest architecture. Nothing
/// about the program is compiled into the boot; only this descriptor changes.
///
/// Every allocation comes from `a`, which must outlive `qemuArgs`.
fn imageFromProgram(a: std.mem.Allocator, arch: Arch, elf_bytes: []const u8, scenario: ?[]const u8, ram_bytes: u64) !launch_mod.Image {
    const parsed = try elf_mod.parse(a, elf_bytes);
    const boot_arch = bootArchOf(arch);
    const cfg = boot_mod.archConfig(boot_arch);
    const reserve: u64 = if (boot_arch == .amd64) 4 << 20 else 0;

    var blob: std.ArrayListUnmanaged(u8) = .empty;
    var mounts: std.ArrayListUnmanaged(launch_mod.Mount) = .empty;
    const Patch = struct { slot: usize, off: u64, len: u64 };
    var patches: std.ArrayListUnmanaged(Patch) = .empty;

    for (parsed.segments) |seg| {
        // A segment begins `head` bytes into its first page; the mapping is
        // page-aligned, so the bytes go `head` into the page too.
        const head = seg.vaddr & (page_bytes - 1);
        const dst = seg.vaddr - head;
        try padTo(&blob, a, page_bytes);
        const off: u64 = @intCast(blob.items.len);
        try blob.appendNTimes(a, 0, @intCast(head));
        try blob.appendSlice(a, seg.bytes(elf_bytes));
        const len = std.mem.alignForward(u64, head + seg.memsz, page_bytes);
        try blob.appendNTimes(a, 0, @intCast(len - head - seg.filesz));
        try mounts.append(a, .{ .dst = dst, .len = @intCast(len / page_bytes), .src = .{ .mem = .{ .phys = off } } });
        try patches.append(a, .{ .slot = mounts.items.len - 1, .off = off, .len = len });
    }

    var scenario_len: u64 = 0;
    if (scenario) |s| {
        if (s.len > scenario_max) return error.ScenarioTooLarge;
        scenario_len = scenario_max;
        // The scenario keeps its fixed hardware address: a host-served device
        // computes physical addresses relative to it.
        try mounts.append(a, .{ .dst = scenario_va, .len = @intCast(scenario_max / page_bytes), .src = .{ .seeded = .{ .phys = cfg.scenario_addr, .data = s } } });
    }

    const stack_len = stack_pages * page_bytes;
    try mounts.append(a, .{ .dst = stack_top - stack_len, .len = @intCast(stack_len / page_bytes), .src = .{ .fill = .{ .byte = 0 } } });
    try mounts.append(a, .{ .dst = boot_mod.memory_va, .len = boot_mod.memory_pages, .src = .{ .cap_mem = .{ .max_len = launch_mod.memory_slots } } });
    try mounts.append(a, .{ .dst = boot_mod.compute_va, .len = boot_mod.compute_pages, .src = .{ .cap_compute = .{ .max_len = boot_mod.compute_slots } } });
    try mounts.append(a, .{ .dst = boot_mod.ptt_va, .len = boot_mod.ptt_run_pages, .src = .{ .cap_ptt = .{ .max_len = boot_mod.ptt_slots } } });
    try mounts.append(a, .{ .dst = cfg_va, .len = 0, .src = .handoff });

    const image_bytes = std.mem.alignForward(u64, blob.items.len, page_bytes);
    const image_addr = cfg.ram_base + ram_bytes - reserve - image_bytes;
    for (patches.items) |p| {
        const bytes = blob.items[@intCast(p.off)..][0..@intCast(p.len)];
        mounts.items[p.slot].src = .{ .seeded = .{ .phys = image_addr + p.off, .data = bytes } };
    }

    // The initial thread: entry, stack, and the boot handoff registers. The
    // last register points at the `Handoff`; a0/a1 name the scenario.
    const thread: []const u8 = switch (boot_arch) {
        .riscv64 => blk: {
            const t = try a.create(mach.riscv64.Thread);
            @memset(std.mem.asBytes(t), 0);
            mach.riscv64.setEntry(t, parsed.entry, stack_top, cfg_va, scenario_va, scenario_len);
            break :blk std.mem.asBytes(t);
        },
        .amd64 => blk: {
            const t = try a.create(mach.amd64.Thread);
            @memset(std.mem.asBytes(t), 0);
            mach.amd64.setEntry(t, parsed.entry, stack_top, cfg_va, scenario_va, scenario_len);
            break :blk std.mem.asBytes(t);
        },
        .arm64 => blk: {
            const t = try a.create(mach.arm64.Thread);
            @memset(std.mem.asBytes(t), 0);
            mach.arm64.setEntry(t, parsed.entry, stack_top, cfg_va, scenario_va, scenario_len);
            break :blk std.mem.asBytes(t);
        },
    };

    return .{
        .thread = thread,
        .mounts = mounts.items,
    };
}

/// boot loads the kernel, `testinit`, and one scenario under QEMU and returns
/// the serial output. The image is built by `boot.createBootImage`: the host
/// picks the program's address, and the boot builds the environment from the
/// image and its own machine facts, so no size is compiled into the boot.
fn boot(a: std.mem.Allocator, io: std.Io, arch: Arch, elf: []const u8, plan: scenario_mod.Plan) ![]u8 {
    return bootCores(a, io, arch, elf, plan, 1);
}

/// bootCores is `boot` with an explicit QEMU `-smp` count, so a test can bring
/// up secondary cores; the boot discovers how many harts the machine starts.
fn bootCores(a: std.mem.Allocator, io: std.Io, arch: Arch, elf: []const u8, plan: scenario_mod.Plan, cores: u32) ![]u8 {
    return bootSerial(a, io, arch, elf, plan, cores, null);
}

/// bootSerial is `bootCores` with an explicit serial target, so a hanging
/// guest can be inspected in a file.
fn bootSerial(a: std.mem.Allocator, io: std.Io, arch: Arch, elf: []const u8, plan: scenario_mod.Plan, cores: u32, serial: ?[]const u8) ![]u8 {
    const scenario = try scenarioBlob(a, elf, plan);
    defer a.free(scenario);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A hanging guest is inspected through a serial file rather than a pipe: a
    // timeout otherwise discards the bytes QEMU already wrote.
    _ = serial;
    try tmp.dir.writeFile(io, .{ .sub_path = "serial.txt", .data = "" });
    var serial_buf: [std.fs.max_path_bytes]u8 = undefined;
    const serial_len = try tmp.dir.realPathFile(io, "serial.txt", &serial_buf);
    const serial_path = try a.dupe(u8, serial_buf[0..serial_len]);
    defer a.free(serial_path);
    const serial_arg = try std.fmt.allocPrint(a, "file:{s}", .{serial_path});
    defer a.free(serial_arg);

    // The QEMU argument strings are owned by the arena; the result below is
    // owned by `a` and returned to the caller.
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const image = try boot_mod.createBootImage(kernelFor(arch), try imageFromProgram(arena_state.allocator(), arch, testinitFor(arch), scenario, boot_mod.default_ram), .{
        .serial = serial_arg,
        .cores = cores,
        .arch = bootArchOf(arch),
    });
    const argv = try image.qemuArgs(arena_state.allocator(), tmp.dir, io, try qemuExe(arena_state.allocator(), arch));

    const result = std.process.run(a, io, .{
        .argv = argv,
        // A guest that never powers off would otherwise leave the suite waiting
        // on QEMU forever.
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .boot } },
    }) catch |err| {
        const read = tmp.dir.readFileAlloc(io, "serial.txt", a, .unlimited) catch null;
        std.debug.print("bootSerial arch={s} run error {s}:\n{s}\n", .{ @tagName(arch), @errorName(err), read orelse "" });
        if (read) |o| a.free(o);
        return err;
    };
    defer a.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("bootSerial arch={s} qemu exit={d} stderr={s}\n", .{ @tagName(arch), code, result.stderr });
        },
        else => {
            std.debug.print("bootSerial arch={s} qemu term={any} stderr={s}\n", .{ @tagName(arch), result.term, result.stderr });
        },
    }
    if (tmp.dir.readFileAlloc(io, "serial.txt", a, .unlimited)) |out| {
        a.free(result.stdout);
        return out;
    } else |_| {
        return result.stdout;
    }
}

/// bootProgram loads the kernel with `program` as PID 1, not `testinit`, and
/// returns the serial output. It is how a test exercises a first process the
/// boot runs directly.
fn bootProgram(a: std.mem.Allocator, io: std.Io, arch: Arch, program: []const u8) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const image = try boot_mod.createBootImage(kernelFor(arch), try imageFromProgram(arena_state.allocator(), arch, program, null, boot_mod.default_ram), .{
        .arch = bootArchOf(arch),
    });
    const argv = try image.qemuArgs(arena_state.allocator(), tmp.dir, io, try qemuExe(arena_state.allocator(), arch));

    const result = try std.process.run(a, io, .{
        .argv = argv,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .boot } },
    });
    defer a.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("bootProgram arch={s} qemu exit={d} stderr={s}\n", .{ @tagName(arch), code, result.stderr });
            a.free(result.stdout);
            return error.QemuFailed;
        },
        else => {
            std.debug.print("bootProgram arch={s} qemu term={any} stderr={s}\n", .{ @tagName(arch), result.term, result.stderr });
            a.free(result.stdout);
            return error.QemuFailed;
        },
    }
    return result.stdout;
}

/// twoEnv is a plan with two roles and a shared page.
fn twoEnv(first: u64, second: u64) scenario_mod.Plan {
    var plan = scenario_mod.Plan{ .num_envs = 2, .flags = scenario_mod.Plan.flag_shared };
    plan.roles[0] = first;
    plan.roles[1] = second;
    return plan;
}

/// checkBoth runs the scenario `name` on every architecture and requires every
/// needle in each output.
fn checkBoth(a: std.mem.Allocator, io: std.Io, comptime name: []const u8, plan: scenario_mod.Plan, needles: []const []const u8) !void {
    return checkBothOn(a, io, &archs, name, plan, needles);
}

/// checkBothOn is `checkBoth` over an explicit architecture list, so a scenario
/// with an architecture-specific payload can narrow the set.
fn checkBothOn(a: std.mem.Allocator, io: std.Io, arches: []const Arch, comptime name: []const u8, plan: scenario_mod.Plan, needles: []const []const u8) !void {
    for (arches) |arch| {
        const out = try boot(a, io, arch, prog(arch, name), plan);
        defer a.free(out);
        for (needles) |needle| {
            if (std.mem.indexOf(u8, out, needle) == null) {
                std.debug.print("checkBoth arch={s} missing \"{s}\":\n{s}\n", .{ @tagName(arch), needle, out });
            }
            try std.testing.expect(std.mem.indexOf(u8, out, needle) != null);
        }
    }
}

/// checkBothCores is `checkBoth` with `cores` harts brought online, so a test
/// can exercise secondary-core bringup and cross-core wake.
fn checkBothCores(a: std.mem.Allocator, io: std.Io, comptime name: []const u8, plan: scenario_mod.Plan, cores: u32, needles: []const []const u8) !void {
    for (archs) |arch| {
        const out = try bootCores(a, io, arch, prog(arch, name), plan, cores);
        defer a.free(out);
        for (needles) |needle| {
            if (std.mem.indexOf(u8, out, needle) == null) {
                std.debug.print("checkBothCores arch={s} missing \"{s}\":\n{s}\n", .{ @tagName(arch), needle, out });
            }
            try std.testing.expect(std.mem.indexOf(u8, out, needle) != null);
        }
    }
}

/// pageFaultStatus is the kernel's exit status for a page fault on `arch`:
/// riscv reports a store page fault (15), amd64 reports #PF (14).
fn pageFaultStatus(arch: Arch) u64 {
    return switch (arch) {
        .riscv64 => 0xf,
        .amd64 => 0xe,
        .arm64 => 0x24,
    };
}

/// checkBothFault is `checkBoth` for a scenario whose expected status is the
/// machine's page-fault cause.
fn checkBothFault(a: std.mem.Allocator, io: std.Io, comptime name: []const u8, plan: scenario_mod.Plan) !void {
    for (archs) |arch| {
        const out = try boot(a, io, arch, prog(arch, name), plan);
        defer a.free(out);
        const needle = try std.fmt.allocPrint(a, "env status = 0x{x}", .{pageFaultStatus(arch)});
        defer a.free(needle);
        if (std.mem.indexOf(u8, out, needle) == null) {
            std.debug.print("checkBothFault arch={s} missing \"{s}\":\n{s}\n", .{ @tagName(arch), needle, out });
        }
        try std.testing.expect(std.mem.indexOf(u8, out, needle) != null);
    }
}

/// checkBothProgram is `checkBoth` for a program the boot runs as PID 1
/// directly.
fn checkBothProgram(a: std.mem.Allocator, io: std.Io, comptime name: []const u8, needles: []const []const u8) !void {
    for (archs) |arch| {
        const out = try bootProgram(a, io, arch, prog(arch, name));
        defer a.free(out);
        for (needles) |needle| {
            if (std.mem.indexOf(u8, out, needle) == null) {
                std.debug.print("checkBothProgram arch={s} missing \"{s}\":\n{s}\n", .{ @tagName(arch), needle, out });
            }
            try std.testing.expect(std.mem.indexOf(u8, out, needle) != null);
        }
    }
}

/// checkOne runs the scenario `name` on `arch` alone, for the programs that are
/// still architecture-specific.
fn checkOne(a: std.mem.Allocator, io: std.Io, arch: Arch, comptime name: []const u8, plan: scenario_mod.Plan, needles: []const []const u8) !void {
    const program = prog(arch, name);
    const out = try boot(a, io, arch, program, plan);
    defer a.free(out);
    for (needles) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, out, needle) != null);
    }
}

test "boot ramTop matches QEMU pc memory layout" {
    // QEMU's pc machine keeps RAM below the 3..4 GiB PCI hole until the
    // machine reaches 3.5 GiB; only then does the excess move above 4 GiB.
    try std.testing.expectEqual(@as(u64, 3 << 30), boot_mod.ramTop(.amd64, 3 << 30));
    try std.testing.expectEqual(@as(u64, 3400 << 20), boot_mod.ramTop(.amd64, 3400 << 20));
    try std.testing.expectEqual(@as(u64, (4 << 30) + (512 << 20)), boot_mod.ramTop(.amd64, 3584 << 20));
    try std.testing.expectEqual(@as(u64, 5 << 30), boot_mod.ramTop(.amd64, 4 << 30));
    try std.testing.expectEqual(@as(u64, (0x8000_0000) + (512 << 20)), boot_mod.ramTop(.riscv64, 512 << 20));

    const a = std.testing.allocator;
    var thread = std.mem.zeroes(mach.amd64.Thread);
    const base = launch_mod.Image{
        .thread = std.mem.asBytes(&thread),
        .mounts = &.{},
    };
    const below_split = try boot_mod.withBootConfig(a, base, .{ .high_scratch_bytes = 1 << 30 });
    defer a.free(below_split.mounts);
    try std.testing.expectError(error.ProgramTooLarge, boot_mod.createBootImage(kernelFor(.amd64), below_split, .{
        .arch = .amd64,
        .ram_bytes = 3200 << 20,
    }));
    const split = try boot_mod.withBootConfig(a, base, .{ .high_scratch_bytes = 1 << 30 });
    defer a.free(split.mounts);
    _ = try boot_mod.createBootImage(kernelFor(.amd64), split, .{
        .arch = .amd64,
        .ram_bytes = 4 << 30,
    });
}

test "image encode round trips seeded payload bytes" {
    const a = std.testing.allocator;
    const thread = [_]u8{ 1, 2, 3, 4 };
    const payload = "seed bytes";
    var mounts = [_]launch_mod.Mount{
        .{ .dst = 0x1_0000_0000, .len = 1, .protect = .{ .read = true, .write = false, .execute = true }, .src = .{ .seeded = .{ .phys = 0x2_0000_0000, .data = payload } } },
        .{ .dst = 0x1_0000_1000, .len = 1, .src = .{ .fill = .{ .byte = 0x5a } } },
    };
    const img = launch_mod.Image{ .thread = &thread, .mounts = &mounts };

    const blob = try launch_mod.encode(a, img);
    defer a.free(blob);
    var decoded_mounts: [2]launch_mod.Mount = undefined;
    const decoded = try launch_mod.decode(a, blob, &decoded_mounts);
    try std.testing.expectEqualSlices(u8, &thread, decoded.thread);
    try std.testing.expectEqual(@as(usize, 2), decoded.mounts.len);
    try std.testing.expectEqualStrings(payload, decoded.mounts[0].src.seeded.data);
    try std.testing.expectEqual(@as(u64, 0x2_0000_0000), decoded.mounts[0].src.seeded.phys);
    try std.testing.expectEqual(@as(u8, 0x5a), decoded.mounts[1].src.fill.byte);

    // The layout-only encoding used by the boot descriptor keeps the mounts
    // but omits the payload.
    const layout = try launch_mod.encodeLayout(a, img);
    defer a.free(layout);
    var layout_mounts: [2]launch_mod.Mount = undefined;
    const layout_img = try launch_mod.decode(a, layout, &layout_mounts);
    try std.testing.expectEqual(@as(usize, 0), layout_img.mounts[0].src.seeded.data.len);
    try std.testing.expectEqual(@as(u8, 0x5a), layout_img.mounts[1].src.fill.byte);
}

test "createBootImage sizes the first process's memory" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // `prog14` is PID 1 directly. It maps the memory capability the boot
    // granted, verifies the window is at least 32 MiB of the fixed arena, and
    // exits 0x77.
    try checkBothProgram(a, io, "prog14", &.{ "ok", "init status = 0x77" });
}

test "prog1: two environments synchronize on a shared page" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // Role 0 waits for the cell; role 1 writes it and notifies.
    try checkBoth(a, io, "prog1", twoEnv(0, 1), &.{"env status = 0xfeed"});
}

test "prog1: two environments synchronize with a second hart online" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // The scenario schedules both environments on core 0 under one core, and
    // on cores 0 and 1 under two; the two-core case exercises secondary bringup
    // and cross-core notify/wake.
    try checkBothCores(a, io, "prog1", twoEnv(0, 1), 2, &.{"env status = 0xfeed"});
}

test "prog2: the std.Io futex pair synchronizes two environments" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // The same roles through `std.Io`'s futex wrappers instead of the raw
    // syscalls, so the user interface is exercised end to end.
    try checkBoth(a, io, "prog2", twoEnv(0, 1), &.{"env status = 0xfeed"});
}

test "prog11: a wake through the capability service releases a raw waiter" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // The notifier wakes through the kernel's capability service instead of the
    // raw NOTIFY, so its child environment needs a capability server of its own.
    try checkBoth(a, io, "prog11", twoEnv(0, 1), &.{"env status = 0xfeed"});
}

test "prog12: a forwarded ecall is answered by the parent" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // The child makes an ordinary ecall, checks the `op + a0` the parent
    // answers with, and exits 0x5a only when it matched. The parent owns that
    // EXIT too: it records the status and destroys the child. The child is not
    // awaited, because its EXIT is itself a forwarded ecall.
    const plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_ecall, .wait_mask = 0 };
    try checkBoth(a, io, "prog12", plan, &.{"env status = 0x5a"});
}

test "prog13: linuxemu runs a Linux guest" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // `prog13` is linuxemu: it creates a child environment, loads an embedded
    // Linux ELF into it, and emulates the guest's syscalls. The guest writes to
    // its stdout (which linuxemu forwards to the console), maps a page, reads
    // the clock, and exits 0. A DynMem heap and a console are its resources.
    const plan = scenario_mod.Plan{
        .num_envs = 1,
        .flags = scenario_mod.Plan.flag_mem | scenario_mod.Plan.flag_console | scenario_mod.Plan.flag_random,
        .wait_mask = 1,
    };
    try checkBothOn(a, io, &linux_archs, "prog13", plan, &.{
        "linuxemu: hello from linux",
        "linuxemu: io_uring ENOSYS ok",
        "linuxemu: rseq ok",
        "linuxemu: copy_file_range EBADF ok",
        "linuxemu: ioctl ENOTTY ok",
        "linuxemu: fcntl ok",
        "linuxemu: mmap hint ok",
        "linuxemu: munmap hint ok",
        "linuxemu: mmap slab reuse ok",
        "linuxemu: mremap ok",
        "linuxemu: clone futex ok",
        "linuxemu: done",
        "env status = 0x0",
    });
}

test "prog26: load and save round-trip an identity" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_mem };
    try checkBoth(a, io, "prog26", plan, &.{"env status = 0x99"});
}

test "prog5: the hosted DynMem service backs the allocator" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // Role 2 allocates a page, writes inside it, and exits with the byte it
    // wrote. The DynMem server runs in `testinit`: it mints over its own
    // scratch and reseals the capability for the child.
    var plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_mem };
    plan.roles[0] = 2;
    try checkBoth(a, io, "prog5", plan, &.{"env status = 0x1"});
}

test "prog3: the hosted clock answers a sleep" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // prog3 asks the clock service directly: read, sleep one microsecond, exit
    // with the time it woke at. `testinit` advances the clock to the earliest
    // deadline, so the answer is the deterministic 1000ns.
    const plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_time };
    try checkBoth(a, io, "prog3", plan, &.{"env status = 0x3e8"});
}

test "prog4: the Io clock serves a futex timeout" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // The same clock through `std.Io`: the futex word never changes, so only
    // the deadline ends the wait.
    const plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_time };
    try checkBoth(a, io, "prog4", plan, &.{"env status = 0x3e8"});
}

test "prog5 role 6: resize grows the block in place" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_mem };
    plan.roles[0] = 6;
    try checkBoth(a, io, "prog5", plan, &.{"env status = 0x77"});
}

test "prog5 role 7: remap relocates and preserves contents" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_mem };
    plan.roles[0] = 7;
    try checkBoth(a, io, "prog5", plan, &.{"env status = 0x88"});
}

test "prog5 role 3: free unmounts the block" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // After `free` the pages are unmounted, so the store faults: the kernel
    // halts the environment with the trap cause (15 is a store page fault).
    var plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_mem };
    plan.roles[0] = 3;
    try checkBothFault(a, io, "prog5", plan);
}

test "prog5 role 0: a write before the mapping faults" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_mem };
    plan.roles[0] = 0;
    try checkBothFault(a, io, "prog5", plan);
}

test "prog5 role 1: a write after the mapping faults" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_mem };
    plan.roles[0] = 1;
    try checkBothFault(a, io, "prog5", plan);
}

test "prog10: a notify wakes only the environment watching the address" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // Three environments: two park on different words of the shared page with
    // AWAIT_2, and the third writes one word and notifies it once. Only the
    // watcher of that word may wake, so the other stays parked. The plan waits
    // only for the two environments expected to halt, and the run ends when a
    // pass makes no progress.
    var plan = scenario_mod.Plan{ .num_envs = 3, .flags = scenario_mod.Plan.flag_shared, .wait_mask = 0x6 };
    plan.roles[0] = 1; // watches B
    plan.roles[1] = 0; // watches A
    plan.roles[2] = 2; // writes A and notifies
    try checkBoth(a, io, "prog10", plan, &.{"env status = 0xa0"});
}

test "prog7: the console server writes the UART" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // Role 0 prints one formatted line to stderr. The console server runs in
    // `testinit` and writes the real UART the boot mapped in.
    const plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_console };
    try checkBoth(a, io, "prog7", plan, &.{"hello 7"});
}

test "prog8 role 0: two fibers released one word at a time" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // Two fibers park on different words of the shared page; the scripted host
    // writes release each. A word written before the fiber parks still reads as
    // changed, so both finish.
    var plan = scenario_mod.Plan{
        .num_envs = 1,
        .flags = scenario_mod.Plan.flag_mem | scenario_mod.Plan.flag_shared,
        .num_actions = 2,
    };
    plan.roles[0] = 0;
    plan.actions[0] = .{ .kind = scenario_mod.action_write, .offset = 0, .value = 1 };
    plan.actions[1] = .{ .kind = scenario_mod.action_write, .offset = 4, .value = 1 };
    try checkBoth(a, io, "prog8", plan, &.{"env status = 0x2"});
}

test "prog8 role 1: one wake releases every fiber on the word" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // Three fibers park on one word; one write and notify releases all of them.
    var plan = scenario_mod.Plan{
        .num_envs = 1,
        .flags = scenario_mod.Plan.flag_mem | scenario_mod.Plan.flag_shared,
        .num_actions = 1,
    };
    plan.roles[0] = 1;
    plan.actions[0] = .{ .kind = scenario_mod.action_write, .offset = 0, .value = 1 };
    try checkBoth(a, io, "prog8", plan, &.{"env status = 0x3"});
}

test "prog9: fiber futex timeouts share the hosted clock" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // Two fibers each wait with a deadline on a word that never changes, so
    // only the clock ends them. It needs DynMem for the fiber stacks and the
    // clock service, and uses an address above the DynMem region for the pipe.
    var plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_mem | scenario_mod.Plan.flag_time | scenario_mod.Plan.flag_shared };
    plan.time_pipe = 0x1_0002_0000;
    try checkBoth(a, io, "prog9", plan, &.{"env status = 0x2"});
}

test "prog16: std.Io random draws from the seeded entropy service" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // The first process seeds the entropy pool from `launch.Handoff.entropy`
    // and serves this pipe; a zero draw would mean the service never ran.
    const plan = scenario_mod.Plan{ .num_envs = 1, .flags = scenario_mod.Plan.flag_random, .wait_mask = 1 };
    try checkBoth(a, io, "prog16", plan, &.{"env status = 0x99"});
}

test "prog19: two environments speak virtio over shared memory" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // Role 0 is a virtio device and role 1 its driver; both live in the dnu
    // kernel and share a multi-page region that holds the split ring and every
    // buffer. QEMU never sees a device.
    var plan = scenario_mod.Plan{
        .num_envs = 2,
        .flags = scenario_mod.Plan.flag_shared | scenario_mod.Plan.flag_console,
        .shared_addr = 0x3_0000_0000,
        .shared_pages = 256,
        .wait_mask = 0x3,
    };
    plan.roles[0] = 0;
    plan.roles[1] = 1;
    try checkBoth(a, io, "prog19", plan, &.{ "virtio driver: 4096 messages ok", "vring ok", "dev done" });
}

test "prog20: two environments speak virtio-fs over shared memory" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // Role 0 is the virtio-fs device (the `Server` over an in-memory service)
    // and role 1 the driver (the `Client`). The ring and every buffer live in
    // the shared region, so QEMU never sees a device; the driver waits on the
    // used word with futexes and the device polls, yielding a timeslice each
    // pass. QEMU is required: the harness fails without it.
    var plan = scenario_mod.Plan{
        .num_envs = 2,
        .flags = scenario_mod.Plan.flag_shared | scenario_mod.Plan.flag_console,
        .shared_addr = 0x3_0000_0000,
        .shared_pages = 16,
        .wait_mask = 0x3,
    };
    plan.roles[0] = 0;
    plan.roles[1] = 1;
    try checkBoth(a, io, "prog20", plan, &.{ "virtiofs driver: ok", "virtiofs dev done" });
}

/// gpaSlice views the shared RAM at a guest physical address.
fn gpaSlice(ram: []u8, ram_base: u64, gpa: u64) []u8 {
    return ram[@intCast(gpa - ram_base)..];
}

test "prog17: a host-served virtio ring moves data through QEMU" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // The host lays a split ring into the scenario region, boots prog17 as PID
    // 1 with that RAM shared, and serves the ring from its own mapping of the
    // file. Every message crosses the QEMU boundary. amd64 is KVM-accelerated
    // on this host, so the transaction is fast enough to run here.
    const arch: Arch = .amd64;
    const cfg = boot_mod.archConfig(.amd64);

    const num: u16 = 64;
    const req_len: u32 = 256;
    const resp_len: u32 = 16;
    const messages: u32 = 256;
    const delta: i64 = @as(i64, @intCast(cfg.scenario_addr)) - @as(i64, @intCast(contract.scenario_va));
    const ring_off: u32 = contract.header_bytes;
    const ring_bytes: u32 = @intCast(std.mem.alignForward(usize, virtio.Queue.size(num), 16));
    const buf_off: u32 = ring_off + ring_bytes;
    const blob_len: u32 = buf_off + num * (req_len + resp_len);

    // The scenario blob is the contract plus the ring and the slot buffers.
    const blob = try a.alloc(u8, blob_len);
    defer a.free(blob);
    @memset(blob, 0);
    const c: *contract.Config = @ptrCast(@alignCast(blob.ptr));
    c.* = .{
        .num = num,
        .req_len = req_len,
        .resp_len = resp_len,
        .messages = messages,
        .ring_off = ring_off,
        .buf_off = buf_off,
        .delta = delta,
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The RAM file QEMU maps MAP_SHARED and the host maps too.
    const ram_bytes: u64 = 256 << 20;
    {
        var f = try tmp.dir.createFile(io, "ram.bin", .{ .truncate = true });
        defer f.close(io);
        try f.setLength(io, ram_bytes);
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "ram.bin", &path_buf);
    const ram_path = try a.dupe(u8, path_buf[0..path_len]);
    defer a.free(ram_path);

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const image = try boot_mod.createBootImage(kernelFor(arch), try imageFromProgram(arena_state.allocator(), arch, prog(arch, "prog17"), blob, ram_bytes), .{
        .ram_bytes = ram_bytes,
        .arch = bootArchOf(arch),
        .shared_ram = ram_path,
    });
    const argv = try image.qemuArgs(arena_state.allocator(), tmp.dir, io, try qemuExe(arena_state.allocator(), arch));

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    errdefer child.kill(io);

    const ram_file = try tmp.dir.openFile(io, "ram.bin", .{ .mode = .read_write });
    defer ram_file.close(io);
    const ram = std.posix.mmap(null, @intCast(ram_bytes), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, ram_file.handle, 0) catch return error.MmapFailed;
    defer std.posix.munmap(ram);

    // The ring and the done word as the host sees them.
    const ring = gpaSlice(ram, cfg.ram_base, cfg.scenario_addr + @as(u64, ring_off))[0..virtio.Queue.size(num)];
    var device = try virtio.Device.attach(ring, num, 0);
    const done: *u32 = @ptrCast(@alignCast(gpaSlice(ram, cfg.ram_base, cfg.scenario_addr + @as(u64, @offsetOf(contract.Config, "done"))).ptr));

    // Serve until the guest says every response checked, or time runs out.
    const start = std.Io.Timestamp.now(io, .awake);
    while (@atomicLoad(u32, done, .acquire) == 0 and start.untilNow(io, .awake).nanoseconds < 30_000_000_000) {
        while (device.popAvail()) |head| {
            const req = device.descAt(head);
            const resp = device.descAt(req.next);
            const body = gpaSlice(ram, cfg.ram_base, req.addr)[0..req.len];
            const out = gpaSlice(ram, cfg.ram_base, resp.addr)[0..resp.len];
            std.mem.writeInt(u32, out[0..4], std.mem.readInt(u32, body[0..4], .little), .little);
            std.mem.writeInt(u32, out[4..8], contract.checksum(body), .little);
            device.pushUsed(head, resp.len);
        }
    }
    if (@atomicLoad(u32, done, .acquire) == 0) {
        child.kill(io);
        _ = child.wait(io) catch {};
        return error.DeviceTimeout;
    }
    const term = try child.wait(io);
    try std.testing.expect(switch (term) {
        .exited => |code| code == 0,
        else => false,
    });
}

/// bootArchOf maps the harness's `Arch` to the boot package's.
fn bootArchOf(arch: Arch) boot_mod.Arch {
    return switch (arch) {
        .riscv64 => .riscv64,
        .amd64 => .amd64,
        .arm64 => .arm64,
    };
}

/// bootRaw boots `program` as PID 1 with a raw `scenario` blob and QEMU's
/// `extra_args`, capturing the serial output. It is `bootProgram` with the
/// scenario and args a device test needs.
fn bootRaw(a: std.mem.Allocator, io: std.Io, arch: Arch, program: []const u8, scenario: []const u8, extra_args: []const []const u8) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    _ = try tmp.dir.writeFile(io, .{ .sub_path = "serial.txt", .data = "" });
    var serial_buf: [std.fs.max_path_bytes]u8 = undefined;
    const serial_len = try tmp.dir.realPathFile(io, "serial.txt", &serial_buf);
    const serial_path = try a.dupe(u8, serial_buf[0..serial_len]);
    defer a.free(serial_path);
    const serial_arg = try std.fmt.allocPrint(a, "file:{s}", .{serial_path});
    defer a.free(serial_arg);

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const image = try boot_mod.createBootImage(kernelFor(arch), try imageFromProgram(arena_state.allocator(), arch, program, scenario, boot_mod.default_ram), .{
        .serial = serial_arg,
        .arch = bootArchOf(arch),
        .extra_args = extra_args,
    });
    const argv = try image.qemuArgs(arena_state.allocator(), tmp.dir, io, try qemuExe(arena_state.allocator(), arch));

    const result = std.process.run(a, io, .{
        .argv = argv,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .boot } },
    }) catch |err| {
        const read = tmp.dir.readFileAlloc(io, "serial.txt", a, .unlimited) catch null;
        if (read) |o| {
            std.debug.print("bootRaw arch={s} error {s}:\n{s}\n", .{ @tagName(arch), @errorName(err), o });
            a.free(o);
        }
        return err;
    };
    defer a.free(result.stderr);
    if (tmp.dir.readFileAlloc(io, "serial.txt", a, .unlimited)) |out| {
        a.free(result.stdout);
        return out;
    } else |_| {
        return result.stdout;
    }
}

test "prog18: a real QEMU virtio-blk device reads and writes the ring" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // The `virt` machine exposes virtio-mmio devices; the boot maps that window
    // into PID 1, and prog18 finds the block device, reads sector 0, and writes
    // sector 1. The host checks both ends: the driver's own read of the pattern
    // and the host's read of the file after QEMU exits.
    for ([_]Arch{ .riscv64, .arm64 }) |arch| {
        const arch_cfg = boot_mod.archConfig(bootArchOf(arch));

        var disk_tmp = std.testing.tmpDir(.{});
        defer disk_tmp.cleanup();
        const disk_bytes: usize = 1 << 20;
        const disk = try a.alloc(u8, disk_bytes);
        defer a.free(disk);
        @memset(disk, 0);
        for (disk[0..512], 0..) |*b, i| b.* = @truncate(i);
        try disk_tmp.dir.writeFile(io, .{ .sub_path = "disk.img", .data = disk });
        var disk_buf: [std.fs.max_path_bytes]u8 = undefined;
        const disk_len = try disk_tmp.dir.realPathFile(io, "disk.img", &disk_buf);
        const drive = try std.fmt.allocPrint(a, "if=none,file={s},format=raw,id=blk0", .{disk_buf[0..disk_len]});
        defer a.free(drive);

        // The scenario is just the contract, so the guest learns `delta`.
        var scenario: [contract.header_bytes]u8 align(4096) = @splat(0);
        const sc: *contract.Config = @ptrCast(@alignCast(&scenario));
        sc.* = .{
            .num = 0,
            .req_len = 0,
            .resp_len = 0,
            .messages = 0,
            .ring_off = 0,
            .buf_off = 0,
            .delta = @as(i64, @intCast(arch_cfg.scenario_addr)) - @as(i64, @intCast(contract.scenario_va)),
        };

        const extra = [_][]const u8{
            "-global", "virtio-mmio.force-legacy=false",
            "-drive",  drive,
            "-device", "virtio-blk-device,drive=blk0",
        };
        const out = try bootRaw(a, io, arch, prog(arch, "prog18"), &scenario, &extra);
        defer a.free(out);
        if (std.mem.indexOf(u8, out, "virtio blk ok") == null) {
            std.debug.print("prog18 arch={s} output:\n{s}\n", .{ @tagName(arch), out });
        }
        try std.testing.expect(std.mem.indexOf(u8, out, "virtio blk ok") != null);

        // The guest's write must have reached the file.
        const readback = try disk_tmp.dir.readFileAlloc(io, "disk.img", a, .unlimited);
        defer a.free(readback);
        try std.testing.expectEqual(disk_bytes, readback.len);
        for (readback[512..1024], 512..) |b, i| {
            try std.testing.expectEqual(@as(u8, @truncate(i ^ 0xa5)), b);
        }
        try std.testing.expectEqualStrings("unaligned", readback[1024 + 100 ..][0..9]);
    }
}
