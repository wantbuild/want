//! launch builds the first environment from the boot descriptor and runs it.
//! It assumes nothing about userspace: the thread, the page mappings, and the
//! capabilities all come from the image blob the host wrote. The only
//! things it knows are hardware facts (the arena, the UART, the virtio window)
//! and how to mint capabilities.
//!
//! The environment operations go through `svc.kernel.Service`, so the same
//! launcher drives the machine-mode kernel or a userspace parent. The boot
//! implements the service over the machine kernel; `user.Launcher` implements
//! it over `svc.kernel.Client` from userspace.

const std = @import("std");
const mach = @import("dnu/mach");
const dev = @import("dnu/dev");
const svc = @import("dnu/svc");
const cap = svc.cap;
const handoff = @import("handoff.zig");
const image_mod = @import("image.zig");
const save_mod = @import("save.zig");
const load_mod = @import("load.zig");

/// Slice and Handoff are the boot-to-userspace handoff. They live beside the
/// launcher so the boot and the `user` library share the exact same type.
pub const Slice = image_mod.Slice;
pub const TokenSlice = image_mod.TokenSlice;
pub const Handoff = handoff.Handoff;
pub const mountMemory = handoff.mountMemory;
pub const runCount = handoff.runCount;
pub const runTokens = handoff.runTokens;
pub const findTag = handoff.findTag;
pub const findSource = handoff.findSource;
pub const findVirtiofs = handoff.findVirtiofs;
pub const virtiofsRegion = handoff.virtiofsRegion;
pub const VirtiofsRegion = handoff.VirtiofsRegion;
pub const mountMemoryTable = handoff.mountMemoryTable;
pub const MountedMemory = handoff.MountedMemory;
pub const ptt_slots = handoff.ptt_slots;
pub const max_ptt_pages = handoff.max_ptt_pages;
pub const max_memory_pieces = handoff.max_memory_pieces;
pub const memory_slots = handoff.memory_slots;
pub const cap_token_bytes = handoff.cap_token_bytes;

pub const LocalAddr = image_mod.LocalAddr;
pub const HWAddr = image_mod.HWAddr;
pub const Image = image_mod.Image;
pub const Device = image_mod.Device;
pub const Mount = image_mod.Mount;
pub const SourceType = image_mod.SourceType;
pub const Protect = image_mod.Protect;
pub const image_magic = image_mod.magic;
pub const headerMagic = image_mod.headerMagic;
pub const headerNumMounts = image_mod.headerNumMounts;
pub const headerLen = image_mod.headerLen;
pub const Tags = image_mod.Tags;
pub const mountTags = image_mod.mountTags;
pub const encode = image_mod.encode;
pub const encodeLayout = image_mod.encodeLayout;
pub const decode = image_mod.decode;
pub const TAG_SVC_CAP = image_mod.TAG_SVC_CAP;
pub const TAG_SVC_VIRTIOFS = image_mod.TAG_SVC_VIRTIOFS;
pub const parseVirtiofsTag = image_mod.parseVirtiofsTag;
pub const virtiofsTag = image_mod.virtiofsTag;
pub const TAG_MEM = image_mod.TAG_MEM;
pub const TAG_COMPUTE = image_mod.TAG_COMPUTE;
pub const TAG_CAP_IRQ = image_mod.TAG_CAP_IRQ;
pub const TAG_CAP_PTT = image_mod.TAG_CAP_PTT;

/// save and load convert between a live unscheduled identity and an Image.
pub const Saver = save_mod.Saver;
pub const Loader = load_mod.Loader;
pub const save = save_mod.save;
pub const load = load_mod.load;

/// ID identifies an environment.
pub const ID = cap.Identity;

/// page_bytes is the page size the launcher mounts at. It is a machine fact
/// the environment provides through `Config.page_bytes`; `launch` records it
/// here so the mount loops and the arena allocator agree.
var page_bytes: u64 = 4096;

/// arena is the RAM the boot may carve zero/fill/capability spans from.
/// `cursor` is the next free byte.
var arena: []align(4096) u8 = &.{};
var cursor: usize = 0;

/// Sink writes the final machine state somewhere the host can read it: shared
/// memory, the serial port, ... The boot supplies it.
pub const Sink = *const fn (bytes: []const u8) void;

/// result_magic frames the final machine state a boot writes to its shutdown
/// sink, so a host reading a serial log can find it. The frame is
/// `result_magic`, a u32 length, then the `mach.Thread` bytes.
pub const result_magic: u32 = 0x53544d54; // "TMTS"

