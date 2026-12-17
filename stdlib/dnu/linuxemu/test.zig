//! Linux syscall corpus tests. Each test boots the real linuxemu payload as
//! the root process under the dnu amd64 boot image, serves its virtio-fs mount
//! from an in-memory filesystem over shared RAM, and checks that a corpus
//! Linux ELF exits with status 0.
//!
//! The test imports only dnu packages plus the generated `linuxemu_testdata`
//! module (the boot kernel, linuxemu payload, and corpus ELFs built from this
//! directory's testdata).

const std = @import("std");
const builtin = @import("builtin");
const boot_mod = @import("dnu/boot");
const launch_mod = @import("dnu/launch");
const mach = @import("dnu/mach");
const svc = @import("dnu/svc");
const virtiofs = svc.virtiofs;
const testdata = @import("linuxemu_testdata");

const scenario_va: u64 = 0x6_0000_0000;
const stack_top: u64 = 0x2_0000_0000;
const stack_len: u64 = 8 << 20;
const dnu_fs_off: u32 = 1048576;
const ram_bytes: u64 = 512 << 20;
const scratch_bytes: u64 = 256 << 20;
const image_reserve: u64 = 4 << 20;
const page_bytes: u64 = 4096;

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

const Patch = struct { slot: usize, off: u64, len: u64 };

fn readInt(comptime T: type, buf: []const u8, off: usize) T {
    return std.mem.readInt(T, buf[off..][0..@sizeOf(T)], .little);
}

