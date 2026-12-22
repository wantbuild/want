//! boot measures the latency to boot a dnu usermode guest, both directly under
//! KVM and through QEMU, and the latency to reach a Linux user-mode program
//! hosted by dnu's linuxemu. Each iteration performs a complete fresh boot
//! (guest RAM, boot image, kernel/VMM setup, guest run, result capture), so
//! the numbers are directly comparable to the usermode VM executor's work.
//!
//! Run with `zig build boot-bench` (or as part of `zig build dnu-bench`). The
//! benchmark always builds ReleaseFast.

const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");

const boot_mod = @import("dnu/boot");
const launch_mod = @import("dnu/launch");
const mach = @import("dnu/mach");
const virtiofs = @import("dnu/svc").virtiofs;
const elf_mod = @import("elf");
const kvm = @import("kvm");
const guests = @import("bench_boot_guests");
const linuxemu_testdata = @import("linuxemu_testdata");
const boot_image_amd64 = @import("boot_image_amd64");

const page_bytes: u64 = 4096;
const scenario_va: u64 = 0x6_0000_0000;
const stack_top: u64 = 0x2_0000_0000;
const stack_len: u64 = 8 << 20;
const dnu_fs_off: u32 = 1048576;

const Backend = enum { kvm, qemu };
const Guest = enum { dnu, linux };

const ConfigV1 = extern struct {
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

const Patch = struct { slot: usize, off: u64, len: u64 };

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const alloc = gpa_state.allocator();

    const rt = try zio.Runtime.init(alloc, .{ .executors = .auto });
    defer rt.deinit();
    const io = rt.io();

    if (!kvm.supportsGuest(.amd64)) {
        std.debug.print("boot: requires linux x86_64\n", .{});
        return;
    }

    const kvm_ok = kvm.availableFor(io, .amd64);
    if (!hasQemu(io)) {
        std.debug.print("boot: qemu-system-x86_64 not found (searched WANT_QEMU and PATH)\n", .{});
        return error.QemuNotFound;
    }

    std.debug.print("boot benchmark [x86_64, {s}]\n", .{@tagName(builtin.mode)});
    std.debug.print("  {s:<26} {s:>10} {s:>10} {s:>10} {s:>10}\n", .{ "case", "min us", "median us", "mean us", "runs" });

    if (kvm_ok) {
        try measure(io, alloc, .dnu, .kvm, 20);
        try measure(io, alloc, .dnu, .qemu, 5);
        try measure(io, alloc, .linux, .kvm, 15);
        try measure(io, alloc, .linux, .qemu, 5);
    } else {
        std.debug.print("  KVM unavailable; skipping direct KVM runs\n", .{});
        try measure(io, alloc, .dnu, .qemu, 5);
        try measure(io, alloc, .linux, .qemu, 5);
    }
}

fn measure(io: std.Io, alloc: std.mem.Allocator, guest: Guest, backend: Backend, runs: usize) !void {
    var samples: std.ArrayListUnmanaged(u64) = .empty;
    defer samples.deinit(alloc);
    try samples.ensureTotalCapacity(alloc, runs);

    // One warm-up iteration keeps first-touch page faults and lazy runtime
    // initialization out of the measured samples.
    try runOnce(io, alloc, guest, backend);

    for (0..runs) |_| {
        const t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
        try runOnce(io, alloc, guest, backend);
        const t1 = std.Io.Timestamp.now(io, .awake).nanoseconds;
        try samples.append(alloc, @intCast(@max(@as(i96, 0), t1 - t0)));
    }
    std.mem.sort(u64, samples.items, {}, std.sort.asc(u64));
    const min = samples.items[0];
    const median = samples.items[samples.items.len / 2];
    var sum: u64 = 0;
    for (samples.items) |s| sum +|= s;
    const mean = sum / samples.items.len;
    var label_buf: [64]u8 = undefined;
    const label = try std.fmt.bufPrint(&label_buf, "{s} usermode / {s}", .{
        if (guest == .dnu) "dnu" else "linux",
        @tagName(backend),
    });
    std.debug.print("  {s:<26} {d:>10.1} {d:>10.1} {d:>10.1} {d:>10}\n", .{
        label,
        @as(f64, @floatFromInt(min)) / 1000.0,
        @as(f64, @floatFromInt(median)) / 1000.0,
        @as(f64, @floatFromInt(mean)) / 1000.0,
        runs,
    });
}

