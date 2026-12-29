//! main is linuxemu built as the sandbox root: a dnu program the QEMU sandbox
//! boots as PID 1. Unlike the scenario form (which a dnu parent hands a
//! `user.Config`), the sandbox root gets the raw boot handoff and an opaque
//! config blob mapped into its address space at the scenario region.
//!
//! The config names the guest ELF (by path in the mounted filesystems), its
//! argv/env, the filesystem mounts, and the path console output is written to.
//! Each mount is a virtio-fs service region the sandbox host serves from
//! outside QEMU. linuxemu builds a driver over each region, routes guest paths
//! by mount prefix, loads the guest ELF through the POSIX adapter, and hands
//! the emulator the image.

const std = @import("std");
const builtin = @import("builtin");
const launch = @import("dnu/launch");
const user = @import("dnu/user");
const svc = @import("dnu/svc");
const virtiofs = svc.virtiofs;
const cap = svc.cap;
const dev = @import("dnu/dev");
const virtio = dev.virtio;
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
/// max_mounts bounds the filesystem mount table the config may name.
const max_mounts = 16;

/// magic identifies a sandbox config, so a stale or misloaded blob is caught.
pub const magic: u32 = 0x584e4253; // "SBNX"

/// ConfigV1 is the legacy single-mount sandbox config. Every offset is
/// relative to `scenario_va`.
pub const ConfigV1 = extern struct {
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
};

/// ConfigV2 is the multi-mount sandbox config: a mount table plus a console
/// output path.
pub const ConfigV2 = extern struct {
    magic: u32 = magic,
    version: u32 = 2,
    guest_path_off: u32,
    guest_path_len: u32,
    argv_off: u32,
    argv_len: u32,
    env_off: u32,
    env_len: u32,
    /// mounts_off/count name the array of ConfigMount records.
    mounts_off: u32,
    mounts_count: u32,
    /// console_off/len name the file the guest console is appended to.
    console_off: u32,
    console_len: u32,
    /// wd_off/len name the guest process's initial working directory.
    wd_off: u32,
    wd_len: u32,
};

/// ConfigMount is one filesystem mount in the version-2 config. The guest
/// mount path is NUL-padded to a fixed width so the config needs no second
/// offset table and stays easy to build from Spore. The service region itself
/// is matched from the launch handoff's virtio-fs tags, in mount order.
pub const ConfigMount = extern struct {
    path: [128]u8,
};

/// mountPath returns the NUL-terminated path of a wire mount record.
fn mountPath(rec: *const ConfigMount) []const u8 {
    const raw: [*]const u8 = @ptrCast(&rec.path);
    var n: usize = 0;
    while (n < rec.path.len and raw[n] != 0) : (n += 1) {}
    return raw[0..n];
}

/// FsService is one mounted filesystem service and its POSIX adapter.
const FsService = struct {
    client: *posix.Client,
};

