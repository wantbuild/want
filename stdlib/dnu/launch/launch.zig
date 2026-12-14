//! launch builds the first environment from the boot descriptor and runs it.
//! It assumes nothing about userspace: the thread, the page mappings, and the
//! capabilities all come from the `plan.BootPlan` blob the host wrote. The
//! only things it knows are hardware facts (the arena, the UART, the virtio
//! window) and how to mint capabilities.
//!
//! The environment operations go through a `KernelAPI`, so the same launcher
//! drives the machine-mode kernel or a userspace parent using the capability
//! service. `KernelAPI` is an erased context and a table of function pointers;
//! `KernelClient` is the implementation over `svc.CapClient`.

const std = @import("std");
const mach = @import("dnu/mach");
const svc = @import("dnu/svc");
const cap = svc.cap;
const handoff = @import("handoff.zig");
const plan = @import("dnu/plan");

/// Slice and InitConfig are the boot-to-userspace handoff. They live beside
/// the launcher so the boot and the `user` library share the exact same type.
pub const Slice = handoff.Slice;
pub const TokenSlice = handoff.TokenSlice;
pub const InitConfig = handoff.InitConfig;
pub const MapEntry = handoff.MapEntry;
pub const regionPhys = handoff.regionPhys;
pub const mountMemory = handoff.mountMemory;
pub const max_memory_pieces = handoff.max_memory_pieces;

/// ID identifies an environment.
pub const ID = cap.Identity;

/// KernelAPI is the launcher's view of an environment manager: an erased
/// `userdata` pointer and the table of operations that act on it.
pub const KernelAPI = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// create makes a new environment under `parent`. `control_block` is
        /// the address of the page set aside for its state: a hardware address
        /// for the machine kernel, a virtual address for a userspace caller.
        /// The implementation owns reserving or minting that page.
        create: *const fn (userdata: ?*anyopaque, parent: ID, control_block: u64, config: ?cap.ECallConfig) anyerror!ID,
        /// mount maps `bytes` starting at `hw` at `at` in `id`'s space.
        mount: *const fn (userdata: ?*anyopaque, id: ID, at: u64, hw: u64, bytes: u64) anyerror!void,
        /// attachCapServer gives `id` its capability service at `addr`.
        attachCapServer: *const fn (userdata: ?*anyopaque, id: ID, addr: u64) anyerror!void,
        /// getState reads `id`'s hart state.
        getState: *const fn (userdata: ?*anyopaque, id: ID) anyerror!mach.Thread,
        /// setState installs `id`'s hart state.
        setState: *const fn (userdata: ?*anyopaque, id: ID, state: mach.Thread) anyerror!void,
        /// schedSet puts `id` in `slice`.
        schedSet: *const fn (userdata: ?*anyopaque, slice: cap.ComputeSlice, id: ID) anyerror!void,
        /// run hands control to the implementation until `id` finishes. The
        /// kernel runs its scheduler; a userspace parent waits for the child.
        run: *const fn (userdata: ?*anyopaque, id: ID) anyerror!void,
        /// mint seals `c` for `id`.
        mint: *const fn (userdata: ?*anyopaque, c: cap.Cap, id: ID) anyerror!cap.Cap.Token,
        /// random fills `buf` from the implementation's entropy source.
        random: *const fn (userdata: ?*anyopaque, buf: []u8) anyerror!void,
    };

    pub fn create(self: KernelAPI, parent: ID, control_block: u64, config: ?cap.ECallConfig) anyerror!ID {
        return self.vtable.create(self.userdata, parent, control_block, config);
    }

    pub fn mount(self: KernelAPI, id: ID, at: u64, hw: u64, bytes: u64) anyerror!void {
        return self.vtable.mount(self.userdata, id, at, hw, bytes);
    }

    pub fn attachCapServer(self: KernelAPI, id: ID, addr: u64) anyerror!void {
        return self.vtable.attachCapServer(self.userdata, id, addr);
    }

    pub fn getState(self: KernelAPI, id: ID) anyerror!mach.Thread {
        return self.vtable.getState(self.userdata, id);
    }

    pub fn setState(self: KernelAPI, id: ID, state: mach.Thread) anyerror!void {
        return self.vtable.setState(self.userdata, id, state);
    }

    pub fn schedSet(self: KernelAPI, slice: cap.ComputeSlice, id: ID) anyerror!void {
        return self.vtable.schedSet(self.userdata, slice, id);
    }

    pub fn run(self: KernelAPI, id: ID) anyerror!void {
        return self.vtable.run(self.userdata, id);
    }

    pub fn mint(self: KernelAPI, c: cap.Cap, id: ID) anyerror!cap.Cap.Token {
        return self.vtable.mint(self.userdata, c, id);
    }

    pub fn random(self: KernelAPI, buf: []u8) anyerror!void {
        return self.vtable.random(self.userdata, buf);
    }
};

