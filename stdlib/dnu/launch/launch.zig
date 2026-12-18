//! launch builds the first environment from the boot descriptor and runs it.
//! It assumes nothing about userspace: the thread, the page mappings, and the
//! capabilities all come from the image blob the host wrote. The only
//! things it knows are hardware facts (the arena, the UART, the virtio window)
//! and how to mint capabilities.
//!
//! The environment operations go through a `KernelAPI`, so the same launcher
//! drives the machine-mode kernel or a userspace parent using the capability
//! service. `KernelAPI` is an erased context and a table of function pointers;
//! `KernelClient` is the implementation over `svc.CapClient`.

const std = @import("std");
const mach = @import("dnu/mach");
const dev = @import("dnu/dev");
const svc = @import("dnu/svc");
const cap = svc.cap;
const handoff = @import("handoff.zig");
const image_mod = @import("image.zig");
const kernel_mod = @import("kernel.zig");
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
pub const mountMemoryTable = handoff.mountMemoryTable;
pub const MountedMemory = handoff.MountedMemory;
pub const ptt_slots = handoff.ptt_slots;
pub const ptt_pages = handoff.ptt_pages;
pub const max_memory_pieces = handoff.max_memory_pieces;
pub const memory_slots = handoff.memory_slots;
pub const cap_token_bytes = handoff.cap_token_bytes;

pub const LocalAddr = image_mod.LocalAddr;
pub const HWAddr = image_mod.HWAddr;
pub const Image = image_mod.Image;
pub const Device = image_mod.Device;
pub const Mount = image_mod.Mount;
pub const SourceType = Mount.SourceType;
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
pub const TAG_MEM = image_mod.TAG_MEM;
pub const TAG_COMPUTE = image_mod.TAG_COMPUTE;
pub const TAG_CAP_IRQ = image_mod.TAG_CAP_IRQ;
pub const TAG_CAP_PTT = image_mod.TAG_CAP_PTT;

/// save and load convert between a live unscheduled identity and an Image.
pub const Saver = save_mod.Saver;
pub const Loader = load_mod.Loader;
pub const save = save_mod.save;
pub const load = load_mod.load;

/// ID and KernelAPI are the launcher's view of an environment manager; they
/// live in `kernel.zig` beside the launcher.
pub const ID = kernel_mod.ID;
pub const KernelAPI = kernel_mod.API;
pub const KernelClient = kernel_mod.Client;
const prefix = kernel_mod.prefix;

/// page_bytes is the page size the launcher mounts at. It is a machine fact
/// the environment provides through `Config.page_bytes`; `launch` records it
/// here so the mount loops and the arena allocator agree.
var page_bytes: u64 = 4096;

/// arena is the RAM the boot may carve zero/fill/capability spans from.
/// `cursor` is the next free byte.
var arena: []align(4096) u8 = &.{};
var cursor: usize = 0;

var arena_alloc_marker: u8 = 0;

/// arenaAllocator exposes the launcher arena as a `std.mem.Allocator` so the
/// shared identity builder can allocate its page-table and mount pages.
fn arenaAllocator() std.mem.Allocator {
    return .{ .ptr = &arena_alloc_marker, .vtable = &arena_alloc_vtable };
}

const arena_alloc_vtable = std.mem.Allocator.VTable{
    .alloc = arenaAlloc,
    .resize = arenaResize,
    .remap = arenaRemap,
    .free = arenaFree,
};

fn arenaAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const align_bytes: u64 = alignment.toByteUnits();
    if (align_bytes > page_bytes) return null;
    const aligned = std.mem.alignForward(usize, cursor, @as(usize, @intCast(page_bytes)));
    const end = std.math.add(usize, aligned, len) catch return null;
    if (end > arena.len) return null;
    const ptr: [*]u8 = @ptrFromInt(@intFromPtr(arena.ptr) + aligned);
    cursor = end;
    return ptr;
}

fn arenaResize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
    return false;
}

fn arenaRemap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
    return null;
}