fn main(init: user.Init) !void {
    const boot_cfg = init.boot orelse user.exit(0xee);
    // linuxemu keeps one asynchronous waitFor per live guest task, so build a
    // capability client large enough for them over the boot's cap pipe. The
    // generic user runtime keeps its smaller table for scenario programs.
    const cap_mount = launch.findTag(boot_cfg, launch.TAG_SVC_CAP) orelse user.exit(0xee);
    const cap_queue = @as([*]u8, @ptrFromInt(cap_mount.dst))[0..svc.kernel.pipe_size];
    const cap_pipe = dev.Pipe.init(cap_queue, &svc.kernel.client_lanes) catch user.exit(0xee);
    var caps_ask = svc.cap.proto.FixedClient(svc.kernel.client_inflight_capacity).initOn(cap_pipe, svc.kernel.cap_ask_base) catch user.exit(0xee);
    var pt_ask = svc.pagetable.proto.FixedClient(svc.kernel.client_inflight_capacity).initOn(cap_pipe, svc.kernel.page_table_ask_base) catch user.exit(0xee);
    var devio_ask = svc.devio.proto.FixedClient(svc.kernel.client_inflight_capacity).initOn(cap_pipe, svc.kernel.devio_ask_base) catch user.exit(0xee);
    var wait_ask = svc.kernel.wait_proto.FixedClient(svc.kernel.client_inflight_capacity).initOn(cap_pipe, svc.kernel.wait_pipe_base + svc.kernel.wait_ask_base) catch user.exit(0xee);
    const watch_view = dev.PipeView{ .pipe = cap_pipe, .lane_offset = svc.kernel.watch_lane_offset };
    var caps_client = svc.kernel.Client.init(caps_ask.service(), pt_ask.service(), devio_ask.service(), wait_ask.service(), cap_pipe.lane(svc.kernel.wait_pipe_base + svc.kernel.wait_notify_lane), watch_view);
    const caps = &caps_client;

    const cfg_magic: *const u32 = @ptrFromInt(scenario_va);
    if (cfg_magic.* != magic) user.exit(0xb0);
    const cfg_version: *const u32 = @ptrFromInt(scenario_va + 4);
    if (cfg_version.* != 1 and cfg_version.* != 2) user.exit(0xb1);
    const cfg_v1: *const ConfigV1 = @ptrCast(&cfg_magic.*);
    const cfg_v2: *const ConfigV2 = @ptrCast(&cfg_magic.*);

    // Map the memory capability the boot granted and back the guest's pages
    // from it. The mapping is identity, so a pointer into the window is also
    // the address `mint_space` names.
    const me = caps.whoami(init.io) catch user.exit(0xa1);
    const mem_mount = launch.findSource(boot_cfg, .cap_mem) orelse user.exit(0xef);
    const mem_region = @as([*]const u8, @ptrFromInt(mem_mount.dst))[0 .. @as(usize, mem_mount.len) * 4096];
    const ptt_mount = launch.findSource(boot_cfg, .cap_ptt) orelse user.exit(0xef);
    const ptt_region = @as([*]const u8, @ptrFromInt(ptt_mount.dst))[0 .. @as(usize, ptt_mount.len) * 4096];
    const compute_mount = launch.findSource(boot_cfg, .cap_compute);
    var compute_tokens: []const svc.cap.Cap.Token = &.{};
    if (compute_mount) |m| {
        const compute_region = @as([*]const u8, @ptrFromInt(m.dst))[0 .. @as(usize, m.len) * 4096];
        compute_tokens = launch.runTokens(compute_region);
    }
    const mem_tokens = launch.runTokens(mem_region);
    const scratch_len = user.mountMemory(caps, init.io, me.cap, mem_tokens, launch.runTokens(ptt_region), boot_cfg.ptt_pages, mem_va) catch user.exit(0xa1);
    // The boot mints an optional high-memory token first (a whole 1 or 2 GiB
    // prefix above the amd64 PCI hole). Its guest mapping starts at mem_va;
    // the low arena's tokens follow it. Split allocators at that boundary so
    // every run stays physically contiguous inside one memory range.
    var high_bytes: u64 = 0;
    if (mem_tokens.len != 0) {
        const first_len = caps.cap.memSize(init.io, mem_tokens[0]) catch 0;
        if (first_len >= (1 << 30) and first_len <= scratch_len) high_bytes = first_len;
    }
    const mem_slice = (@as([*]u8, @ptrFromInt(mem_va)))[0..@intCast(scratch_len)];
    const high_len: usize = @intCast(high_bytes);
    var high_pool = Pool.init(mem_slice[0..high_len]);
    var low_pool = Pool.init(mem_slice[high_len..]);
    var router = MemRouter{ .low = &low_pool, .high = &high_pool, .low_base = mem_va + high_len };
    const alloc = router.allocator();

    // Each mount is a virtio-fs device region the sandbox host serves over the
    // shared RAM, found by the service tag on its handoff mount in task order.
    var regions: [max_mounts]launch.VirtiofsRegion = undefined;
    var region_count: usize = 0;
    for (boot_cfg.mounts.slice()) |m| {
        const r = launch.virtiofsRegion(m) orelse continue;
        if (region_count == regions.len) break;
        regions[region_count] = r;
        region_count += 1;
    }
    const attached = user.virtiofsClient(init.io);
    const mounts = alloc.alloc(linuxemu.FsMount, max_mounts) catch user.exit(0xee);
    var mount_count: usize = 0;
    var root_client: ?*posix.Client = null;

    if (cfg_version.* == 1) {
        if (region_count == 0) user.exit(0xe1);
        const c = makeFsClient(init, alloc, regions[0], attached) orelse user.exit(0xe2);
        mounts[0] = .{ .prefix = "", .client = c };
        mount_count = 1;
        root_client = c;
    } else {
        const cfg = cfg_v2;
        if (cfg.mounts_count == 0 or cfg.mounts_count > max_mounts) user.exit(0xe1);
        if (cfg.mounts_count > region_count) user.exit(0xe2);
        const base: [*]const u8 = @ptrFromInt(scenario_va + cfg.mounts_off);
        var mi: usize = 0;
        while (mi < cfg.mounts_count) : (mi += 1) {
            const rec: *const ConfigMount = @ptrCast(@alignCast(base + mi * @sizeOf(ConfigMount)));
            const prefix = normalizeMount(mountPath(rec));
            const c = makeFsClient(init, alloc, regions[mi], if (mi == 0) attached else null) orelse user.exit(0xe2);
            mounts[mount_count] = .{ .prefix = prefix, .client = c };
            if (prefix.len == 0) root_client = c;
            mount_count += 1;
        }
    }
    if (root_client == null) user.exit(0xe3);

    const mount_clients = mounts[0..mount_count];
    const guest_path = if (cfg_version.* == 1) str(cfg_v1.guest_path_off, cfg_v1.guest_path_len) else str(cfg_v2.guest_path_off, cfg_v2.guest_path_len);
    const workdir = if (cfg_version.* == 1) "/" else if (cfg_v2.wd_len != 0) str(cfg_v2.wd_off, cfg_v2.wd_len) else "/";
    const argv = if (cfg_version.* == 1)
        splitList(alloc, cfg_v1.argv_off, cfg_v1.argv_len) catch user.exit(0xee)
    else
        splitList(alloc, cfg_v2.argv_off, cfg_v2.argv_len) catch user.exit(0xee);
    const env = if (cfg_version.* == 1)
        splitList(alloc, cfg_v1.env_off, cfg_v1.env_len) catch user.exit(0xee)
    else
        splitList(alloc, cfg_v2.env_off, cfg_v2.env_len) catch user.exit(0xee);

    // Capture the guest's stdout/stderr and write it to the configured console
    // path, so the host can surface it with the run's output.
    var console = std.Io.Writer.Allocating.init(alloc);
    low_pool.console = &console.writer;
    high_pool.console = &console.writer;
    var linux = linuxemu.Linux.init(
        caps,
        init.io,
        alloc,
        &console.writer,
        root_client,
        .{ .seed = linuxemu.seedFromEntropy(boot_cfg.entropy) },
    );
    linux.compute_tokens = compute_tokens;
    linux.ncpu = @intCast(@max(@as(usize, 1), @min(compute_tokens.len, 64)));
    linux.fs_mounts = mount_clients;
    linux.guest_path = guest_path;
    linux.workdir = workdir;
    // On x86_64 the emulator is linked above the guest's address space, so
    // the guest's first process can share its page-table root. This removes
    // the CR3 switch (and TLB flush) from every forwarded syscall.
    linux.shared_root = builtin.cpu.arch == .x86_64;
    var sync_ctx = ConsoleSync{ .init = init, .path = consolePath(cfg_version.*, cfg_v2), .linux = &linux };
    linux.console_sync = consoleSync;
    linux.console_sync_ctx = &sync_ctx;
    const status = linux.runPath(guest_path, argv, env) catch |err| {
        const msg = std.fmt.allocPrint(alloc, "linuxemu: run failed: {s}\n", .{@errorName(err)}) catch "";
        linux.syncConsole();
        if (msg.len > 0) appendFile(init, &linux, sync_ctx.path, msg);
        user.exit(0xfd);
    };
    linux.syncConsole();
    user.exit(status);
}