/// page_bytes is the page size the region and the mappings use.
const page_bytes: u64 = 4096;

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
    /// launcher stops, or null to capture nothing.
    shutdown_sink: ?Sink = null,
};

/// Mount is one thing the launcher makes appear at `dst` in the new
/// environment. Everything is carried in the data; the launcher assumes no
/// userspace address.
pub const Mount = struct {
    dst: u64,
    src: Source,

    pub const Source = union(enum) {
        /// Host-provided bytes: `len` hardware bytes at `phys` appear at dst.
        mem: struct { phys: u64, len: u64 },
        /// Kernel-provided zeroed pages.
        zero: u64,
        /// Kernel-provided pages filled with `byte`.
        fill: struct { byte: u8, len: u64 },
        /// The launcher builds an `InitConfig` at dst over the resources it
        /// owns: the free arena tail, compute slices, the console, and IRQs.
        handoff: void,
    };
};

/// Image is the whole description of the new environment.
pub const Image = struct {
    /// thread is its exact initial `mach.Thread`, as raw bytes.
    thread: []const u8,
    /// mounts are applied in order. A `mem` mount's `phys` names bytes in one
    /// of `loaders`.
    mounts: []const Mount,
    /// loaders are host blobs QEMU copies to fixed hardware addresses before
    /// the machine starts. A program is loaded at the top of RAM; a fixed
    /// region (a scenario, say) is loaded at its own address.
    loaders: []const Loader = &.{},

    pub const Loader = struct {
        bytes: []const u8,
        addr: u64,
    };
};