fn runOnce(io: std.Io, backing: std.mem.Allocator, guest: Guest, backend: Backend) !void {
    var arena_state = std.heap.ArenaAllocator.init(backing);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var random_bytes: [8]u8 = undefined;
    std.Io.random(io, &random_bytes);
    var suffix_buf: [16]u8 = undefined;
    const suffix = std.base64.url_safe_no_pad.Encoder.encode(&suffix_buf, &random_bytes);
    const tmp_path = try std.fmt.allocPrint(a, "/dev/shm/dnu-boot-bench-{s}", .{suffix});
    var tmp = try std.Io.Dir.cwd().createDirPathOpen(io, tmp_path, .{ .open_options = .{ .iterate = true } });
    defer {
        tmp.close(io);
        std.Io.Dir.cwd().deleteTree(io, tmp_path) catch {};
    }

    const ram_bytes: u64 = 512 << 20;
    const cfg = boot_mod.archConfig(.amd64);
    const reserve: u64 = 4 << 20;
    const ram_top = boot_mod.ramTop(.amd64, ram_bytes);

    // Shared guest RAM: the host serves any device regions in place and QEMU
    // maps the same object as its memory backend.
    const ram_fd = std.posix.memfd_create("dnu-bench-ram", 0) catch return error.MmapFailed;
    defer _ = std.os.linux.close(ram_fd);
    if (std.posix.errno(std.os.linux.ftruncate(ram_fd, @intCast(ram_bytes))) != .SUCCESS) return error.MmapFailed;
    const ram = std.posix.mmap(
        null,
        @intCast(ram_bytes),
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        ram_fd,
        0,
    ) catch return error.MmapFailed;
    defer std.posix.munmap(ram);
    const ram_path = try std.fmt.allocPrint(a, "/proc/{d}/fd/{d}", .{ std.os.linux.getpid(), ram_fd });

    var image_blob: std.ArrayListUnmanaged(u8) = .empty;
    var mounts: std.ArrayListUnmanaged(launch_mod.Mount) = .empty;
    var patches: std.ArrayListUnmanaged(Patch) = .empty;

    const root_elf: []const u8 = switch (guest) {
        .dnu => guests.dnu_amd64,
        .linux => linuxemu_testdata.linuxemu_amd64,
    };
    const entry = try addElf(a, root_elf, &image_blob, &mounts, &patches);

    var dev_phys: u64 = 0;
    var linux_mem: ?virtiofs.Memory = null;
    if (guest == .linux) {
        linux_mem = try virtiofs.Memory.init(a);
        try linux_mem.?.putFile("/app", guests.linux_amd64);
        const config = try sandboxConfig(a, "/app", &.{"app"}, &.{});
        try mounts.append(a, .{
            .dst = scenario_va,
            .len = 1,
            .src = .{ .seeded = .{ .phys = cfg.scenario_addr, .data = config } },
        });
        dev_phys = std.mem.alignForward(u64, cfg.scenario_addr + page_bytes, page_bytes);
        const dev_pages: u32 = @intCast((virtiofs.Layout.total + page_bytes - 1) / page_bytes);
        if (dev_phys + @as(u64, dev_pages) * page_bytes > cfg.arena_start) return error.ScenarioTooLarge;
        try mounts.append(a, .{
            .dst = scenario_va + dnu_fs_off,
            .len = dev_pages,
            .src = .{ .dev_virtio = .{ .phys = dev_phys, .pages = dev_pages } },
        });
    }
    try mounts.append(a, .{
        .dst = stack_top - stack_len,
        .len = @intCast(stack_len / page_bytes),
        .src = .{ .fill = .{ .byte = 0 } },
    });

    while (image_blob.items.len % page_bytes != 0) try image_blob.append(a, 0);
    const image_bytes: u64 = @intCast(image_blob.items.len);
    const image_addr = ram_top - reserve - image_bytes;
    for (patches.items) |p| {
        const bytes = image_blob.items[@intCast(p.off)..][0..@intCast(p.len)];
        mounts.items[p.slot].src = .{ .seeded = .{ .phys = image_addr + p.off, .data = bytes } };
    }

    const scratch_bytes: u64 = blk: {
        const max_end: u64 = 3 << 30;
        const end = @min(image_addr, max_end);
        if (end <= cfg.arena_start) return error.ProgramTooLarge;
        break :blk end - cfg.arena_start;
    };
    const high_scratch_bytes: u64 = 0;

    const t = try a.create(mach.amd64.Thread);
    t.* = .{};
    mach.amd64.setEntry(t, entry, stack_top, boot_mod.handoff_va, 0, 0);
    const base = launch_mod.Image{
        .thread = std.mem.asBytes(t),
        .mounts = mounts.items,
    };
    const configured = try boot_mod.withBootConfig(a, base, .{
        .scratch_bytes = scratch_bytes,
        .high_scratch_bytes = high_scratch_bytes,
        .entropy = 0x9e37_79b9_7f4a_7c15,
        .cores = 1,
        .result_phys = if (backend == .kvm) ram_top - 4096 else 0,
    });
    const user_image = try boot_mod.userImage(a, .amd64, configured, boot_mod.handoff_va);

    var server: ?virtiofs.Server = null;
    if (linux_mem) |*mem| {
        const region = ram[@intCast(dev_phys - cfg.ram_base)..][0..virtiofs.Layout.total];
        server = try virtiofs.Server.initInRam(
            mem.service(),
            virtiofs.Layout.ring(region),
            virtiofs.Layout.num,
            ram,
            cfg.ram_base,
        );
    }
    var stop = std.atomic.Value(bool).init(false);
    var fs_thread: ?std.Thread = null;
    const FsThread = struct {
        fn run(thread_io: std.Io, srv: *virtiofs.Server, stop_flag: *std.atomic.Value(bool)) void {
            var spins: u32 = 0;
            while (!stop_flag.load(.acquire)) {
                var served = false;
                while (srv.tryServeOne(thread_io)) served = true;
                if (served) {
                    spins = 0;
                    continue;
                }
                if (spins < 200_000) {
                    spins += 1;
                    std.atomic.spinLoopHint();
                    continue;
                }
                std.Io.sleep(thread_io, std.Io.Duration.fromMicroseconds(50), .awake) catch return;
                spins = 0;
            }
        }
    };
    if (server) |*srv| fs_thread = try std.Thread.spawn(.{}, FsThread.run, .{ io, srv, &stop });
    defer {
        stop.store(true, .release);
        if (fs_thread) |th| th.join();
    }

    const serial: []const u8 = switch (backend) {
        .kvm => blk: {
            var bk = try kvm.Boot.init(a, io, ram, ram_bytes, .{ .cores = 1 });
            defer bk.deinit();
            const boot_entry = try bk.loadElf(boot_image_amd64.elf, true);
            const plan = try launch_mod.encodeLayout(a, user_image);
            try bk.writePhys(cfg.plan_addr, plan);
            for (user_image.mounts) |m| switch (m.src) {
                .seeded => |s| try bk.writePhys(s.phys, s.data),
                else => {},
            };
            try bk.start(boot_entry);
            var serial_buf: std.ArrayListUnmanaged(u8) = .empty;
            const result = try bk.run(&serial_buf);
            if (!result.powered_off) return error.BootFailed;
            break :blk serial_buf.items;
        },
        .qemu => blk: {
            try tmp.writeFile(io, .{ .sub_path = "serial.log", .data = "" });
            var serial_buf_path: [std.fs.max_path_bytes]u8 = undefined;
            const serial_len = try tmp.realPathFile(io, "serial.log", &serial_buf_path);
            const serial_arg = try std.fmt.allocPrint(a, "file:{s}", .{serial_buf_path[0..serial_len]});

            const boot_image = try boot_mod.createBootImage(boot_image_amd64.elf, user_image, .{
                .arch = .amd64,
                .ram_bytes = ram_bytes,
                .serial = serial_arg,
                .shared_ram = ram_path,
                .cores = 1,
            });
            const argv = try boot_image.qemuArgs(a, tmp, io, try qemuExe(a));
            var child = try std.process.spawn(io, .{
                .argv = argv,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            });
            errdefer child.kill(io);
            const term = try child.wait(io);
            switch (term) {
                .exited => |code| if (code != 0) return error.QemuFailed,
                else => return error.QemuFailed,
            }
            const wire = try tmp.readFileAlloc(io, "serial.log", a, .unlimited);
            break :blk wire;
        },
    };

    stop.store(true, .release);
    if (fs_thread) |th| {
        th.join();
        fs_thread = null;
    }

    if (std.mem.indexOf(u8, serial, "init status = 0x0") == null) {
        std.debug.print("boot: guest failed ({s}/{s}), serial:\n{s}\n", .{ @tagName(guest), @tagName(backend), serial[0..@min(serial.len, 4096)] });
        return error.GuestFailed;
    }
    if (guest == .linux) {
        // The Linux guest's output is written to /console.log through the
        // in-memory virtio-fs service, proving it reached Linux user mode and
        // exited.
        const mem = &linux_mem.?;
        const console = mem.getFile("/console.log") orelse return error.GuestFailed;
        if (std.mem.indexOf(u8, console, "linux up") == null) return error.GuestFailed;
    }
}

