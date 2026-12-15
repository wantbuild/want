//! pingpong_ncore measures the multicore ring ping-pong workload booted by the
//! real kernel under QEMU. PID 1 (`testinit`) creates eight environments, one
//! on each of eight cores, and a message travels around a ring of one-slot
//! shared-memory queues from role 0 through every role and back.
//!
//! The host times the complete QEMU boot and run, checks that all eight
//! identities exited cleanly, and reports the wall time per ring hop. Run it
//! with `zig build dnu-bench` (or `zig build pingpong_ncore-bench` for just
//! this one). The benchmark always builds ReleaseFast, and the guest program
//! is built into the embedded user-guest images used by the dnu integration
//! harness.

const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");

const boot_mod = @import("dnu/boot");
const launch_mod = @import("dnu/launch");
const scenario_mod = @import("dnu/scenario");
const boot_image = @import("boot_image");
const testinit_image = @import("testinit_image");
const user_guest = @import("user_guest");
const boot_image_amd64 = @import("boot_image_amd64");
const testinit_image_amd64 = @import("testinit_image_amd64");
const user_guest_amd64 = @import("user_guest_amd64");
const boot_image_arm64 = @import("boot_image_arm64");
const testinit_image_arm64 = @import("testinit_image_arm64");
const user_guest_arm64 = @import("user_guest_arm64");
const elf_mod = @import("elf");
const mach = @import("dnu/mach");

/// ring_size and laps must match `testdata/prog22.zig`.
const ring_size: u32 = 8;
const laps: u32 = 65_000;

const page_bytes: u64 = 4096;
const scenario_va: u64 = 0x6_0000_0000;
const stack_top: u64 = 0x2_0000_0000;
const stack_pages: u64 = 2048;
const cfg_va: u64 = 0x5_0000_0000;
const scenario_max: u64 = 8 << 20;

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const alloc = gpa_state.allocator();

    const rt = try zio.Runtime.init(alloc, .{
        .executors = .auto,
    });
    defer rt.deinit();
    const io = rt.io();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var random_bytes: [8]u8 = undefined;
    std.Io.random(io, &random_bytes);
    var suffix_buf: [16]u8 = undefined;
    const suffix = std.base64.url_safe_no_pad.Encoder.encode(&suffix_buf, &random_bytes);
    const tmp_path = try std.fmt.allocPrint(arena, "/tmp/dnu-pingpong-ncore-{s}", .{suffix});
    var tmp = std.Io.Dir.cwd().createDirPathOpen(io, tmp_path, .{
        .open_options = .{ .iterate = true },
    }) catch |err| {
        std.debug.print("pingpong: cannot create temp dir {s}: {s}\n", .{ tmp_path, @errorName(err) });
        return err;
    };
    defer {
        tmp.close(io);
        std.Io.Dir.cwd().deleteTree(io, tmp_path) catch {};
    }

    const arch = nativeArch();
    const accelerated = boot_mod.kvmAvailable(io);
    const plan = scenarioPlan();
    const scenario = try scenarioBlob(arena, nativeGuest("prog22"), plan);
    const image = try imageFromProgram(arena, nativeTestinit(), scenario);
    const serial_arg = try std.fmt.allocPrint(arena, "file:{s}/serial.txt", .{tmp_path});
    const boot_image_obj = try boot_mod.createBootImage(nativeKernel(), image, .{
        .arch = arch,
        .serial = serial_arg,
        .cores = ring_size,
        .ram_bytes = boot_mod.default_ram,
    });
    const qemu = try qemuExe(arena, arch);
    const argv = try boot_image_obj.qemuArgs(arena, tmp, io, qemu);

    const result = std.process.run(alloc, io, .{
        .argv = argv,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .boot } },
    }) catch |err| {
        const serial = readSerial(alloc, io, tmp);
        std.debug.print("pingpong_ncore: qemu failed ({s}):\n{s}\n", .{ @errorName(err), serial });
        if (serial.len != 0) alloc.free(serial);
        return err;
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("pingpong_ncore: qemu exit {d}, stderr:\n{s}\n", .{ code, result.stderr });
            return error.QemuFailed;
        },
        else => {
            std.debug.print("pingpong_ncore: qemu term {any}, stderr:\n{s}\n", .{ result.term, result.stderr });
            return error.QemuFailed;
        },
    }

    const serial = readSerial(alloc, io, tmp);
    defer alloc.free(serial);
    const ok = "env status = 0x0";
    if (countOccurrences(serial, ok) < ring_size) {
        std.debug.print("pingpong_ncore: all {d} identities did not exit cleanly:\n{s}\n", .{ ring_size, serial });
        return error.BenchFailed;
    }

    const timing = parseTiming(serial, "pingpong_ncore") orelse {
        std.debug.print("pingpong_ncore: no timing line in output:\n{s}\n", .{serial});
        return error.BenchFailed;
    };
    const hops = laps * ring_size;
    const ticks = timing.end - timing.start;
    const ms = ticksToMs(io, ticks, arch, accelerated);
    const us_per_hop = ms * 1000.0 / @as(f64, @floatFromInt(hops));
    std.debug.print("pingpong_ncore ({d} cores) qemu [native {s}, {s}, {s}]\n", .{ ring_size, @tagName(arch), if (accelerated) "kvm" else "tcg", @tagName(builtin.mode) });
    std.debug.print("  {d} laps / {d} hops   {d:.1} ms guest   {d:.2} us/hop   ({d} ticks)\n", .{ laps, hops, ms, us_per_hop, ticks });
}