const ConsoleSync = struct {
    init: user.Init,
    path: []const u8,
    linux: *linuxemu.Linux,
};

fn consoleSync(ctx: ?*anyopaque, data: []const u8) void {
    const s: *ConsoleSync = @ptrCast(@alignCast(ctx.?));
    if (data.len != 0) appendFile(s.init, s.linux, s.path, data);
}

fn consolePath(version: u32, cfg_v2: *const ConfigV2) []const u8 {
    if (version == 2 and cfg_v2.console_len != 0) return str(cfg_v2.console_off, cfg_v2.console_len);
    return "/console.log";
}

/// appendFile appends `data` to a file at guest path `path` through the
/// emulator's mount table.
fn appendFile(init: user.Init, linux: *linuxemu.Linux, path: []const u8, data: []const u8) void {
    const route = linux.route(path) orelse return;
    const f = route.client;
    const fd = f.open(init.io, posix.at_fdcwd, route.path, posix.O.WRONLY | posix.O.CREAT | posix.O.APPEND);
    if (fd < 0) return;
    var off: usize = 0;
    while (off < data.len) {
        const n = @min(data.len - off, f.bulkBuffer().len);
        @memcpy(f.bulkBuffer()[0..n], data[off..][0..n]);
        const w = f.writeBulk(init.io, fd, @intCast(n));
        if (w <= 0) break;
        off += @intCast(w);
    }
    _ = f.close(init.io, fd);
}

