//! main is linuxemu built as the sandbox root: a dnu program the QEMU sandbox
//! boots as PID 1. Unlike the scenario form (which a dnu parent hands a
//! `user.Config`), the sandbox root gets the raw boot handoff and an opaque
//! config blob mapped into its address space at the scenario region.
//!
//! The config names the guest ELF (by path in the mounted filesystem), its
//! argv/env, and the virtio-fs mount the want process serves from outside QEMU.
//! The mount lives in the same scenario blob, so it is already mapped here;
//! linuxemu builds the virtio-fs driver over the mount bytes, loads the guest
//! ELF through the POSIX adapter on top of it, and hands the emulator the image.
//!
//! This is the ABI `stdlib/linux` (Spore) produces and `src/sandbox` carries
//! through as the boot scenario. Nothing about the Linux program is compiled
//! into this image: the sandbox decides it.

const std = @import("std");
const launch = @import("dnu/launch");
const user = @import("dnu/user");
const svc = @import("dnu/svc");
const virtiofs = svc.virtiofs;
const virtio = @import("dnu/dev").virtio;
const linuxemu = @import("linuxemu");
const posix = linuxemu.posix;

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
    const mem_mount = launch.findSource(boot_cfg, .cap_mem) orelse user.exit(0xef);
    const mem_region = @as([*]const u8, @ptrFromInt(mem_mount.dst))[0 .. @as(usize, mem_mount.len) * 4096];
    const ptt_mount = launch.findSource(boot_cfg, .cap_ptt) orelse user.exit(0xef);
    const ptt_region = @as([*]const u8, @ptrFromInt(ptt_mount.dst))[0 .. @as(usize, ptt_mount.len) * 4096];
    const scratch_len = user.mountMemory(caps, init.io, me.cap, launch.runTokens(mem_region), launch.runTokens(ptt_region), mem_va) catch user.exit(0xa1);
    var pool = Pool.init((@as([*]u8, @ptrFromInt(mem_va)))[0..@intCast(scratch_len)]);

    // The filesystem is a virtio-fs device the sandbox host serves over this
    // region. The host is a separate process, so the driver polls the used
    // ring instead of parking on a futex the device cannot reach.
    if (cfg.fs_queue_len == 0) user.exit(0xee);
    const region = (@as([*]u8, @ptrFromInt(scenario_va + cfg.fs_queue_off)))[0..@intCast(cfg.fs_queue_len)];
    const queue = virtio.Queue.init(virtiofs.Layout.ring(region), virtiofs.Layout.num) catch user.exit(0xee);
    const phys = scenario_va + cfg.fs_queue_off;
    var vfs = virtiofs.Client.init(
        queue,
        virtiofs.Layout.req(region),
        virtiofs.Layout.resp(region),
        virtiofs.Layout.reqAddr(phys),
        virtiofs.Layout.respAddr(phys),
    );
    vfs.same_process = false;
    vfs.start(init.io) catch user.exit(0xee);
    var fs_client = posix.Client.init(pool.allocator(), init.io, &vfs) catch user.exit(0xee);
    const guest_path = str(cfg.guest_path_off, cfg.guest_path_len);
    var argv_buf: [max_args][]const u8 = undefined;
    var env_buf: [max_args][]const u8 = undefined;
    const argv = splitList(&argv_buf, cfg.argv_off, cfg.argv_len);
    const env = splitList(&env_buf, cfg.env_off, cfg.env_len);

    // Capture the guest's stdout/stderr and write it to the filesystem as
    // /console.log, so the run's output tree carries whatever the guest said
    // (there is no console device on the sandbox root).
    var console = std.Io.Writer.Allocating.init(pool.allocator());
    var linux = linuxemu.Linux.init(
        caps,
        init.io,
        pool.allocator(),
        &console.writer,
        &fs_client,
        .{ .seed = linuxemu.seedFromEntropy(boot_cfg.entropy) },
    );
    linux.guest_path = guest_path;
    const status = linux.runPath(guest_path, argv, env) catch user.exit(0xfd);
    const captured = console.written();
    if (captured.len > 0) {
        const fd = fs_client.open(init.io, posix.at_fdcwd, "/console.log", posix.O.WRONLY | posix.O.CREAT);
        if (fd >= 0) {
            var off: usize = 0;
            while (off < captured.len) {
                const n = @min(captured.len - off, fs_client.bulkBuffer().len);
                @memcpy(fs_client.bulkBuffer()[0..n], captured[off..][0..n]);
                const w = fs_client.writeBulk(init.io, fd, @intCast(n));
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

/// Pool is a page-granular free-list allocator over the boot memory window.
/// linuxemu's guest pages come from it, so a `munmap` that frees a run returns
/// it for reuse. A plain `FixedBufferAllocator` would leak every freed run, and
/// a long compile would exhaust the window.
const Pool = struct {
    base: [*]u8,
    len: usize,
    bump: usize = 0,
    freelist: [max_order]?[*]u8 = @splat(null),

    const page: usize = 4096;
    /// max_order covers 2^22 pages (16 GiB); the boot window is far smaller.
    const max_order: usize = 22;

    fn init(mem: []u8) Pool {
        return .{ .base = mem.ptr, .len = mem.len };
    }

    fn allocator(self: *Pool) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// allocExact carves `len` bytes (rounded to a page) off the bump cursor,
    /// without the power-of-two rounding the free-list allocator uses. It is
    /// for a one-shot buffer that is never freed; rounding a multi-hundred-MiB
    /// ELF up a size class would waste more than the window can spare.
    fn allocExact(self: *Pool, len: usize) ?[]u8 {
        const bytes = std.mem.alignForward(usize, len, page);
        if (self.bump + bytes > self.len) return null;
        const p = self.base + self.bump;
        self.bump += bytes;
        return p[0..len];
    }

    /// order rounds `len` up to a power-of-two count of pages.
    fn order(len: usize) usize {
        var pages = (len + page - 1) / page;
        if (pages == 0) pages = 1;
        var o: usize = 0;
        var p: usize = 1;
        while (p < pages) : (o += 1) p <<= 1;
        return o;
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self: *Pool = @ptrCast(@alignCast(ctx));
        if (alignment.toByteUnits() > page) return null;
        const o = order(len);
        if (o >= max_order) return null;
        if (self.freelist[o]) |p| {
            self.freelist[o] = @as(*?[*]u8, @ptrCast(@alignCast(p))).*;
            return p;
        }
        const bytes = (@as(usize, 1) << @intCast(o)) * page;
        if (self.bump + bytes > self.len) return null;
        const p = self.base + self.bump;
        self.bump += bytes;
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;
        if (memory.len == 0) return;
        const self: *Pool = @ptrCast(@alignCast(ctx));
        const o = order(memory.len);
        if (o >= max_order) return;
        const p: [*]u8 = memory.ptr;
        @as(*?[*]u8, @ptrCast(@alignCast(p))).* = self.freelist[o];
        self.freelist[o] = p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ctx;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return false;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        _ = ctx;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return null;
    }
};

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

comptime {
    user.entrypointBoot(&main);
}