fn addElf(
    a: std.mem.Allocator,
    bytes: []const u8,
    blob: *std.ArrayListUnmanaged(u8),
    mounts: *std.ArrayListUnmanaged(launch_mod.Mount),
    patches: *std.ArrayListUnmanaged(Patch),
) !u64 {
    const image = try elf_mod.parse(a, bytes);
    defer a.free(image.segments);
    for (image.segments) |seg| {
        const head = seg.vaddr & (page_bytes - 1);
        const dst = seg.vaddr - head;
        while (blob.items.len % page_bytes != 0) try blob.append(a, 0);
        const blob_off: u64 = @intCast(blob.items.len);
        try blob.appendNTimes(a, 0, @intCast(head));
        try blob.appendSlice(a, seg.bytes(bytes));
        const total = std.mem.alignForward(u64, head + seg.memsz, page_bytes);
        try blob.appendNTimes(a, 0, @intCast(total - head - seg.filesz));
        try mounts.append(a, .{
            .dst = dst,
            .len = @intCast(total / page_bytes),
            .src = .{ .mem = .{ .phys = blob_off } },
        });
        try patches.append(a, .{
            .slot = mounts.items.len - 1,
            .off = blob_off,
            .len = total,
        });
    }
    return image.entry;
}

fn sandboxConfig(a: std.mem.Allocator, guest_path: []const u8, argv: []const []const u8, env: []const []const u8) ![]u8 {
    const header_len: u32 = @sizeOf(ConfigV1);
    const path_len: u32 = @intCast(guest_path.len);
    var argv_buf: std.ArrayList(u8) = .empty;
    defer argv_buf.deinit(a);
    for (argv) |arg| {
        try argv_buf.appendSlice(a, arg);
        try argv_buf.append(a, 0);
    }
    var env_buf: std.ArrayList(u8) = .empty;
    defer env_buf.deinit(a);
    for (env) |entry| {
        try env_buf.appendSlice(a, entry);
        try env_buf.append(a, 0);
    }
    const argv_off: u32 = header_len + path_len;
    const env_off: u32 = argv_off + @as(u32, @intCast(argv_buf.items.len));
    const header = ConfigV1{
        .magic = 0x584e4253,
        .version = 1,
        .guest_path_off = header_len,
        .guest_path_len = path_len,
        .argv_off = argv_off,
        .argv_len = @intCast(argv_buf.items.len),
        .env_off = env_off,
        .env_len = @intCast(env_buf.items.len),
        .fs_queue_off = dnu_fs_off,
        .fs_queue_len = @intCast(virtiofs.Layout.total),
        .net_queue_off = 0,
        .net_queue_len = 0,
    };
    var cfg: std.ArrayList(u8) = .empty;
    errdefer cfg.deinit(a);
    try cfg.appendSlice(a, std.mem.asBytes(&header));
    try cfg.appendSlice(a, guest_path);
    try cfg.appendSlice(a, argv_buf.items);
    try cfg.appendSlice(a, env_buf.items);
    return cfg.toOwnedSlice(a);
}

fn hasQemu(io: std.Io) bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe: []const u8 = if (std.c.getenv("WANT_QEMU")) |dir|
        std.fmt.bufPrint(&path_buf, "{s}/qemu-system-x86_64", .{std.mem.span(dir)}) catch return false
    else
        "qemu-system-x86_64";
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

fn qemuExe(a: std.mem.Allocator) ![]const u8 {
    if (std.c.getenv("WANT_QEMU")) |dir| {
        return std.fmt.allocPrint(a, "{s}/qemu-system-x86_64", .{std.mem.span(dir)});
    }
    return a.dupe(u8, "qemu-system-x86_64");
}