fn scenarioPlan() scenario_mod.Plan {
    var plan = scenario_mod.Plan{
        .num_envs = ring_size,
        .flags = scenario_mod.Plan.flag_shared | scenario_mod.Plan.flag_console,
    };
    var i: usize = 0;
    while (i < ring_size) : (i += 1) plan.roles[i] = i;
    return plan;
}

fn hostTsc() u64 {
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile (
            \\ rdtsc
            \\ shlq $32, %%rdx
            \\ orq %%rdx, %%rax
            : [v] "={rax}" (-> u64),
            :
            : .{ .rdx = true }),
        else => 0,
    };
}

fn hostTscHz(io: std.Io) f64 {
    var best: f64 = 0;
    for (0..3) |_| {
        const t0 = hostTsc();
        const n0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
        var n1 = n0;
        while (n1 - n0 < 20_000_000) n1 = std.Io.Timestamp.now(io, .awake).nanoseconds;
        const t1 = hostTsc();
        const hz = @as(f64, @floatFromInt(t1 - t0)) * 1e9 / @as(f64, @floatFromInt(n1 - n0));
        if (hz > best) best = hz;
    }
    return best;
}

fn ticksToMs(io: std.Io, ticks: u64, arch: boot_mod.Arch, accelerated: bool) f64 {
    return switch (arch) {
        .amd64 => if (accelerated)
            @as(f64, @floatFromInt(ticks)) * 1000.0 / hostTscHz(io)
        else
            @as(f64, @floatFromInt(ticks)) / 1_000_000.0,
        .riscv64 => @as(f64, @floatFromInt(ticks)) / 10_000.0,
        .arm64 => @as(f64, @floatFromInt(ticks)) / 1_000_000.0,
    };
}

const Timing = struct { start: u64, end: u64 };

fn parseTiming(serial: []const u8, label: []const u8) ?Timing {
    const at = std.mem.indexOf(u8, serial, label) orelse return null;
    const tail = serial[at + label.len ..];
    const start = parseU64After(tail, "start=") orelse return null;
    const end = parseU64After(tail, "end=") orelse return null;
    return .{ .start = start, .end = end };
}

fn parseU64After(text: []const u8, key: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, text, key) orelse return null;
    const rest = text[at + key.len ..];
    var n: usize = 0;
    while (n < rest.len and rest[n] >= '0' and rest[n] <= '9') : (n += 1) {}
    if (n == 0) return null;
    return std.fmt.parseInt(u64, rest[0..n], 10) catch null;
}

fn readSerial(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) []u8 {
    return dir.readFileAlloc(io, "serial.txt", alloc, .unlimited) catch alloc.alloc(u8, 0) catch unreachable;
}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |at| {
        n += 1;
        i = at + needle.len;
    }
    return n;
}

fn nativeArch() boot_mod.Arch {
    return switch (builtin.cpu.arch) {
        .x86_64 => .amd64,
        .aarch64 => .arm64,
        .riscv64 => .riscv64,
        else => @compileError("pingpong: no native boot architecture"),
    };
}

