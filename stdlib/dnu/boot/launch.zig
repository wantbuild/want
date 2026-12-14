//! launch builds the first environment from the boot descriptor and runs it.
//! It assumes nothing about userspace: the thread, the page mappings, and the
//! capabilities all come from the `plan.BootPlan` blob the host wrote. The
//! only things it knows are hardware facts (the arena, the UART, the virtio
//! window) and how to mint capabilities.

const std = @import("std");
const mach = @import("dnu/mach");
const svc = @import("dnu/svc");
const cap = svc.cap;
const boot = @import("dnu/boot");
const plan = @import("dnu/plan");
const root = @import("dnu/kernel");

/// Slice and InitConfig are the boot-to-userspace handoff. They live in
/// `boot` so the `user` library shares the exact same type.
pub const Slice = boot.Slice;
pub const InitConfig = boot.InitConfig;

const Kernel = root.Kernel;

/// page_bytes is the page size the region and the mappings use.
const page_bytes: u64 = 4096;

/// arena is the RAM the boot may carve zero/fill/capability spans from.
/// `cursor` is the next free byte.
var arena: []align(4096) u8 = &.{};
var cursor: usize = 0;

/// Sink writes the final machine state somewhere the host can read it: shared
/// memory, the serial port, ... The boot supplies it.
pub const Sink = *const fn (bytes: []const u8) void;

/// shutdown carries the boot's sink to the kernel's shutdown hook, which is a
/// plain `fn (*Kernel, ID)`. A boot runs once.
var shutdown: struct { sink: ?Sink = null } = .{};

/// onShutdown is the kernel's shutdown hook: it writes the halting
/// environment's final state to the boot's sink, if one was given.
fn onShutdown(k: *Kernel, last: root.ID) void {
    const sink = shutdown.sink orelse return;
    const state = k.getState(last) catch return;
    const bytes = std.mem.asBytes(&state);
    var frame: [8 + @sizeOf(mach.Thread)]u8 = undefined;
    std.mem.writeInt(u32, frame[0..4], boot.result_magic, .little);
    std.mem.writeInt(u32, frame[4..8], @intCast(bytes.len), .little);
    @memcpy(frame[8..][0..bytes.len], bytes);
    sink(&frame);
}

/// Config is the machine facts `launch` needs beyond the descriptor. Every
/// userspace address comes from the plan, not here.
pub const Config = struct {
    /// plan is the descriptor at the fixed `plan_addr`.
    plan: *const plan.BootPlan,
    /// arena is the RAM zero/fill/capability mounts are carved from.
    arena: []align(4096) u8 = &.{},
    /// caps_addr is where the capability service pipe is mapped in ID 1.
    caps_addr: u64,
    /// uart_addr and uart_pages describe the console window.
    uart_addr: u64,
    uart_pages: u64 = 1,
    /// virtio_addr and virtio_pages describe the virtio-mmio window, when the
    /// machine has one.
    virtio_addr: u64 = 0,
    virtio_pages: u64 = 0,
    /// virtio_irq_base and virtio_irq_count describe the device interrupt
    /// lines the boot enables.
    virtio_irq_base: u32 = 0,
    virtio_irq_count: u32 = 0,
    /// round_cycles and slot_min_cycles configure the scheduler.
    round_cycles: u64,
    slot_min_cycles: u32,
    /// cores is how many harts to bring up.
    cores: u32 = 1,
    /// phys_offset is the offset from a kernel pointer to the physical address
    /// of the same byte: 0 when the kernel addresses memory directly (or by an
    /// identity map), or `kernel_vma` when the kernel runs at a high virtual
    /// address.
    phys_offset: u64 = 0,
    /// shutdown_sink captures the root environment's final state when the
    /// kernel shuts down, or null to capture nothing.
    shutdown_sink: ?Sink = null,
};