/// writeResult frames the final state with `result_magic` so a host
/// reading the sink can find it.
fn writeResult(sink: Sink, state: mach.Thread) void {
    const bytes = std.mem.asBytes(&state);
    var frame: [8 + @sizeOf(mach.Thread)]u8 = undefined;
    std.mem.writeInt(u32, frame[0..4], result_magic, .little);
    std.mem.writeInt(u32, frame[4..8], @intCast(bytes.len), .little);
    @memcpy(frame[8..][0..bytes.len], bytes);
    sink(&frame);
}

/// Resolve maps an address in the launcher's own address space to the one the
/// kernel service names memory with.
pub const Resolve = load_mod.Resolve;

/// Seal turns a plaintext capability into a token `id` can open. A kernel-mode
/// boot seals under the kernel secret; a userspace launcher mints the frame the
/// capability names and transfers it to `id`.
pub const Seal = *const fn (ctx: ?*anyopaque, c: cap.Cap, id: ID) anyerror!cap.Cap.Token;

/// Open turns a token the launcher holds back into its plaintext capability.
pub const Open = *const fn (ctx: ?*anyopaque, tok: cap.Cap.Token) anyerror!cap.Cap;

/// Run hands control to `id` until it stops. A machine boot runs its
/// scheduler; a userspace launcher waits for the child.
pub const Run = *const fn (ctx: ?*anyopaque, id: ID) anyerror!void;

/// Fill fills `buf` from the launcher's entropy source.
pub const Fill = *const fn (ctx: ?*anyopaque, buf: []u8) anyerror!void;

fn noSeal(_: ?*anyopaque, _: cap.Cap, _: ID) anyerror!cap.Cap.Token {
    return error.NotAvailable;
}
fn noOpen(_: ?*anyopaque, _: cap.Cap.Token) anyerror!cap.Cap {
    return error.NotAvailable;
}
fn noRun(_: ?*anyopaque, _: ID) anyerror!void {
    return error.NotAvailable;
}
fn noFill(_: ?*anyopaque, buf: []u8) anyerror!void {
    @memset(buf, 0);
}

/// identityResolve leaves an address unchanged: the launcher and the target
/// share an address space, so a pointer is already the hardware address.
const identityResolve = load_mod.identityResolve;

/// Config is the environment description `launch` actualizes against: the
/// machine facts its mounts are resolved with. The userspace layout itself is
/// a separate `Image` argument, so nothing here describes the program.
pub const Config = struct {
    /// arena is the RAM the launcher carves fill and capability mounts from.
    arena: []align(4096) u8 = &.{},
    /// arena_zeroed says the arena is known to be freshly zeroed (boot RAM),
    /// so a zero-byte `.fill` need not touch every page before the guest uses
    /// it. Userspace launchers must leave this false.
    arena_zeroed: bool = false,
    /// high_base/high_len name an optional second contiguous physical RAM
    /// range (above the amd64 PCI hole) minted into the memory capability run
    /// ahead of the low arena's tail.
    high_base: u64 = 0,
    high_len: u64 = 0,
    /// page_bytes is the page size the machine maps at.
    page_bytes: u64,
    /// max_cores is the largest number of harts the machine can bring up.
    max_cores: u32,
    /// devices are the machine's devices: the capability-service pipe, the
    /// console, and the virtio window. The launcher maps every device into ID 1
    /// and mints its capabilities, so the boots hand over one list instead of
    /// a spread of fixed addresses.
    devices: []const image_mod.Device,
    /// round_cycles and slot_min_cycles configure the scheduler.
    round_cycles: u64,
    slot_min_cycles: u32,
    /// cores is how many harts to bring up.
    cores: u32 = 1,
    /// resolve maps a pointer in the launcher's own address space to the
    /// hardware address the kernel service names memory with. The default is the
    /// identity, so a userspace launcher passes its own resources straight
    /// through; a machine-mode boot supplies one that subtracts its kernel
    /// offset.
    resolve: Resolve = identityResolve,
    /// resolve_ctx is the first argument `resolve` is called with.
    resolve_ctx: ?*anyopaque = null,
    /// shutdown_sink captures the root environment's final state when the
    /// launcher stops, or null to capture nothing.
    shutdown_sink: ?Sink = null,
    /// encrypt seals a capability for an environment. The launcher is the only
    /// one that holds the environment's secret, so it does the sealing.
    encrypt: Seal = noSeal,
    /// encrypt_ctx is the first argument `encrypt` is called with.
    encrypt_ctx: ?*anyopaque = null,
    /// decrypt opens a capability the launcher holds.
    decrypt: Open = noOpen,
    /// decrypt_ctx is the first argument `decrypt` is called with.
    decrypt_ctx: ?*anyopaque = null,
    /// run hands control to the environment until it stops.
    run: Run = noRun,
    /// run_ctx is the first argument `run` is called with.
    run_ctx: ?*anyopaque = null,
    /// random fills a buffer from the launcher's entropy source.
    random: Fill = noFill,
    /// random_ctx is the first argument `random` is called with.
    random_ctx: ?*anyopaque = null,
    /// attach_cap_server attaches the environment's capability pipe at `addr`.
    attach_cap_server: Attach = noAttach,
    /// attach_cap_server_ctx is the first argument it is called with.
    attach_cap_server_ctx: ?*anyopaque = null,
};

