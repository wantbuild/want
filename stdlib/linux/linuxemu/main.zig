//! main is linuxemu built as the sandbox root: a dnu program the QEMU sandbox
//! boots as PID 1. Unlike the scenario form (which a dnu parent hands a
//! `user.Config`), the sandbox root gets the raw boot handoff and an opaque
//! config blob mapped into its address space at the scenario region.
//!
//! The config names the guest ELF (by path in the mounted filesystem), its
//! argv/env, and the service queue the want process serves from outside QEMU.
//! The queue lives in the same scenario blob, so it is already mapped here;
//! linuxemu builds the `svc.fs` client over the queue bytes, loads the guest
//! ELF through it, and hands the emulator the image.
//!
//! This is the ABI `stdlib/linux` (Spore) produces and `src/sandbox` carries
//! through as the boot scenario. Nothing about the Linux program is compiled
//! into this image: the sandbox decides it.

const std = @import("std");
const user = @import("dnu/user");
const svc = @import("dnu/svc");
const fs = svc.fs;
const linuxemu = @import("linuxemu");


pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// scenario_va is where the boot maps the host's scenario blob; it is fixed by
/// the boot and shared by both guest architectures.
const scenario_va: u64 = 0x6_0000_0000;
/// mem_va is where the sandbox root maps the memory capability the boot grants,
/// below the guest's mmap region (0x7f00_0000_0000) and above its stack
/// (0x2_0000_0000). The emulator allocates the guest's backing pages from it.
const mem_va: u64 = 0x7_0000_0000;
/// max_args bounds the argv/env list the config may name.
const max_args = 32;

/// magic identifies a sandbox config, so a stale or misloaded blob is caught.
pub const magic: u32 = 0x584e4253; // "SBNX"

/// Config is the fixed-layout sandbox config at the start of the scenario
/// region. Every offset is relative to `scenario_va`. `stdlib/linux` marshals
/// this exact layout.
pub const Config = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    /// guest_path is where the guest ELF sits in the mounted filesystem.
    guest_path_off: u32,
    guest_path_len: u32,
    /// argv/env are NUL-separated string lists.
    argv_off: u32,
    argv_len: u32,
    env_off: u32,
    env_len: u32,
    /// fs_queue/net_queue are service queue windows within the scenario region.
    fs_queue_off: u32,
    fs_queue_len: u32,
    net_queue_off: u32,
    net_queue_len: u32,
};

fn main(init: user.Init) !void {
    const boot_cfg = init.boot orelse user.exit(0xee);
    const caps = init.caps orelse user.exit(0xee);

    const cfg: *const Config = @ptrFromInt(scenario_va);
    if (cfg.magic != magic) user.exit(0xb0);

    // Map the memory capability the boot granted and back the guest's pages
    // from it. The mapping is identity, so a pointer into the window is also
    // the address `mint_space` names.
    const me = caps.whoami(init.io) catch user.exit(0xa1);
    const scratch_len = caps.mount(init.io, me.cap, .{ .start = mem_va, .log_size = 0 }, boot_cfg.memory, std.math.maxInt(u64)) catch user.exit(0xa1);
    var fba = std.heap.FixedBufferAllocator.init((@as([*]u8, @ptrFromInt(mem_va)))[0..@intCast(scratch_len)]);


    // The filesystem queue, if the sandbox mapped one. The guest ELF is read
    // through it, so a sandbox with no filesystem cannot start.
    if (cfg.fs_queue_len == 0) user.exit(0xee);
    const queue = (@as([*]u8, @ptrFromInt(scenario_va + cfg.fs_queue_off)))[0..@intCast(cfg.fs_queue_len)];
    var fs_client = fs.Client.init(queue) catch user.exit(0xee);
    const guest_path = str(cfg.guest_path_off, cfg.guest_path_len);
    const guest = loadGuest(&fs_client, init.io, guest_path, fba.allocator()) catch user.exit(0xbd);

    var argv_buf: [max_args][]const u8 = undefined;
    var env_buf: [max_args][]const u8 = undefined;
    const argv = splitList(&argv_buf, cfg.argv_off, cfg.argv_len);
    const env = splitList(&env_buf, cfg.env_off, cfg.env_len);

    // Capture the guest's stdout/stderr and write it to the filesystem as
    // /console.log, so the run's output tree carries whatever the guest said
    // (there is no console device on the sandbox root).
    var console = std.Io.Writer.Allocating.init(fba.allocator());
    var linux = linuxemu.Linux.init(
        caps,
        init.io,
        fba.allocator(),
        &console.writer,
        &fs_client,
        .{ .seed = linuxemu.seedFromEntropy(boot_cfg.entropy) },
    );
    const status = linux.runCapture(guest, argv, env) catch user.exit(0xfd);
    const captured = console.written();
    if (captured.len > 0) {
        const fd = fs_client.open(init.io, "/console.log", fs.O.WRONLY | fs.O.CREAT);
        if (fd >= 0) {
            var off: usize = 0;
            while (off < captured.len) {
                const n = @min(captured.len - off, svc.fs.data_max);
                const w = fs_client.write(init.io, fd, captured[off..][0..n]);
                if (w <= 0) break;
                off += @intCast(w);
            }
            _ = fs_client.close(init.io, fd);
        }
    }
    user.exit(status);
}

/// str is the bytes of a config window.
fn str(off: u32, len: u32) []const u8 {
    return (@as([*]const u8, @ptrFromInt(scenario_va + off)))[0..@intCast(len)];
}

/// splitList turns a NUL-separated window into a slice of its non-empty
/// strings. The returned slices point into the scenario blob, which outlives
/// the program.
fn splitList(out: *[max_args][]const u8, off: u32, len: u32) []const []const u8 {
    if (len == 0) return &.{};
    const buf = str(off, len);
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, buf, 0);
    while (it.next()) |s| {
        if (s.len == 0) continue;
        if (n == out.len) break;
        out[n] = s;
        n += 1;
    }
    return out[0..n];
}

/// loadGuest reads the guest ELF at `path` through the filesystem service. It
/// stats the file for its size and reads it in service-sized chunks.
fn loadGuest(f: *fs.Client, io: std.Io, path: []const u8, alloc: std.mem.Allocator) ![]u8 {
    const fd = f.open(io, path, fs.O.RDONLY);
    if (fd < 0) return error.OpenFailed;
    defer _ = f.close(io, fd);

    if (f.fstat(io, fd) < 0) return error.StatFailed;
    var st: fs.Stat = undefined;
    const reply = f.reply();
    if (reply.len < @sizeOf(fs.Stat)) return error.StatFailed;
    @memcpy(std.mem.asBytes(&st), reply[0..@sizeOf(fs.Stat)]);

    const size: usize = @intCast(st.size);
    const buf = try alloc.alloc(u8, size);
    var off: usize = 0;
    while (off < size) {
        const want: u32 = @intCast(@min(size - off, fs.data_max));
        const n = f.pread(io, fd, off, want);
        if (n <= 0) return error.ReadFailed;
        const bytes = f.reply();
        @memcpy(buf[off .. off + bytes.len], bytes);
        off += bytes.len;
    }
    return buf;
}

comptime {
    user.entrypointBoot(&main);
}