/// launch builds and runs the first environment, returning the status it left
/// in a0.
pub fn launch(k: *Kernel, config: Config) !u64 {
    const bp = config.plan;
    arena = config.arena;
    cursor = 0;

    const plan_base = @intFromPtr(bp);
    const thread = @as([*]const u8, @ptrFromInt(plan_base + bp.thread_off))[0..bp.thread_len];
    const mounts = @as([*]const plan.BootMount, @ptrFromInt(plan_base + bp.mounts_off))[0..bp.num_mounts];

    // The environment's state lives in a page the boot sets aside for it.
    const block = try allocSpan(page_bytes);
    try k.reserve(@intFromPtr(block.ptr) - config.phys_offset);
    const id = try k.create(0, @intFromPtr(block.ptr) - config.phys_offset, null);
    shutdown = .{ .sink = config.shutdown_sink };
    k.shutdown_hook = onShutdown;

    // Memory first: the spanned regions must exist before a handoff can point
    // at them.
    for (mounts) |m| switch (m.kind) {
        .mem => try k.mount(id, m.dst, m.arg, m.len),
        .zero => {
            const span = try allocSpan(m.len);
            @memset(span, 0);
            try k.mount(id, m.dst, @intFromPtr(span.ptr) - config.phys_offset, m.len);
        },
        .fill => {
            const span = try allocSpan(m.len);
            @memset(span, @intCast(m.arg));
            try k.mount(id, m.dst, @intFromPtr(span.ptr) - config.phys_offset, m.len);
        },
        else => {},
    };

    // Then the first process's bootstrap resources.
    for (mounts) |m| switch (m.kind) {
        .handoff => try handOffBoot(k, id, config, m.dst, mounts),
        else => {},
    };

    // Machine resources: the capability pipe, the UART, and the virtio window.
    try k.attachCapServer(id, config.caps_addr);
    try k.mount(id, config.uart_addr, config.uart_addr, config.uart_pages * page_bytes);
    if (config.virtio_pages != 0) {
        try k.mount(id, config.virtio_addr, config.virtio_addr, config.virtio_pages * page_bytes);
    }

    // The exact thread the adapter described.
    var state: mach.Thread = .{};
    @memcpy(std.mem.asBytes(&state), thread[0..@sizeOf(mach.Thread)]);
    try k.setState(id, state);

    // All the compute, then run.
    try k.schedSet(.{ .core = 0, .slice = cap.ThreadSlice.all() }, id);
    try k.run(0);
    return (try k.getState(id)).ret();
}