/// Attach attaches an environment's capability pipe.
pub const Attach = *const fn (ctx: ?*anyopaque, id: ID, addr: u64) anyerror!void;

fn noAttach(_: ?*anyopaque, _: ID, _: u64) anyerror!void {}

/// Ctx adapts the launcher's needs onto `svc.kernel.Service` plus the sealing
/// callbacks `Config` carries. Every environment operation goes through the
/// service; the launcher builds the child's page table itself through the
/// page-table service, so nothing here seals a capability except `encrypt`.
const Ctx = struct {
    service: svc.kernel.Service,
    config: Config,
    mapper: svc.pagetable.Mapper,

    fn span(start: u64, bytes: u64) cap.MemPrefix {
        return .{ .start = @intCast(start), .log_size = @intCast(std.math.log2_int_ceil(u64, bytes)) };
    }

    /// ptnodeCreate reinterprets `pages` frames at `mem` as page-table nodes.
    fn ptnodeCreate(self: *Ctx, mem: u64, pages: u16, level: u8) !cap.PttNode {
        const info = try self.service.page_table.ptnode_create(span(mem, @as(u64, pages) * page_bytes), pages, level, 0);
        return .{
            .base = @intCast(info.base),
            .count = info.count,
            .level = @intCast(info.level),
            .read = true,
            .write = true,
            .execute = true,
        };
    }

    fn create(self: *Ctx, parent: ID, control_block: u64, root: ?cap.PttNode, econfig: ?svc.kernel.ECallConfig) !ID {
        return self.service.create(parent, span(control_block, page_bytes), 0, root, econfig);
    }

    fn seal(self: *Ctx, c: cap.Cap, id: ID) !cap.Cap.Token {
        return self.config.encrypt(self.config.encrypt_ctx, c, id);
    }

    fn mint(self: *Ctx, c: cap.Cap, id: ID) !cap.Cap.Token {
        return self.seal(c, id);
    }

    /// pass re-seals a page-table node for the child. The launcher holds the
    /// node in plaintext, so it is a seal, not an open/close.
    fn pass(self: *Ctx, node: cap.PttNode, id: ID) !cap.Cap.Token {
        return self.seal(.{ .target = .{ .ptnode = node }, .tag = .ptnode }, id);
    }

    fn unseal(self: *Ctx, tok: cap.Cap.Token) !cap.Cap {
        return self.config.decrypt(self.config.decrypt_ctx, tok);
    }

    fn mount(self: *Ctx, id: ID, at: u64, hw: u64, bytes: u64) !void {
        _ = id;
        // A device can name an address inside a page (the amd64 UART is at
        // port 0x3f8); page tables map whole pages, so align both ends down.
        const va = std.mem.alignBackward(u64, at, page_bytes);
        const phys = std.mem.alignBackward(u64, hw, page_bytes);
        try self.mapper.mapRange(va, span(phys, bytes), 0, bytes / page_bytes, .{ .read = true, .write = true, .execute = true });
    }

    fn setState(self: *Ctx, id: ID, state: mach.Thread) !void {
        try self.service.setState(0, id, state);
    }

    fn getState(self: *Ctx, id: ID) !mach.Thread {
        return self.service.getState(0, id);
    }

    fn schedSet(self: *Ctx, slice: cap.ComputeSlice, id: ID) !void {
        try self.service.schedSet(0, id, slice);
    }

    fn run(self: *Ctx, id: ID) !void {
        try self.config.run(self.config.run_ctx, id);
    }

    fn random(self: *Ctx, buf: []u8) !void {
        try self.config.random(self.config.random_ctx, buf);
    }

    fn attachCapServer(self: *Ctx, id: ID, addr: u64) !void {
        try self.config.attach_cap_server(self.config.attach_cap_server_ctx, id, addr);
    }
};