fn nativeKernel() []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => boot_image_amd64.elf,
        .aarch64 => boot_image_arm64.elf,
        .riscv64 => boot_image.elf,
        else => @compileError("pingpong: no native boot kernel"),
    };
}

fn nativeTestinit() []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => testinit_image_amd64.elf,
        .aarch64 => testinit_image_arm64.elf,
        .riscv64 => testinit_image.elf,
        else => @compileError("pingpong: no native testinit"),
    };
}

fn nativeGuest(comptime name: []const u8) []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => @field(user_guest_amd64, name),
        .aarch64 => @field(user_guest_arm64, name),
        .riscv64 => @field(user_guest, name),
        else => @compileError("pingpong: no native guest"),
    };
}

fn qemuExe(a: std.mem.Allocator, arch: boot_mod.Arch) ![]const u8 {
    const name = switch (arch) {
        .amd64 => "qemu-system-x86_64",
        .arm64 => "qemu-system-aarch64",
        .riscv64 => "qemu-system-riscv64",
    };
    if (std.c.getenv("WANT_QEMU")) |dir| {
        return std.fs.path.join(a, &.{ std.mem.span(dir), name });
    }
    return a.dupe(u8, name);
}

fn scenarioBlob(a: std.mem.Allocator, elf: []const u8, plan: scenario_mod.Plan) ![]u8 {
    const blob = try a.alloc(u8, scenario_mod.blob_off + elf.len);
    @memset(blob, 0);
    const p: *scenario_mod.Plan = @ptrCast(@alignCast(blob.ptr));
    p.* = plan;
    @memcpy(blob[scenario_mod.blob_off..][0..elf.len], elf);
    return blob;
}

fn imageFromProgram(a: std.mem.Allocator, elf_bytes: []const u8, scenario: ?[]const u8) !launch_mod.Image {
    const arch = nativeArch();
    const parsed = try elf_mod.parse(a, elf_bytes);
    const cfg = boot_mod.archConfig(arch);

    var blob: std.ArrayListUnmanaged(u8) = .empty;
    var mounts: std.ArrayListUnmanaged(launch_mod.Mount) = .empty;
    const Patch = struct { slot: usize, off: u64, len: u64 };
    var patches: std.ArrayListUnmanaged(Patch) = .empty;

    for (parsed.segments) |seg| {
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
        try mounts.append(a, .{ .dst = scenario_va, .len = @intCast(scenario_max / page_bytes), .src = .{ .seeded = .{ .phys = cfg.scenario_addr, .data = s } } });
    }

    const stack_len = stack_pages * page_bytes;
    try mounts.append(a, .{ .dst = stack_top - stack_len, .len = @intCast(stack_len / page_bytes), .src = .{ .fill = .{ .byte = 0 } } });
    try mounts.append(a, .{ .dst = boot_mod.memory_va, .len = boot_mod.memory_pages, .src = .{ .cap_mem = .{ .max_len = launch_mod.memory_slots } } });
    try mounts.append(a, .{ .dst = boot_mod.compute_va, .len = boot_mod.compute_pages, .src = .{ .cap_compute = .{ .max_len = boot_mod.compute_slots } } });
    try mounts.append(a, .{ .dst = boot_mod.ptt_va, .len = boot_mod.ptt_run_pages, .src = .{ .cap_ptt = .{ .max_len = boot_mod.ptt_slots } } });
    try mounts.append(a, .{ .dst = cfg_va, .len = 0, .src = .handoff });

    const image_bytes = std.mem.alignForward(u64, blob.items.len, page_bytes);
    const reserve: u64 = if (arch == .amd64) 4 << 20 else 0;
    const image_addr = cfg.ram_base + boot_mod.default_ram - reserve - image_bytes;
    for (patches.items) |p| {
        const bytes = blob.items[@intCast(p.off)..][0..@intCast(p.len)];
        mounts.items[p.slot].src = .{ .seeded = .{ .phys = image_addr + p.off, .data = bytes } };
    }

    const thread_bytes: []const u8 = switch (arch) {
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
        .thread = thread_bytes,
        .mounts = mounts.items,
    };
}

fn padTo(blob: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, align_to: u64) !void {
    const want = std.mem.alignForward(u64, blob.items.len, align_to);
    if (want > blob.items.len) try blob.appendNTimes(a, 0, @intCast(want - blob.items.len));
}