/// launch builds and runs the first environment, returning the status it left
/// in a0.
pub fn launch(api: KernelAPI, config: Config) !u64 {
    const bp = config.plan;
    arena = config.arena;
    cursor = 0;

    const plan_base = @intFromPtr(bp);
    const thread = @as([*]const u8, @ptrFromInt(plan_base + bp.thread_off))[0..bp.thread_len];
    const mounts = @as([*]const plan.BootMount, @ptrFromInt(plan_base + bp.mounts_off))[0..bp.num_mounts];

    // The environment's state lives in a page the boot sets aside for it.
    const block = try allocSpan(page_bytes);
    const id = try api.create(0, @intFromPtr(block.ptr) - config.phys_offset, null);

    // Memory first: the spanned regions must exist before a handoff can point
    // at them.
    for (mounts) |m| switch (m.kind) {
        .mem => try api.mount(id, m.dst, m.arg, m.len),
        .zero => {
            const span = try allocSpan(m.len);
            @memset(span, 0);
            try api.mount(id, m.dst, @intFromPtr(span.ptr) - config.phys_offset, m.len);
        },
        .fill => {
            const span = try allocSpan(m.len);
            @memset(span, @intCast(m.arg));
            try api.mount(id, m.dst, @intFromPtr(span.ptr) - config.phys_offset, m.len);
        },
        else => {},
    };

    // Then the first process's bootstrap resources.
    for (mounts) |m| switch (m.kind) {
        .handoff => try handOffBoot(api, id, config, m.dst, mounts),
        else => {},
    };

    // Machine resources: the capability pipe, the UART, and the virtio window.
    try api.attachCapServer(id, config.caps_addr);
    try api.mount(id, config.uart_addr, config.uart_addr, config.uart_pages * page_bytes);
    if (config.virtio_pages != 0) {
        try api.mount(id, config.virtio_addr, config.virtio_addr, config.virtio_pages * page_bytes);
    }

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

/// handOffBoot builds the `InitConfig` the first process bootstraps from. Its
/// resources are machine facts, known here, not a userspace choice: the free
/// arena tail as memory, one full-compute slice per core, the console, and the
/// device interrupt lines. It is what the boot always handed PID 1.
fn handOffBoot(api: KernelAPI, id: ID, config: Config, dst: u64, mounts: []const plan.BootMount) !void {
    const mem_max: usize = handoff.max_memory_pieces;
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
    const map_off = std.mem.alignForward(u64, tokens_off + @as(u64, mem_max + core_n + uart_n + irq_n) * @sizeOf(cap.Cap.Token), @as(u64, @alignOf(handoff.MapEntry)));
    const span_len = std.mem.alignForward(u64, map_off + @as(u64, map_n) * @sizeOf(handoff.MapEntry), page_bytes);
    const span = try allocSpan(span_len);
    try api.mount(id, dst, @intFromPtr(span.ptr) - config.phys_offset, span_len);
    // The kernel writes the tokens/map at its own address for `span`; the guest
    // reads them at `dst`, so the `InitConfig` slices name guest addresses.
    const tokens: [*]cap.Cap.Token = @ptrFromInt(@intFromPtr(span.ptr) + tokens_off);
    const tokens_va: [*]cap.Cap.Token = @ptrFromInt(dst + tokens_off);
    const map: [*]handoff.MapEntry = @ptrFromInt(@intFromPtr(span.ptr) + map_off);
    const map_va: [*]handoff.MapEntry = @ptrFromInt(dst + map_off);

    // Memory: the free arena tail, after every other mapping and this span.
    const mem_n = try mintArenaTail(api, id, config, tokens[0..mem_max]);

    var n: usize = mem_n;
    var core_i: u32 = 0;
    while (core_i < core_n) : (core_i += 1) {
        const core_cap: cap.Cap = .{
            .target = .{ .time = .{ .slice = cap.ComputeSlice.all(core_i), .read = true, .write = true } },
            .tag = .time,
        };
        tokens[n] = try api.mint(core_cap, id);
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
    tokens[n] = try api.mint(uart_cap, id);
    n += 1;
    var irq_i: u32 = 0;
    while (irq_i < irq_n) : (irq_i += 1) {
        const irq_cap: cap.Cap = .{
            .target = .{ .irq = .{ .irq = config.virtio_irq_base + irq_i } },
            .tag = .irq,
        };
        tokens[n] = try api.mint(irq_cap, id);
        n += 1;
    }

    var map_i: usize = 0;
    for (mounts) |m| {
        if (m.kind != .mem) continue;
        map[map_i] = .{ .va = m.dst, .phys = m.arg, .len = m.len };
        map_i += 1;
    }

    var entropy: [32]u8 = undefined;
    try api.random(&entropy);
    const cfg: *InitConfig = @ptrFromInt(@intFromPtr(span.ptr));
    cfg.* = .{
        .cap_queue = Slice(u8).init(@as([*]u8, @ptrFromInt(config.caps_addr))[0..cap.Client.pipe_config.size()]),
        .memory = handoff.TokenSlice.init(tokens_va[0..mem_n]),
        .entropy = deriveHandoffEntropy(entropy),
        .cores = handoff.Slice(cap.Cap.Token).init(tokens_va[mem_n..][0..core_n]),
        .uarts = handoff.Slice(cap.Cap.Token).init(tokens_va[mem_n + core_n ..][0..uart_n]),
        .timers = handoff.Slice(cap.Cap.Token).empty(),
        .irqs = handoff.Slice(cap.Cap.Token).init(tokens_va[mem_n + core_n + uart_n ..][0..irq_n]),
        .mmap = handoff.Slice(handoff.MapEntry).init(map_va[0..map_n]),
    };
}

/// mintArenaTail mints memory capabilities for the free tail of the boot arena,
/// decomposed into aligned power-of-two prefixes (which is all a memory
/// capability can name) and returns how many it wrote into `out`. It is what
/// lets the first process own the scratch it was not told a fixed address for.
fn mintArenaTail(api: KernelAPI, id: ID, config: Config, out: []cap.Cap.Token) !usize {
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
        out[n] = try api.mint(mem_cap, id);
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

/// KernelClient is a `KernelAPI` over the capability service. The launcher's
/// arena is in the caller's own address space, so the control block and
/// mapping addresses are virtual: a caller must leave `Config.phys_offset`
/// zero. `root` is the child the launcher creates; subsequent operations name
/// it with the capability `create` returned.
pub const KernelClient = struct {
    client: *svc.CapClient,
    io: std.Io,
    me: cap.IdentityCap,
    root: ?cap.IdentityCap = null,

    const Error = error{ UnknownIdentity, Unsupported };

    const vtable: KernelAPI.VTable = .{
        .create = create,
        .mount = mount,
        .attachCapServer = attachCapServer,
        .getState = getState,
        .setState = setState,
        .schedSet = schedSet,
        .run = run,
        .mint = mint,
        .random = random,
    };

    /// init wraps a capability client and the identity it was issued.
    pub fn init(client: *svc.CapClient, io: std.Io, me: cap.IdentityCap) KernelClient {
        return .{ .client = client, .io = io, .me = me };
    }

    /// fromClient asks the service who the caller is, then wraps it.
    pub fn fromClient(client: *svc.CapClient, io: std.Io) !KernelClient {
        return init(client, io, try client.whoami(io));
    }

    /// kernelAPI erases this adapter for `launch`.
    pub fn kernelAPI(self: *KernelClient) KernelAPI {
        return .{ .userdata = self, .vtable = &vtable };
    }

    /// api is an alias for `kernelAPI`.
    pub fn api(self: *KernelClient) KernelAPI {
        return self.kernelAPI();
    }

    fn selfOf(ctx: ?*anyopaque) *KernelClient {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn rootOf(self: *KernelClient) !cap.IdentityCap {
        return self.root orelse error.UnknownIdentity;
    }

    fn create(ctx: ?*anyopaque, _: ID, control_block: u64, config: ?cap.ECallConfig) anyerror!ID {
        const self = selfOf(ctx);
        const block = try self.client.mint_space(self.io, control_block, page_bytes);
        // The kernel owns the control block after create, so the caller must
        // not keep it mapped in its own space.
        const block_prefix: cap.MemPrefix = .{ .start = @intCast(control_block), .log_size = 12 };
        self.client.unmount(self.io, self.me.cap, block_prefix) catch {};
        const child = try self.client.create(self.io, block, config);
        self.root = child;
        return child.id;
    }

    fn mount(ctx: ?*anyopaque, id: ID, at: u64, hw: u64, bytes: u64) anyerror!void {
        const self = selfOf(ctx);
        const root = try self.rootOf();
        if (id != root.id) return error.UnknownIdentity;
        const contents = try self.client.mint_space(self.io, hw, bytes);
        const dst = prefix(at, bytes);
        _ = try self.client.mount(self.io, root.cap, dst, contents, bytes);
    }

    fn attachCapServer(ctx: ?*anyopaque, _: ID, _: u64) anyerror!void {
        // The capability server attaches the child's service at create time.
        _ = ctx;
    }

    fn getState(ctx: ?*anyopaque, id: ID) anyerror!mach.Thread {
        const self = selfOf(ctx);
        const root = try self.rootOf();
        if (id != root.id) return error.UnknownIdentity;
        return self.client.getState(self.io, root.cap);
    }

    fn setState(ctx: ?*anyopaque, id: ID, state: mach.Thread) anyerror!void {
        const self = selfOf(ctx);
        const root = try self.rootOf();
        if (id != root.id) return error.UnknownIdentity;
        try self.client.setState(self.io, root.cap, state);
    }

    fn schedSet(ctx: ?*anyopaque, slice: cap.ComputeSlice, id: ID) anyerror!void {
        const self = selfOf(ctx);
        const root = try self.rootOf();
        if (id != root.id) return error.UnknownIdentity;
        _ = slice;
        const compute = try self.client.mint_compute(self.io);
        try self.client.schedSet(self.io, compute, root.cap);
    }

    fn run(ctx: ?*anyopaque, id: ID) anyerror!void {
        const self = selfOf(ctx);
        const root = try self.rootOf();
        if (id != root.id) return error.UnknownIdentity;
        _ = try self.client.waitFor(self.io, root.cap);
    }

    fn mint(ctx: ?*anyopaque, c: cap.Cap, _: ID) anyerror!cap.Cap.Token {
        const self = selfOf(ctx);
        return switch (c.tag) {
            .mem => try self.client.mint_space(self.io, c.target.shared.prefix.start, c.target.shared.prefix.bytes()),
            .time => try self.client.mint_compute(self.io),
            else => error.Unsupported,
        };
    }

    fn random(ctx: ?*anyopaque, _: []u8) anyerror!void {
        _ = ctx;
        return error.Unsupported;
    }
};