/// launch builds and runs the environment `image` describes in the
/// environment `config` provides, returning the status it left in a0. The two
/// are separate: the image is the desired userspace layout, while the config
/// is the machine facts the launcher actualizes it against.
pub fn launch(service: svc.kernel.Service, config: Config, image: Image) !u64 {
    var ctx = Ctx{ .service = service, .config = config, .mapper = undefined };
    // The environment describes the machine; refuse one that contradicts
    // itself. The image itself never names cores or memory, so these are the
    // only bounds the launcher checks.
    page_bytes = config.page_bytes;
    if (page_bytes == 0 or page_bytes & (page_bytes - 1) != 0) return error.InvalidConfig;
    if (config.max_cores == 0 or config.cores == 0 or config.cores > config.max_cores) return error.InvalidConfig;
    arena = config.arena;
    cursor = 0;
    const ptt_pages = handoff.pttPagesFor(@as(u64, config.arena.len) + config.high_len);

    const mounts = image.mounts;
    const thread = image.thread;

    // The capability service lives at a pipe device (`Device.pipe`) the boot
    // lists; a pipe mount tagged `TAG_SVC_CAP` in the image names a guest
    // address for the same queue and wins when it is present.
    const caps_addr = capPipe(mounts) orelse (capDevice(config.devices) orelse return error.InvalidConfig);

    // The environment's state lives in a page the boot sets aside for it.
    const block = try allocSpan(page_bytes);
    // The first environment gets a caller-built page table: a root node minted
    // from a page of the arena, so userspace owns its tables.
    const root_span = try allocSpan(page_bytes);
    const root_node = try ctx.ptnodeCreate(config.resolve(config.resolve_ctx, @intFromPtr(root_span.ptr)), 1, 3);
    ctx.mapper = svc.pagetable.Mapper.init(service.page_table, root_node, 4);
    // The mapper needs node pools before the first mapping. Size them from
    // the mounts this image actually maps, leaving a little headroom for the
    // handoff span and device pages; a tiny guest should not fault in hundreds
    // of unused node pages.
    const mapper_pool_pages = mapperPoolPages(mounts);
    for (0..mapper_pool_pages.len) |lvl| {
        const pool_pages = mapper_pool_pages[lvl];
        const pool_span = try allocSpan(@as(u64, pool_pages) * page_bytes);
        const pool_node = try ctx.ptnodeCreate(config.resolve(config.resolve_ctx, @intFromPtr(pool_span.ptr)), pool_pages, @intCast(lvl));
        ctx.mapper.setPool(@intCast(lvl), pool_node.base, pool_node.count);
    }
    const id = try ctx.create(0, config.resolve(config.resolve_ctx, @intFromPtr(block.ptr)), root_node, null);

    // Memory first: the spanned regions must exist before a handoff can point
    // at them. The capability-service pipe is not mounted here: its server
    // maps its own buffer when it attaches.
    for (mounts) |m| switch (m.src) {
        .seeded => |s| try ctx.mount(id, m.dst, s.phys, @as(u64, m.len) * page_bytes),
        .mem => |s| try ctx.mount(id, m.dst, s.phys, @as(u64, m.len) * page_bytes),
        .fill => |f| {
            const bytes = @as(u64, m.len) * page_bytes;
            const block_align: u64 = 2 << 20;
            // A large, block-aligned fill (the 8 MiB stack) can be mapped with
            // 2 MiB block entries instead of one leaf per 4 KiB page.
            const span_align: u64 = if (bytes >= block_align and std.mem.isAligned(m.dst, block_align)) block_align else page_bytes;
            const span = try allocSpanAligned(bytes, span_align);
            if (!(config.arena_zeroed and f.byte == 0)) @memset(span, f.byte);
            try ctx.mount(id, m.dst, config.resolve(config.resolve_ctx, @intFromPtr(span.ptr)), bytes);
        },
        .dev_pipe => |p| if (!isCapPipe(m)) try ctx.mount(id, m.dst, p.phys, @as(u64, m.len) * page_bytes),
        .dev_virtio => |v| try ctx.mount(id, m.dst, v.phys, @as(u64, v.pages) * page_bytes),
        .dev_dynpipe => |p| if (!isCapPipe(m)) try ctx.mount(id, m.dst, p.phys, @as(u64, m.len) * page_bytes),
        else => {},
    };

    // Then the first process's bootstrap resources.
    for (mounts) |m| switch (m.src) {
        .handoff => try handOffBoot(&ctx, id, config, caps_addr, m.dst, image, ptt_pages),
        else => {},
    };

    // Machine resources: the capability pipe, then every device. The
    // capability pipe's server maps its own buffer.
    try ctx.attachCapServer(id, caps_addr);
    for (config.devices) |d| switch (d.kind) {
        .uart => try ctx.mount(id, d.data.uart.phys, d.data.uart.phys, page_bytes),
        .virtio => try ctx.mount(id, d.data.virtio.phys, d.data.virtio.phys, @as(u64, d.data.virtio.pages) * page_bytes),
        .pipe, .dynpipe => {},
    };

    // The exact thread the adapter described.
    var state: mach.Thread = .{};
    @memcpy(std.mem.asBytes(&state), thread[0..@sizeOf(mach.Thread)]);
    try ctx.setState(id, state);

    // All the compute, then run.
    try ctx.schedSet(.{ .core = 0, .slice = cap.ThreadSlice.all() }, id);
    try ctx.run(id);
    const final = try ctx.getState(id);
    if (config.shutdown_sink) |sink| writeResult(sink, final);
    return final.ret();
}