fn normalizeMount(raw: []const u8) []const u8 {
    var s = raw;
    while (s.len > 1 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    if (std.mem.eql(u8, s, "/")) return "";
    return s;
}

/// makeFsClient builds a POSIX adapter for one tagged virtio-fs service
/// region. When `reuse` is set (the root client the userspace entry already
/// initialized from the same handoff tag), it wraps that client instead of
/// resetting the ring with a second one.
fn makeFsClient(init: user.Init, alloc: std.mem.Allocator, sr: launch.VirtiofsRegion, reuse: ?*virtiofs.Client) ?*posix.Client {
    if (sr.bytes < virtiofs.Layout.total) return null;
    const vfs = if (reuse) |v| v else blk: {
        const region = (@as([*]u8, @ptrFromInt(sr.dst)))[0..@intCast(sr.bytes)];
        const queue = virtio.Queue.init(virtiofs.Layout.ring(region), virtiofs.Layout.num) catch return null;
        const vfs_new = alloc.create(virtiofs.Client) catch return null;
        vfs_new.* = virtiofs.Client.init(
            queue,
            virtiofs.Layout.req(region),
            virtiofs.Layout.resp(region),
            virtiofs.Layout.reqAddr(sr.phys),
            virtiofs.Layout.respAddr(sr.phys),
        );
        vfs_new.same_process = false;
        vfs_new.start(init.io) catch return null;
        break :blk vfs_new;
    };
    const client = alloc.create(posix.Client) catch return null;
    client.* = posix.Client.init(alloc, init.io, vfs) catch return null;
    return client;
}

/// str is the bytes of a config window.
fn str(off: u32, len: u32) []const u8 {
    return (@as([*]const u8, @ptrFromInt(scenario_va + off)))[0..@intCast(len)];
}

/// Pool is a buddy allocator over the boot memory window. linuxemu's guest
/// pages come from it, so a `munmap` that frees a run returns it for reuse and
/// a larger free run can be split for a smaller request. A plain bump
/// allocator would leak every freed run and exhaust the window during a long
/// compile.
const Pool = struct {
    base: [*]u8,
    len: usize,
    free_head: [max_order]?[*]u8 = @splat(null),
    /// bitmap marks which aligned blocks at each order are free. The sum of
    /// block slots over all orders is less than 2 * max_pages bits.
    bitmap: [bitmap_words]u64 = @splat(0),
    console: ?*std.Io.Writer = null,
    live_pages: usize = 0,
    peak_pages: usize = 0,
    allocs: u64 = 0,
    frees: u64 = 0,
    fails: u64 = 0,

    const page: usize = 4096;
    /// max_order covers 2^20 pages (4 GiB); the boot window is at most 2 GiB.
    const max_order: usize = 20;
    /// max_pages is the bitmap's address-space bound: 2^20 pages.
    const max_pages: usize = 1 << 20;
    const bitmap_words: usize = (2 * max_pages) / 64;

    const FreeNode = struct {
        next: ?[*]u8 = null,
        prev: ?[*]u8 = null,
    };

    fn init(mem: []u8) Pool {
        var self = Pool{ .base = mem.ptr, .len = mem.len };
        // Decompose the window into aligned power-of-two blocks from the top
        // down. The boot window is a concatenation of aligned memory tokens,
        // so its length is a multiple of a page but not necessarily a power of
        // two; each chosen chunk becomes one aligned free block.
        var off_pages: usize = 0;
        const total_pages = mem.len / page;
        var o: usize = max_order;
        while (o > 0) {
            o -= 1;
            const pages = @as(usize, 1) << @intCast(o);
            if (off_pages + pages <= total_pages and (off_pages & (pages - 1)) == 0) {
                const p: [*]u8 = @ptrFromInt(@intFromPtr(mem.ptr) + off_pages * page);
                self.push(p, o);
                off_pages += pages;
            }
        }
        return self;
    }

    fn allocator(self: *Pool) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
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

    fn blockBytes(o: usize) usize {
        return page << @intCast(o);
    }

    fn bitBase(o: usize) usize {
        if (o == 0) return 0;
        return 2 * max_pages - (max_pages >> @intCast(o - 1));
    }

    fn bitIndex(self: *const Pool, p: [*]u8, o: usize) usize {
        const off = @intFromPtr(p) - @intFromPtr(self.base);
        return bitBase(o) + off / blockBytes(o);
    }

    fn isFree(self: *const Pool, p: [*]u8, o: usize) bool {
        const idx = self.bitIndex(p, o);
        return (self.bitmap[idx / 64] >> @intCast(idx % 64)) & 1 != 0;
    }

    fn setBit(self: *Pool, p: [*]u8, o: usize, on: bool) void {
        const idx = self.bitIndex(p, o);
        const mask: u64 = @as(u64, 1) << @intCast(idx % 64);
        if (on) self.bitmap[idx / 64] |= mask else self.bitmap[idx / 64] &= ~mask;
    }

    fn node(p: [*]u8) *FreeNode {
        return @ptrCast(@alignCast(p));
    }

    fn push(self: *Pool, p: [*]u8, o: usize) void {
        const head = self.free_head[o];
        node(p).* = .{ .next = head, .prev = null };
        if (head) |h| node(h).prev = p;
        self.free_head[o] = p;
        self.setBit(p, o, true);
    }

    fn remove(self: *Pool, p: [*]u8, o: usize) void {
        const n = node(p);
        if (n.prev) |pv| node(pv).next = n.next else self.free_head[o] = n.next;
        if (n.next) |nx| node(nx).prev = n.prev;
        self.setBit(p, o, false);
        n.* = .{};
    }

    fn pop(self: *Pool, o: usize) ?[*]u8 {
        const p = self.free_head[o] orelse return null;
        self.remove(p, o);
        return p;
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
        const o = order(len);
        const bytes = blockBytes(o);
        const align_bytes = alignment.toByteUnits();
        if (o >= max_order or align_bytes > bytes) {
            self.failAlloc(len, o);
            return null;
        }
        var j = o;
        while (j < max_order) : (j += 1) {
            if (self.free_head[j] != null) break;
        }
        if (j >= max_order) {
            self.failAlloc(len, o);
            return null;
        }
        const p = self.pop(j).?;
        const used_pages = @as(usize, 1) << @intCast(o);
        self.live_pages += used_pages;
        if (self.live_pages > self.peak_pages) self.peak_pages = self.live_pages;
        self.allocs += 1;
        var split = j;
        const cur = p;
        while (split > o) {
            split -= 1;
            const buddy: [*]u8 = @ptrFromInt(@intFromPtr(cur) + blockBytes(split));
            self.push(buddy, split);
        }
        return cur;
    }

    fn failAlloc(self: *Pool, len: usize, o: usize) void {
        self.fails += 1;
        if (self.console) |w| {
            if (self.fails <= 5) {
                w.print("pool FAIL len={d} order={d} live_pages={d} peak={d} allocs={d} frees={d}\n", .{
                    len, o, self.live_pages, self.peak_pages, self.allocs, self.frees,
                }) catch {};
            }
        }
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;
        if (memory.len == 0) return;
        const self: *Pool = @ptrCast(@alignCast(ctx));
        const o = order(memory.len);
        if (o >= max_order) return;
        const start_off = @intFromPtr(memory.ptr) - @intFromPtr(self.base);
        if (self.isFree(memory.ptr, o)) {
            if (self.console) |w| w.print("pool DOUBLEFREE ptr_off=0x{x} o={d}\n", .{ start_off, o }) catch {};
            return;
        }
        if (start_off % blockBytes(o) != 0) {
            if (self.console) |w| w.print("pool BADFREE off=0x{x} o={d} len={d}\n", .{ start_off, o, memory.len }) catch {};
            return;
        }
        var cur_o = o;
        var cur: [*]u8 = memory.ptr;
        while (cur_o + 1 < max_order) {
            const off = @intFromPtr(cur) - @intFromPtr(self.base);
            const size = blockBytes(cur_o);
            const buddy_off = off ^ size;
            if (buddy_off >= self.len) break;
            const buddy: [*]u8 = @ptrFromInt(@intFromPtr(self.base) + buddy_off);
            if (!self.isFree(buddy, cur_o)) break;
            self.remove(buddy, cur_o);
            if (buddy_off < off) cur = buddy;
            cur_o += 1;
        }
        self.push(cur, cur_o);
        self.live_pages -|= @as(usize, 1) << @intCast(o);
        self.frees += 1;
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

/// MemRouter combines the low and high arena pools into one allocator. Runs
/// are carved from the high pool first and spill to the low pool; frees are
/// routed by address because the two pools cover disjoint guest virtual
/// ranges split at low_base.
const MemRouter = struct {
    low: *Pool,
    high: *Pool,
    low_base: usize,

    fn allocator(self: *MemRouter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *MemRouter = @ptrCast(@alignCast(ctx));
        if (Pool.alloc(@ptrCast(self.high), len, alignment, ret_addr)) |p| return p;
        return Pool.alloc(@ptrCast(self.low), len, alignment, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *MemRouter = @ptrCast(@alignCast(ctx));
        if (@intFromPtr(memory.ptr) >= self.low_base) {
            Pool.free(@ptrCast(self.low), memory, alignment, ret_addr);
        } else {
            Pool.free(@ptrCast(self.high), memory, alignment, ret_addr);
        }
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
/// the program; the pointer array is allocated from the emulator's pool so
/// commands with large argument lists are never truncated.
fn splitList(alloc: std.mem.Allocator, off: u32, len: u32) ![]const []const u8 {
    if (len == 0) return &.{};
    const buf = str(off, len);
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, buf, 0);
    while (it.next()) |s| {
        if (s.len != 0) count += 1;
    }
    if (count == 0) return &.{};
    const out = try alloc.alloc([]const u8, count);
    var n: usize = 0;
    it = std.mem.splitScalar(u8, buf, 0);
    while (it.next()) |s| {
        if (s.len == 0) continue;
        out[n] = s;
        n += 1;
    }
    return out;
}

comptime {
    user.entrypointBoot(&main);
}
