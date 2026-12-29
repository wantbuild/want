//! sandbox is the shared runtime for a dnu guest the usermode executor boots
//! as PID 1: it maps the boot memory capability, and wires the service queues
//! the scenario config names into the guest.
//!
//! The host places the scenario blob and the service windows at guest virtual
//! addresses via the capability service's `resolve`.
//! The guest reads the fixed `Config` at `scenario_va`, maps the memory
//! capability, translates each window's virtual base through the map, and
//! builds a `virtiofs.Client` for the `.fs` region and an `http.Client` for
//! the `.http` region.
//! No capability is needed for the queues themselves: both ends map the same
//! shared RAM, exactly as the executor's virtio-fs service does.
//!
//! This is the top-level counterpart of the `Config` a dnu parent hands a
//! scenario child (`root.zig`): a guest built as PID 1 has no parent to wire
//! its services, so it reads them from the boot scenario instead.

const std = @import("std");
const launch = @import("dnu/launch");
const dev = @import("dnu/dev");
const svc = @import("dnu/svc");
const virtiofs = svc.virtiofs;
const http = svc.http;
const user_root = @import("root.zig");

/// scenario_va is where the boot maps the host's scenario blob; it is fixed by
/// the boot for the architectures that can host a dnu guest.
const scenario_va: u64 = 0x6_0000_0000;

/// mem_va is where the guest maps the memory capability the boot granted. It
/// sits above the program and its stack and below the scenario's own window.
const mem_va: u64 = 0x7_0000_0000;

/// magic identifies the sandbox config, so a stale or misloaded blob is caught
/// before anything runs.
pub const magic: u32 = 0x4e554448; // "HDUN"

/// Config is the fixed-layout scenario blob the host writes at the start of the
/// scenario region. The offsets and lengths are relative to `scenario_va`; a
/// zero length means the service is absent.
pub const Config = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    /// http_off/http_len describe the HTTP device's shared region. The root
    /// filesystem is not in the config: it is found by its launch handoff
    /// service tag.
    http_off: u32 = 0,
    http_len: u32 = 0,
};

/// Sandbox is the wired guest: the memory allocator, the virtio-fs driver, and
/// the HTTP device. Its fields point at one another (`vfs` and `http` are
/// referenced by the drivers), so a caller must keep it in stable storage.
pub const Sandbox = struct {
    io: std.Io,
    pool: Pool,
    /// vfs is the tag-wired virtio-fs driver, when the handoff named a root
    /// filesystem.
    vfs: ?*virtiofs.Client = null,
    /// http is the request/response HTTP device.
    http: http.Client,
    has_fs: bool = false,
    has_http: bool = false,

    /// init wires the services the scenario config names. `caps` and
    /// `boot_cfg` are what the boot handed ID 1; both come from `user.Init`.
    pub fn init(self: *Sandbox, caps: *svc.kernel.Client, io: std.Io, boot_cfg: *const launch.Handoff) !void {
        const cfg: *const Config = @ptrFromInt(scenario_va);
        if (cfg.magic != magic) return error.BadConfig;
        self.io = io;

        // The boot's memory capability is the guest's whole heap: map it, then
        // hand out pages from the free-list allocator over it.
        const me = caps.whoami(io) catch return error.NoIdentity;
        const mem_mount = launch.findSource(boot_cfg, .cap_mem) orelse return error.MissingRegion;
        const mem_region = @as([*]const u8, @ptrFromInt(mem_mount.dst))[0 .. @as(usize, mem_mount.len) * 4096];
        const ptt_mount = launch.findSource(boot_cfg, .cap_ptt) orelse return error.MissingRegion;
        const ptt_region = @as([*]const u8, @ptrFromInt(ptt_mount.dst))[0 .. @as(usize, ptt_mount.len) * 4096];
        const scratch_len = launch.mountMemory(caps, io, me.cap, launch.runTokens(mem_region), launch.runTokens(ptt_region), boot_cfg.ptt_pages, mem_va) catch return error.MemMountFailed;
        self.pool = Pool.init((@as([*]u8, @ptrFromInt(mem_va)))[0..@intCast(scratch_len)]);

        self.has_fs = false;
        self.vfs = null;
        if (launch.findVirtiofs(boot_cfg)) |fs_region| {
            if (user_root.virtiofsClient(io)) |attached| {
                self.vfs = attached;
                self.has_fs = true;
            } else {
                const region = (@as([*]u8, @ptrFromInt(fs_region.dst)))[0..@intCast(fs_region.bytes)];
                const client = self.pool.allocator().create(virtiofs.Client) catch return error.FsQueue;
                const queue = dev.virtio.Queue.init(virtiofs.Layout.ring(region), virtiofs.Layout.num) catch return error.FsQueue;
                client.* = virtiofs.Client.init(
                    queue,
                    virtiofs.Layout.req(region),
                    virtiofs.Layout.resp(region),
                    virtiofs.Layout.reqAddr(fs_region.phys),
                    virtiofs.Layout.respAddr(fs_region.phys),
                );
                // The device is another process, so the driver polls instead of
                // parking on a futex the device cannot reach.
                client.same_process = false;
                client.start(io) catch |err| switch (err) {
                    error.BadReply => return error.FsBadReply,
                    error.FuseError => return error.FsFuseError,
                    error.QueueFull => return error.FsQueueFull,
                    else => return error.FsStart,
                };
                self.vfs = client;
                self.has_fs = true;
            }
        }

        self.has_http = cfg.http_len != 0;
        if (self.has_http) {
            const region = (@as([*]u8, @ptrFromInt(scenario_va + cfg.http_off)))[0..@intCast(cfg.http_len)];
            self.http = try http.Client.init(region);
        }
    }

    /// vfsClient returns the virtio-fs driver, or null when the config named
    /// no fs region. A caller that wants a path API builds a `posix.Client`
    /// over it (see `stdlib/os/dnu/svc/posix.zig`).
    pub fn vfsClient(self: *Sandbox) ?*virtiofs.Client {
        return if (self.has_fs) self.vfs else null;
    }

    /// httpClient returns the HTTP device, or null when the config named no
    /// HTTP region.
    pub fn httpClient(self: *Sandbox) ?*http.Client {
        return if (self.has_http) &self.http else null;
    }
};

/// Pool is a page-granular free-list allocator over the boot memory window. It
/// is the guest's heap: a guest's path cache and staging buffers, and any
/// request/response scratch, come from it.
pub const Pool = struct {
    base: [*]u8,
    len: usize,
    bump: usize = 0,
    freelist: [max_order]?[*]u8 = @splat(null),

    const page: usize = 4096;
    /// max_order covers 2^22 pages (16 GiB); the boot window is far smaller.
    const max_order: usize = 22;

    pub fn init(mem: []u8) Pool {
        return .{ .base = mem.ptr, .len = mem.len };
    }

    pub fn allocator(self: *Pool) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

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