/// handOffBoot materializes the resources the first process owns and builds
/// the `Handoff` that names them: the memory and compute capability runs, the
/// device interrupt run, the capability queue, and the mounts the child will
/// see. The handoff is laid out in a span mounted at `dst`, with every pointer
/// it carries made a guest address.
fn handOffBoot(ctx: *Ctx, id: ID, config: Config, caps_addr: u64, dst: u64, image: Image, ptt_pages: [3]u16) !void {
    const core_n: usize = config.cores;
    const virtio = virtioDevice(config.devices);

    // The mount table the child learns from: the image's own mounts plus the
    // capability queue (the pipe the server attaches at) and the interrupt
    // run. These extras are named here and only appear in the handoff.
    const child_mounts = blk: {
        const extra_n: usize = if (virtio == null) 1 else 2;
        const bytes = try allocSpan(@sizeOf(Mount) * (image.mounts.len + extra_n));
        const arr: [*]Mount = @ptrCast(@alignCast(bytes.ptr));
        @memcpy(arr[0..image.mounts.len], image.mounts);
        break :blk arr[0 .. image.mounts.len + extra_n];
    };

    // Compute run: one capability per core, at the cap_compute mount's dst.
    if (computeMount(image.mounts)) |m| {
        const slots: usize = m.src.cap_compute.max_len;
        const map_len = @as(u64, m.len) * page_bytes;
        if (map_len < run_header_bytes + @as(u64, slots) * @sizeOf(cap.Cap.Token)) return error.MountTooSmall;
        const span = try allocSpan(map_len);
        @memset(span, 0);
        try ctx.mount(id, m.dst, config.resolve(config.resolve_ctx, @intFromPtr(span.ptr)), map_len);
        const out: [*]cap.Cap.Token = @ptrFromInt(@intFromPtr(span.ptr) + run_header_bytes);
        var core_i: u32 = 0;
        while (core_i < core_n) : (core_i += 1) {
            const core_cap: cap.Cap = .{
                .target = .{ .time = .{ .slice = cap.ComputeSlice.all(core_i), .read = true, .write = true } },
                .tag = .time,
            };
            out[core_i] = try ctx.mint(core_cap, id);
        }
        std.mem.writeInt(u32, span[0..4], @intCast(core_n), .little);
    }

    // Memory run: allocate the region now, but mint after the handoff span so
    // its tokens name the tail left over.
    var memory_run_span: ?[]u8 = null;
    var memory_cap: usize = 0;
    if (memoryMount(image.mounts)) |m| {
        const slots: usize = m.src.cap_mem.max_len;
        const map_len = @as(u64, m.len) * page_bytes;
        if (map_len < run_header_bytes + @as(u64, slots) * @sizeOf(cap.Cap.Token)) return error.MountTooSmall;
        const span = try allocSpan(map_len);
        @memset(span, 0);
        try ctx.mount(id, m.dst, config.resolve(config.resolve_ctx, @intFromPtr(span.ptr)), map_len);
        memory_run_span = span;
        memory_cap = @min(slots, handoff.max_memory_pieces);
    }

    // Page-table pool run: the first process maps its own scratch from these
    // bootstrap node capabilities, since a userspace caller cannot mount.
    if (pttMount(image.mounts)) |m| {
        const slots: usize = m.src.cap_ptt.max_len;
        const map_len = @as(u64, m.len) * page_bytes;
        if (map_len < run_header_bytes + @as(u64, slots) * @sizeOf(cap.Cap.Token)) return error.MountTooSmall;
        const span = try allocSpan(map_len);
        @memset(span, 0);
        try ctx.mount(id, m.dst, config.resolve(config.resolve_ctx, @intFromPtr(span.ptr)), map_len);
        const out: [*]cap.Cap.Token = @ptrFromInt(@intFromPtr(span.ptr) + run_header_bytes);
        var lvl_i: u32 = 0;
        while (lvl_i < ptt_pages.len) : (lvl_i += 1) {
            const pages = ptt_pages[lvl_i];
            const ptt_span = try allocSpan(@as(u64, pages) * page_bytes);
            const tok = try ctx.ptnodeCreate(config.resolve(config.resolve_ctx, @intFromPtr(ptt_span.ptr)), pages, @intCast(lvl_i));
            out[lvl_i] = try ctx.pass(tok, id);
        }
        std.mem.writeInt(u32, span[0..4], @intCast(ptt_pages.len), .little);
    }

    // Interrupt run: the virtio device's lines, at a fixed handoff address.
    const irqs_va: u64 = 0x4_0000_0000;
    const irq_n: usize = if (virtio) |v| v.irq_count else 0;
    var irq_run_span: ?[]u8 = null;
    if (virtio != null) {
        const bytes = run_header_bytes + @as(u64, irq_n) * @sizeOf(cap.Cap.Token);
        const pages: u32 = @intCast((bytes + page_bytes - 1) / page_bytes);
        const span = try allocSpan(@as(u64, pages) * page_bytes);
        @memset(span, 0);
        try ctx.mount(id, irqs_va, config.resolve(config.resolve_ctx, @intFromPtr(span.ptr)), span.len);
        irq_run_span = span;
        child_mounts[image.mounts.len + 1] = .{
            .dst = irqs_va,
            .len = pages,
            .src = .{ .mem = .{ .phys = 0 } },
            .tags = &.{image_mod.TAG_CAP_IRQ},
        };
    }

    // The capability queue the child finds by tag.
    child_mounts[image.mounts.len] = .{
        .dst = caps_addr,
        .len = @intCast(std.mem.alignForward(usize, cap.Client.pipe_config.size(), @intCast(page_bytes)) / page_bytes),
        .src = .{ .dev_pipe = .{
            .phys = caps_addr,
            .config = Slice(dev.LaneSpec).init(@constCast(cap.Client.pipe_config.lanes)),
            .side = .left,
        } },
        .tags = &.{image_mod.TAG_SVC_CAP},
    };

    // The handoff span: `Handoff.init` lays the handoff and everything it
    // names down with a fixed-buffer allocator over the span. Grow until the
    // whole image fits.
    var entropy: [32]u8 = undefined;
    try ctx.random(&entropy);
    var span_len: u64 = page_bytes;
    var built: ?handoff.Handoff = null;
    const span = blk: {
        while (true) {
            const s = try allocSpan(span_len);
            var fba = std.heap.FixedBufferAllocator.init(s);
            const child_image = Image{ .thread = image.thread, .mounts = child_mounts };
            built = handoff.Handoff.initSave(fba.allocator(), s.ptr, child_image, deriveHandoffEntropy(entropy), ptt_pages) catch |err| switch (err) {
                error.OutOfMemory => {
                    span_len *= 2;
                    continue;
                },
            };
            break :blk s;
        }
    };
    // The wire form lives at the span's start; every pointer it carries is an
    // offset from there, valid in any address space, so no translation is
    // needed. Mount the span at `dst` and the child reads it where the last
    // register points.
    @memcpy(span[0..@sizeOf(handoff.Handoff)], std.mem.asBytes(&built.?));
    try ctx.mount(id, dst, config.resolve(config.resolve_ctx, @intFromPtr(span.ptr)), span.len);

    if (memory_run_span) |mspan| {
        const out: [*]cap.Cap.Token = @ptrFromInt(@intFromPtr(mspan.ptr) + run_header_bytes);
        const n = try mintArenaTail(ctx, id, config, out[0..memory_cap]);
        std.mem.writeInt(u32, mspan[0..4], @intCast(n), .little);
    }
    if (virtio) |v| {
        const ispan = irq_run_span.?;
        const out: [*]cap.Cap.Token = @ptrFromInt(@intFromPtr(ispan.ptr) + run_header_bytes);
        var irq_i: u32 = 0;
        while (irq_i < irq_n) : (irq_i += 1) {
            const irq_cap: cap.Cap = .{
                .target = .{ .irq = .{ .irq = v.irq_base + irq_i, .bind = true, .peek = true } },
                .tag = .irq,
            };
            out[irq_i] = try ctx.mint(irq_cap, id);
        }
        std.mem.writeInt(u32, ispan[0..4], @intCast(irq_n), .little);
    }
}