/// handOffBoot builds the `InitConfig` the first process bootstraps from. Its
/// resources are machine facts, known here, not a userspace choice: the free
/// arena tail as memory, one full-compute slice per core, the console, and the
/// device interrupt lines. It is what the boot always handed PID 1.
fn handOffBoot(k: *Kernel, id: anytype, config: Config, dst: u64, mounts: []const plan.BootMount) !void {
    const mem_max: usize = boot.max_memory_pieces;
    const core_n: usize = config.cores;
    const uart_n: usize = 1;
    const irq_n: usize = config.virtio_irq_count;
    // One map entry per boot-installed physical region. The guest uses the map
    // to translate a region's virtual base to the physical address its
    // device-visible virtio descriptors carry.
    var map_n: usize = 0;
    for (mounts) |m| {
        if (m.kind == .mem) map_n += 1;
    }
    const head: u64 = std.mem.alignForward(u64, @sizeOf(InitConfig), 16);
    const tokens_off = head;
    const map_off = std.mem.alignForward(u64, tokens_off + @as(u64, mem_max + core_n + uart_n + irq_n) * @sizeOf(cap.Cap.Token), @as(u64, @alignOf(boot.MapEntry)));
    const span_len = std.mem.alignForward(u64, map_off + @as(u64, map_n) * @sizeOf(boot.MapEntry), page_bytes);
    const span = try allocSpan(span_len);
    try k.mount(id, dst, @intFromPtr(span.ptr) - config.phys_offset, span_len);
    // The kernel writes the tokens/map at its own address for `span`; the guest
    // reads them at `dst`, so the `InitConfig` slices name guest addresses.
    const tokens: [*]cap.Cap.Token = @ptrFromInt(@intFromPtr(span.ptr) + tokens_off);
    const tokens_va: [*]cap.Cap.Token = @ptrFromInt(dst + tokens_off);
    const map: [*]boot.MapEntry = @ptrFromInt(@intFromPtr(span.ptr) + map_off);
    const map_va: [*]boot.MapEntry = @ptrFromInt(dst + map_off);

    // Memory: the free arena tail, after every other mapping and this span.
    const mem_n = mintArenaTail(k, id, config, tokens[0..mem_max]);

    var n: usize = mem_n;
    var core_i: u32 = 0;
    while (core_i < core_n) : (core_i += 1) {
        const core_cap: cap.Cap = .{
            .target = .{ .time = .{ .slice = cap.ComputeSlice.all(core_i), .read = true, .write = true } },
            .tag = .time,
        };
        tokens[n] = k.mint(core_cap, id);
        n += 1;
    }
    const uart_cap: cap.Cap = .{
        .target = .{ .shared = .{
            .prefix = prefix(config.uart_addr, config.uart_pages * page_bytes),
            .read = true,
            .write = true,
            .execute = false,
        } },
        .tag = .mem,
    };
    tokens[n] = k.mint(uart_cap, id);
    n += 1;
    var irq_i: u32 = 0;
    while (irq_i < irq_n) : (irq_i += 1) {
        const irq_cap: cap.Cap = .{
            .target = .{ .irq = .{ .irq = config.virtio_irq_base + irq_i } },
            .tag = .irq,
        };
        tokens[n] = k.mint(irq_cap, id);
        n += 1;
    }

    var map_i: usize = 0;
    for (mounts) |m| {
        if (m.kind != .mem) continue;
        map[map_i] = .{ .va = m.dst, .phys = m.arg, .len = m.len };
        map_i += 1;
    }

    var entropy: [32]u8 = undefined;
    try k.env.random(&entropy);
    const cfg: *InitConfig = @ptrFromInt(@intFromPtr(span.ptr));
    cfg.* = .{
        .cap_queue = Slice(u8).init(@as([*]u8, @ptrFromInt(config.caps_addr))[0..cap.Client.pipe_config.size()]),
        .memory = boot.TokenSlice.init(tokens_va[0..mem_n]),
        .entropy = deriveHandoffEntropy(entropy),
        .cores = boot.Slice(cap.Cap.Token).init(tokens_va[mem_n..][0..core_n]),
        .uarts = boot.Slice(cap.Cap.Token).init(tokens_va[mem_n + core_n ..][0..uart_n]),
        .timers = boot.Slice(cap.Cap.Token).empty(),
        .irqs = boot.Slice(cap.Cap.Token).init(tokens_va[mem_n + core_n + uart_n ..][0..irq_n]),
        .mmap = boot.Slice(boot.MapEntry).init(map_va[0..map_n]),
    };
}

/// mintArenaTail mints memory capabilities for the free tail of the boot arena,
/// decomposed into aligned power-of-two prefixes (which is all a memory
/// capability can name) and returns how many it wrote into `out`. It is what
/// lets the first process own the scratch it was not told a fixed address for.
fn mintArenaTail(k: *Kernel, id: anytype, config: Config, out: []cap.Cap.Token) usize {
    const free_start: u64 = @intCast(@intFromPtr(arena.ptr) + cursor);
    const free_len: u64 = @intCast(arena.len - cursor);
    var n: usize = 0;
    var at = std.mem.alignForward(u64, free_start, page_bytes);
    var rem: u64 = free_len - (at - free_start);
    while (rem >= page_bytes and n < out.len) {
        var log: u6 = @intCast(std.math.log2_int(u64, rem));
        while (log > 12 and (at & ((@as(u64, 1) << log) - 1)) != 0) log -= 1;
        const bytes = @as(u64, 1) << log;
        const mem_cap: cap.Cap = .{
            .target = .{ .shared = .{
                .prefix = .{ .start = @intCast(at - config.phys_offset), .log_size = log },
                .read = true,
                .write = true,
                .execute = false,
            } },
            .tag = .mem,
        };
        out[n] = k.mint(mem_cap, id);
        n += 1;
        at += bytes;
        rem -= bytes;
    }
    return n;
}

/// prefix names the span `[start, start + bytes)`. `log_size` is rounded up to
/// a power of two, so `mount` may map a few trailing pages of the region.
fn prefix(start: u64, bytes: u64) cap.MemPrefix {
    const log_size: u6 = @intCast(std.math.log2_int_ceil(u64, bytes));
    return .{ .start = @intCast(start), .log_size = log_size };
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