fn arenaFree(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {}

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
/// `KernelAPI` names memory with.
pub const Resolve = kernel_mod.Resolve;
const identityResolve = kernel_mod.identityResolve;

/// Config is the environment description `launch` actualizes against: the
/// machine facts its mounts are resolved with. The userspace layout itself is
/// a separate `Image` argument, so nothing here describes the program.
pub const Config = struct {
    /// arena is the RAM the launcher carves fill and capability mounts from.
    arena: []align(4096) u8 = &.{},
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
    /// hardware address the `KernelAPI` names memory with. The default is the
    /// identity, so a userspace launcher passes its own resources straight
    /// through; a machine-mode boot supplies one that subtracts its kernel
    /// offset.
    resolve: Resolve = identityResolve,
    /// resolve_ctx is the first argument `resolve` is called with.
    resolve_ctx: ?*anyopaque = null,
    /// shutdown_sink captures the root environment's final state when the
    /// launcher stops, or null to capture nothing.
    shutdown_sink: ?Sink = null,
};

/// launch builds and runs the environment `image` describes in the
/// environment `config` provides, returning the status it left in a0. The two
/// are separate: the image is the desired userspace layout, while the config
/// is the machine facts the launcher actualizes it against.
pub fn launch(api: KernelAPI, config: Config, image: Image) !u64 {
    // The environment describes the machine; refuse one that contradicts
    // itself. The image itself never names cores or memory, so these are the
    // only bounds the launcher checks.
    page_bytes = config.page_bytes;
    if (page_bytes == 0 or page_bytes & (page_bytes - 1) != 0) return error.InvalidConfig;
    if (config.max_cores == 0 or config.cores == 0 or config.cores > config.max_cores) return error.InvalidConfig;
    arena = config.arena;
    cursor = 0;

    const mounts = image.mounts;
    const thread = image.thread;

    // The capability service lives at a pipe device (`Device.pipe`) the boot
    // lists; a pipe mount tagged `TAG_SVC_CAP` in the image names a guest
    // address for the same queue and wins when it is present.
    const caps_addr = capPipe(mounts) orelse (capDevice(config.devices) orelse return error.InvalidConfig);

    const loader = load_mod.Loader{
        .api = api,
        .a = arenaAllocator(),
        .resolve = config.resolve,
        .resolve_ctx = config.resolve_ctx,
    };
    var builder = try load_mod.Builder.init(loader);
    defer builder.deinit();

    // The environment's state lives in a page the boot sets aside for it.
    const block = try allocSpan(page_bytes);
    const id = try builder.create(@intFromPtr(block.ptr));

    // Memory first: the spanned regions must exist before a handoff can point
    // at them. The capability-service pipe is not mounted here: its server
    // maps its own buffer when it attaches.
    for (mounts) |m| switch (m.src) {
        .seeded => |s| try api.mount(id, m.dst, s.phys, @as(u64, m.len) * page_bytes),
        .mem => |s| try api.mount(id, m.dst, s.phys, @as(u64, m.len) * page_bytes),
        .fill => |f| {
            const bytes = @as(u64, m.len) * page_bytes;
            const span = try allocSpan(bytes);
            @memset(span, f.byte);
            try api.mount(id, m.dst, config.resolve(config.resolve_ctx, @intFromPtr(span.ptr)), bytes);
        },
        .dev_pipe => |p| if (!isCapPipe(m)) try api.mount(id, m.dst, p.phys, @as(u64, m.len) * page_bytes),
        .dev_virtio => |v| try api.mount(id, m.dst, v.phys, @as(u64, v.pages) * page_bytes),
        .dev_dynpipe => |p| if (!isCapPipe(m)) try api.mount(id, m.dst, p.phys, @as(u64, m.len) * page_bytes),
        else => {},
    };

    // Then the first process's bootstrap resources.
    for (mounts) |m| switch (m.src) {
        .handoff => try handOffBoot(api, id, config, caps_addr, m.dst, image),
        else => {},
    };

    // Machine resources: the capability pipe, then every device. The
    // capability pipe's server maps its own buffer.
    try api.attachCapServer(id, caps_addr);
    for (config.devices) |d| switch (d.kind) {
        .uart => try api.mount(id, d.data.uart.phys, d.data.uart.phys, page_bytes),
        .virtio => try api.mount(id, d.data.virtio.phys, d.data.virtio.phys, @as(u64, d.data.virtio.pages) * page_bytes),
        .pipe, .dynpipe => {},
    };

    // The exact thread the adapter described.
    var state: mach.Thread = .{};
    @memcpy(std.mem.asBytes(&state), thread[0..@sizeOf(mach.Thread)]);
    try api.setState(id, state);

    // All the compute, then run.
    try api.schedSet(.{ .core = 0, .slice = cap.ThreadSlice.all() }, id);
    try api.run(id);
    const final = try api.getState(id);
    if (config.shutdown_sink) |sink| writeResult(sink, final);
    return final.ret();
}

/// handOffBoot materializes the resources the first process owns and builds
/// the `Handoff` that names them: the memory and compute capability runs, the
/// device interrupt run, the capability queue, and the mounts the child will
/// see. The handoff is laid out in a span mounted at `dst`, with every pointer
/// it carries made a guest address.
fn handOffBoot(api: KernelAPI, id: ID, config: Config, caps_addr: u64, dst: u64, image: Image) !void {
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
        try api.mount(id, m.dst, config.resolve(config.resolve_ctx, @intFromPtr(span.ptr)), map_len);
        const out: [*]cap.Cap.Token = @ptrFromInt(@intFromPtr(span.ptr) + run_header_bytes);
        var core_i: u32 = 0;
        while (core_i < core_n) : (core_i += 1) {
            const core_cap: cap.Cap = .{
                .target = .{ .time = .{ .slice = cap.ComputeSlice.all(core_i), .read = true, .write = true } },
                .tag = .time,
            };
            out[core_i] = try api.mint(core_cap, id);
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
        try api.mount(id, m.dst, config.resolve(config.resolve_ctx, @intFromPtr(span.ptr)), map_len);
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
        try api.mount(id, m.dst, config.resolve(config.resolve_ctx, @intFromPtr(span.ptr)), map_len);
        const out: [*]cap.Cap.Token = @ptrFromInt(@intFromPtr(span.ptr) + run_header_bytes);
        var lvl_i: u32 = 0;
        while (lvl_i < handoff.ptt_pages.len) : (lvl_i += 1) {
            const pages = handoff.ptt_pages[lvl_i];
            const ptt_span = try allocSpan(@as(u64, pages) * page_bytes);
            const tok = try api.ptnodeCreate(0, config.resolve(config.resolve_ctx, @intFromPtr(ptt_span.ptr)), pages, @intCast(lvl_i));
            out[lvl_i] = try api.pass(tok, id);
        }
        std.mem.writeInt(u32, span[0..4], @intCast(handoff.ptt_pages.len), .little);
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
        try api.mount(id, irqs_va, config.resolve(config.resolve_ctx, @intFromPtr(span.ptr)), span.len);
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
    try api.random(&entropy);
    var span_len: u64 = page_bytes;
    var built: ?handoff.Handoff = null;
    const span = blk: {
        while (true) {
            const s = try allocSpan(span_len);
            var fba = std.heap.FixedBufferAllocator.init(s);
            const child_image = Image{ .thread = image.thread, .mounts = child_mounts };
            built = handoff.Handoff.initSave(fba.allocator(), s.ptr, child_image, deriveHandoffEntropy(entropy)) catch |err| switch (err) {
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
    try api.mount(id, dst, config.resolve(config.resolve_ctx, @intFromPtr(span.ptr)), span.len);

    if (memory_run_span) |mspan| {
        const out: [*]cap.Cap.Token = @ptrFromInt(@intFromPtr(mspan.ptr) + run_header_bytes);
        const n = try mintArenaTail(api, id, config, out[0..memory_cap]);
        std.mem.writeInt(u32, mspan[0..4], @intCast(n), .little);
    }
    if (virtio) |v| {
        const ispan = irq_run_span.?;
        const out: [*]cap.Cap.Token = @ptrFromInt(@intFromPtr(ispan.ptr) + run_header_bytes);
        var irq_i: u32 = 0;
        while (irq_i < irq_n) : (irq_i += 1) {
            const irq_cap: cap.Cap = .{
                .target = .{ .irq = .{ .irq = v.irq_base + irq_i } },
                .tag = .irq,
            };
            out[irq_i] = try api.mint(irq_cap, id);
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
fn mintArenaTail(api: KernelAPI, id: ID, config: Config, out: []cap.Cap.Token) !usize {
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
                .target = .{ .shared = .{
                    .prefix = .{ .start = @intCast(at), .log_size = log },
                    .read = true,
                    .write = true,
                    .execute = false,
                } },
                .tag = .mem,
            };
            out[n] = try api.mint(mem_cap, id);
            n += 1;
            at += bytes;
            rem -= bytes;
        }
    }
    const free_start: u64 = @intCast(@intFromPtr(arena.ptr) + cursor);
    const free_len: u64 = @intCast(arena.len - cursor);
    var at = std.mem.alignForward(u64, free_start, page_bytes);
    var rem: u64 = free_len - (at - free_start);
    while (rem >= page_bytes and n < out.len) {
        var log: u6 = @intCast(std.math.log2_int(u64, rem));
        while (log > 12 and (at & ((@as(u64, 1) << log) - 1)) != 0) log -= 1;
        const bytes = @as(u64, 1) << log;
        const mem_cap: cap.Cap = .{
            .target = .{ .shared = .{
                .prefix = .{ .start = @intCast(config.resolve(config.resolve_ctx, at)), .log_size = log },
                .read = true,
                .write = true,
                .execute = false,
            } },
            .tag = .mem,
        };
        out[n] = try api.mint(mem_cap, id);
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
    const aligned = std.mem.alignForward(usize, cursor, @as(usize, @intCast(page_bytes)));
    if (aligned + len > arena.len) return error.OutOfMemory;
    const span = arena[aligned..][0..@as(usize, @intCast(len))];
    cursor = aligned + @as(usize, @intCast(len));
    return span;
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