/// run_header_bytes is the head of a capability run the launcher writes.
pub const run_header_bytes = handoff.run_header_bytes;

/// pttMount finds the cap_ptt mount, whose region the launcher fills with the
/// bootstrap page-table node capabilities.
fn pttMount(mounts: []const Mount) ?Mount {
    for (mounts) |m| switch (m.src) {
        .cap_ptt => return m,
        else => {},
    };
    return null;
}

/// memoryMount finds the cap_mem mount, whose region the launcher fills with
/// the memory run.
fn memoryMount(mounts: []const Mount) ?Mount {
    for (mounts) |m| switch (m.src) {
        .cap_mem => return m,
        else => {},
    };
    return null;
}

/// computeMount finds the cap_compute mount, whose region the launcher fills
/// with the compute run.
fn computeMount(mounts: []const Mount) ?Mount {
    for (mounts) |m| switch (m.src) {
        .cap_compute => return m,
        else => {},
    };
    return null;
}

/// mintArenaTail mints memory capabilities for the free tail of the boot arena,
/// decomposed into aligned power-of-two prefixes (which is all a memory
/// capability can name) and returns how many it wrote into `out`. It is what
/// lets the first process own the scratch it was not told a fixed address for.
fn mintArenaTail(ctx: *Ctx, id: ID, config: Config, out: []cap.Cap.Token) !usize {
    var n: usize = 0;
    // Mint the optional high physical range first, as one or more aligned
    // prefixes. Linuxemu recognizes it by its leading large token so it can
    // split its allocator at the physical discontinuity.
    if (config.high_len != 0 and out.len != 0) {
        var at = std.mem.alignForward(u64, config.high_base, page_bytes);
        var rem: u64 = config.high_len - (at - config.high_base);
        while (rem >= page_bytes and n < out.len) {
            var log: u6 = @intCast(std.math.log2_int(u64, rem));
            while (log > 12 and (at & ((@as(u64, 1) << log) - 1)) != 0) log -= 1;
            const bytes = @as(u64, 1) << log;
            const mem_cap: cap.Cap = .{
                .target = .{ .frames = .{
                    .prefix = .{ .start = @intCast(at), .log_size = log },
                    .read = true,
                    .write = true,
                    .execute = false,
                    .peek = true,
                } },
                .tag = .mem,
            };
            out[n] = try ctx.mint(mem_cap, id);
            n += 1;
            at += bytes;
            rem -= bytes;
        }
    }
    const free_start: u64 = @intCast(@intFromPtr(arena.ptr) + cursor);
    const free_len: u64 = @intCast(arena.len - cursor);
    // Align the tail to a block before decomposing it, so its first prefix is
    // at least one block and the window maps with blocks rather than leaves. A
    // leaf-mapped window cannot name a multi-page run to `ptnode_create`.
    const block_align: u64 = 2 * 1024 * 1024;
    var at = std.mem.alignForward(u64, free_start, block_align);
    if (at >= free_start + free_len) return n;
    var rem: u64 = free_len - (at - free_start);
    while (rem >= page_bytes and n < out.len) {
        var log: u6 = @intCast(std.math.log2_int(u64, rem));
        while (log > 12 and (at & ((@as(u64, 1) << log) - 1)) != 0) log -= 1;
        const bytes = @as(u64, 1) << log;
        const mem_cap: cap.Cap = .{
            .target = .{ .frames = .{
                .prefix = .{ .start = @intCast(config.resolve(config.resolve_ctx, at)), .log_size = log },
                .read = true,
                .write = true,
                .execute = false,
                .peek = true,
            } },
            .tag = .mem,
        };
        out[n] = try ctx.mint(mem_cap, id);
        n += 1;
        at += bytes;
        rem -= bytes;
    }
    return n;
}