/// addElfImage maps the ELF64 PT_LOAD segments into the boot image's memory
/// blob, recording where each seeded segment lands so it can be patched to its
/// physical address once the full image size is known.
fn addElfImage(
    a: std.mem.Allocator,
    elf: []const u8,
    blob: *std.ArrayListUnmanaged(u8),
    mounts: *std.ArrayListUnmanaged(launch_mod.Mount),
    patches: *std.ArrayListUnmanaged(Patch),
) !u64 {
    if (elf.len < 64 or !std.mem.eql(u8, elf[0..4], "\x7fELF") or elf[4] != 2 or elf[5] != 1)
        return error.InvalidElf;
    const entry = readInt(u64, elf, 24);
    const phoff = readInt(u64, elf, 32);
    const phentsize = readInt(u16, elf, 54);
    const phnum = readInt(u16, elf, 56);
    var i: usize = 0;
    while (i < phnum) : (i += 1) {
        const off: usize = @intCast(phoff + @as(u64, i) * phentsize);
        if (off + phentsize > elf.len) return error.InvalidElf;
        if (readInt(u32, elf, off) != 1) continue; // PT_LOAD
        const file_off = readInt(u64, elf, off + 8);
        const vaddr = readInt(u64, elf, off + 16);
        const filesz = readInt(u64, elf, off + 32);
        const memsz = readInt(u64, elf, off + 40);
        if (filesz > memsz or file_off + filesz > elf.len) return error.InvalidElf;

        const head = vaddr & (page_bytes - 1);
        const dst = vaddr - head;
        while (blob.items.len % page_bytes != 0) try blob.append(a, 0);
        const blob_off: u64 = @intCast(blob.items.len);
        try blob.appendNTimes(a, 0, @intCast(head));
        try blob.appendSlice(a, elf[@intCast(file_off)..][0..@intCast(filesz)]);
        const total = std.mem.alignForward(u64, head + memsz, page_bytes);
        try blob.appendNTimes(a, 0, @intCast(total - head - filesz));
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
    return entry;
}

fn qemuExe(a: std.mem.Allocator) ![]const u8 {
    if (std.c.getenv("WANT_QEMU")) |dir| {
        return std.fmt.allocPrint(a, "{s}/qemu-system-x86_64", .{std.mem.span(dir)});
    }
    return a.dupe(u8, "qemu-system-x86_64");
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

fn runCorpus(
    io: std.Io,
    backing: std.mem.Allocator,
    tmp: std.Io.Dir,
    corpus_name: []const u8,
    guest_elf: []const u8,
) !void {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (!hasQemu(io)) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(backing);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const cfg = boot_mod.archConfig(.amd64);
    const dev_phys = std.mem.alignForward(u64, cfg.scenario_addr + page_bytes, page_bytes);
    const dev_pages: u32 = @intCast((virtiofs.Layout.total + page_bytes - 1) / page_bytes);

    // Back guest RAM with a file both QEMU and the test map shared. The ram is
    // created before boot.createBootImage so QEMU can open the path.
    {
        var ram_file = try tmp.createFile(io, "ram.bin", .{ .truncate = true });
        defer ram_file.close(io);
        try ram_file.setLength(io, ram_bytes);
    }
    var ram_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ram_path_len = try tmp.realPathFile(io, "ram.bin", &ram_path_buf);
    const ram_path = try a.dupe(u8, ram_path_buf[0..ram_path_len]);

    try tmp.writeFile(io, .{ .sub_path = "serial.log", .data = "" });
    var serial_buf: [std.fs.max_path_bytes]u8 = undefined;
    const serial_len = try tmp.realPathFile(io, "serial.log", &serial_buf);
    const serial_arg = try std.fmt.allocPrint(a, "file:{s}", .{serial_buf[0..serial_len]});

    var corpus_argv: [81][]const u8 = undefined;
    corpus_argv[0] = "app";
    for (corpus_argv[1..]) |*arg| arg.* = "arg";
    const config = try sandboxConfig(a, "/app", &corpus_argv, &.{});
    // Build the linuxemu root image: ELF segments, stack, config, virtio-fs
    // device region, and (via boot.userImage) the handoff capability mounts.
    var image_blob: std.ArrayListUnmanaged(u8) = .empty;
    var mounts: std.ArrayListUnmanaged(launch_mod.Mount) = .empty;
    var patches: std.ArrayListUnmanaged(Patch) = .empty;
    const entry = try addElfImage(a, testdata.linuxemu_amd64, &image_blob, &mounts, &patches);

    try mounts.append(a, .{
        .dst = scenario_va,
        .len = 1,
        .src = .{ .seeded = .{ .phys = cfg.scenario_addr, .data = config } },
    });
    try mounts.append(a, .{
        .dst = scenario_va + dnu_fs_off,
        .len = dev_pages,
        .src = .{ .dev_virtio = .{ .phys = dev_phys, .pages = dev_pages } },
    });
    try mounts.append(a, .{
        .dst = stack_top - stack_len,
        .len = @intCast(stack_len / page_bytes),
        .src = .{ .fill = .{ .byte = 0 } },
    });

    while (image_blob.items.len % page_bytes != 0) try image_blob.append(a, 0);
    const image_bytes: u64 = @intCast(image_blob.items.len);
    const image_addr = cfg.ram_base + ram_bytes - image_reserve - image_bytes;
    for (patches.items) |p| {
        const bytes = image_blob.items[@intCast(p.off)..][0..@intCast(p.len)];
        mounts.items[p.slot].src = .{ .seeded = .{ .phys = image_addr + p.off, .data = bytes } };
    }

    const t = try a.create(mach.amd64.Thread);
    t.* = .{};
    mach.amd64.setEntry(t, entry, stack_top, boot_mod.handoff_va, 0, 0);
    const base = launch_mod.Image{
        .thread = std.mem.asBytes(t),
        .mounts = mounts.items,
    };
    const configured = try boot_mod.withBootConfig(a, base, .{ .scratch_bytes = scratch_bytes });
    const user_image = try boot_mod.userImage(a, .amd64, configured, boot_mod.handoff_va);
    const boot_image = try boot_mod.createBootImage(testdata.boot_kernel_amd64, user_image, .{
        .arch = .amd64,
        .ram_bytes = ram_bytes,
        .serial = serial_arg,
        .shared_ram = ram_path,
        .cores = 4,
    });
    const argv = try boot_image.qemuArgs(a, tmp, io, try qemuExe(a));

    var mem = try virtiofs.Memory.init(a);
    defer mem.deinit();
    try mem.putFile("/app", guest_elf);
    var big: [88301]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate((i *% 31) +% (i >> 8));
    try mem.putFile("/big", &big);

    const ram_file = try tmp.openFile(io, "ram.bin", .{ .mode = .read_write });
    defer ram_file.close(io);
    const ram = std.posix.mmap(null, @intCast(ram_bytes), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, ram_file.handle, 0) catch return error.MmapFailed;
    defer std.posix.munmap(ram);

    const dev_offset: usize = @intCast(dev_phys - cfg.ram_base);
    const region = ram[dev_offset..][0..virtiofs.Layout.total];
    var server = try virtiofs.Server.initInRam(
        mem.service(),
        virtiofs.Layout.ring(region),
        virtiofs.Layout.num,
        ram,
        cfg.ram_base,
    );

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    errdefer child.kill(io);

    const start = std.Io.Timestamp.now(io, .awake);
    var done = false;
    var iterations: usize = 0;
    while (!done) {
        var served = false;
        while (server.tryServeOne(io)) served = true;
        iterations += 1;
        if (iterations % 64 == 0 or !served) {
            if (tmp.readFileAlloc(io, "serial.log", a, .unlimited)) |serial| {
                if (std.mem.indexOf(u8, serial, "init status = ") != null) done = true;
            } else |_| {}
        }
        if (start.untilNow(io, .awake).nanoseconds >= 30_000_000_000) {
            child.kill(io);
            _ = child.wait(io) catch {};
            return error.TestTimeout;
        }
        if (!served) std.Io.sleep(io, std.Io.Duration.fromMicroseconds(50), .awake) catch {};
    }
    const term = try child.wait(io);

    const serial = tmp.readFileAlloc(io, "serial.log", a, .unlimited) catch try a.dupe(u8, "");
    const ok_term = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    const ok_status = std.mem.indexOf(u8, serial, "init status = 0x0") != null;
    if (!ok_term or !ok_status) {
        std.debug.print("linuxemu corpus {s} failed: term={any} serial:\n{s}\n", .{ corpus_name, term, serial });
        if (mem.getFile("/console.log")) |console| {
            std.debug.print("console:\n{s}\n", .{console});
        }
        return error.TestUnexpectedResult;
    }
}

test "linuxemu corpus: core syscalls" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runCorpus(std.testing.io, std.testing.allocator, tmp.dir, "core", testdata.corpus_core);
}

test "linuxemu corpus: filesystem and file mmap" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runCorpus(std.testing.io, std.testing.allocator, tmp.dir, "fs", testdata.corpus_fs);
}

test "linuxemu corpus: threads" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runCorpus(std.testing.io, std.testing.allocator, tmp.dir, "threads", testdata.corpus_threads);
}

test "linuxemu corpus: processes and pipes" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try runCorpus(std.testing.io, std.testing.allocator, tmp.dir, "proc", testdata.corpus_proc);
}