/// handoff_domain separates the handoff entropy from the kernel's secret.
const handoff_domain = "dnu boot handoff entropy v1";

/// deriveHandoffEntropy turns a fresh draw into the value handed to ID 1. The
/// Ascon permutation is one-way, so the kernel secret is not recoverable from
/// it, and it is a different value, so a deterministic boot entropy source
/// cannot leak the secret by handing over the same bytes.
fn deriveHandoffEntropy(draw: [32]u8) [32]u8 {
    var st = std.crypto.core.Ascon(.native).init(@splat(0));
    st.addBytes(handoff_domain);
    st.addBytes(&draw);
    st.permute();
    var out: [32]u8 = undefined;
    st.extractBytes(&out);
    return out;
}

/// allocSpan carves a page-aligned, contiguous span of `len` bytes.
fn allocSpan(len: u64) ![]u8 {
    return allocSpanAligned(len, page_bytes);
}

/// allocSpanAligned carves a contiguous span whose address is aligned to
/// `alignment`.
fn allocSpanAligned(len: u64, alignment: u64) ![]u8 {
    const base = @intFromPtr(arena.ptr);
    const aligned_addr = std.mem.alignForward(usize, base + cursor, @as(usize, @intCast(alignment)));
    const aligned = aligned_addr - base;
    if (aligned + len > arena.len) return error.OutOfMemory;
    const span = arena[aligned..][0..@as(usize, @intCast(len))];
    cursor = aligned + @as(usize, @intCast(len));
    return span;
}

/// mapperPoolPages returns the page-table node pool sizes the launcher's
/// mapper needs for the image's initial mounts. The level-0 bound assumes
/// every mount can need leaf mappings; large block-aligned mounts use fewer.
fn mapperPoolPages(mounts: []const Mount) [3]u16 {
    var pages: u64 = 0;
    var entries: u64 = 0;
    for (mounts) |m| switch (m.src) {
        .handoff => {},
        else => {
            pages += m.len;
            entries += 1;
        },
    };
    // Handoff/capability/device spans mapped by handOffBoot and launch, not
    // listed as memory mounts in the task image.
    pages += 64;
    entries += 16;
    const l0_need = (pages + 511) / 512 + entries + 1;
    const l0 = nextPow2Clamp(l0_need, 256);
    // Sparse initial-mount regions each need their own interior node at
    // levels 1 and 2; keep enough headroom for the fixed handoff/device spans.
    const l1 = nextPow2Clamp(entries + 2, 8);
    const l2 = 2;
    return .{ l0, l1, l2 };
}

fn nextPow2Clamp(n: u64, limit: u16) u16 {
    var p: u64 = 1;
    while (p < n and p < limit) p <<= 1;
    return @intCast(@min(p, @as(u64, limit)));
}

/// capDevice finds the capability-service pipe among the machine's devices.
fn capDevice(devices: []const image_mod.Device) ?u64 {
    for (devices) |d| switch (d.kind) {
        .pipe => return d.data.pipe.phys,
        else => {},
    };
    return null;
}

/// uartDevice finds the console among the machine's devices.
fn uartDevice(devices: []const image_mod.Device) ?image_mod.Device.UART {
    for (devices) |d| switch (d.kind) {
        .uart => return d.data.uart,
        else => {},
    };
    return null;
}

/// virtioDevice finds the virtio-mmio window among the machine's devices.
fn virtioDevice(devices: []const image_mod.Device) ?image_mod.Device.Virtio {
    for (devices) |d| switch (d.kind) {
        .virtio => return d.data.virtio,
        else => {},
    };
    return null;
}

/// capPipe finds the pipe mount tagged `TAG_SVC_CAP`, the capability service's
/// queue, and returns the address the launcher attaches the server at.
fn capPipe(mounts: []const Mount) ?u64 {
    for (mounts) |m| {
        if (isCapPipe(m)) return m.dst;
    }
    return null;
}

/// isCapPipe reports whether `m` is a pipe mount tagged `TAG_SVC_CAP`.
fn isCapPipe(m: Mount) bool {
    switch (m.src) {
        .dev_pipe, .dev_dynpipe => {},
        else => return false,
    }
    for (m.tags) |tag| {
        if (std.mem.eql(u8, tag, image_mod.TAG_SVC_CAP)) return true;
    }
    return false;
}
