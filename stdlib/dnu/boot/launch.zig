//! launch is the boot's bring-up of the first process. It loads the init ELF
//! into a fixed region of hardware memory, `mount`s its segments and the stack
//! into ID 1, attaches the capability service, mints the resources the first
//! process may hand out, sets the hart state, schedules, and runs.
//!
//! The kernel is machine mode, so a span in the region is already physical: the
//! loader fills it directly and hands its address to `Kernel.mount`. Nothing is
//! mapped into kernel virtual memory, and nothing is unmapped after.
//!
//! The boot knows nothing about scenarios, scratch, or the services the first
//! process hosts. It maps the program, its stack, the capability pipe, the
//! UART, and whatever host data the descriptor names, then hands over
//! capabilities: memory, compute, and the UART. Everything else is userspace's.

const std = @import("std");
const mach = @import("dnu/mach");
const svc = @import("dnu/svc");
const cap = svc.cap;
const boot = @import("dnu/boot");
const root = @import("dnu/kernel");
const elf = mach.elf;

/// Slice and InitConfig are the boot-to-userspace handoff. They are named by
/// the `boot` module so the `user` library can share the same type without an
/// import cycle.
pub const Slice = boot.Slice;
pub const InitConfig = boot.InitConfig;

const Kernel = root.Kernel;

/// page_bytes is the page size the region and the mappings use.
const page_bytes: u64 = 4096;

/// arena is the RAM the first process's memory is built in. It is not a BSS
/// array: the boot reads its extent from the boot descriptor, so the same boot
/// runs a tiny program or a full-sized one. `cursor` is the next free byte.
var arena: []align(4096) u8 = &.{};
var cursor: usize = 0;

/// Config is what the boot program tells the launcher. It names only the
/// machine resources and the host data; the first process's services are not
/// the boot's business.
pub const Config = struct {
    /// image is the static riscv64 ELF of the first process.
    image: []const u8,
    /// arena is the RAM the first process's memory is carved from. Its free
    /// tail becomes the `memory` capability.
    arena: []align(4096) u8 = &.{},
    /// stack_top and stack_pages describe the first process's stack.
    stack_top: u64,
    stack_pages: u64,
    /// caps_addr is where the capability service pipe is mapped in ID 1.
    caps_addr: u64,
    /// uart_addr and uart_pages describe the console device the boot maps into
    /// the first process so a console server can drive it directly.
    uart_addr: u64,
    uart_pages: u64 = 1,
    /// virtio_addr and virtio_pages describe the virtio-mmio register window the
    /// boot maps into the first process, when the machine has one. The amd64
    /// `pc` machine does not: its virtio devices are PCI and out of scope here.
    virtio_addr: u64 = 0,
    virtio_pages: u64 = 0,
    /// virtio_irq_base and virtio_irq_count describe the device interrupt lines
    /// the boot enables and mints capabilities for, in device-slot order.
    virtio_irq_base: u32 = 0,
    virtio_irq_count: u32 = 0,
    /// round_cycles is how long a full round of a core runs, in the runner's
    /// units, and slot_min_cycles is the shortest a timeslice may be.
    round_cycles: u64,
    slot_min_cycles: u32,
    /// cores is how many hardware threads to bring up. The first process gets
    /// one full-core time-slice capability per core.
    cores: u32 = 1,
    /// scenario_addr, scenario_max, and scenario_va describe an optional blob
    /// the host loaded with QEMU's `-device loader`. It is host data, not boot
    /// logic: the boot maps it and tells the first process where it is.
    scenario_addr: u64 = 0,
    scenario_max: u64 = 0,
    scenario_va: u64 = 0,
    /// phys_offset is the offset from a kernel pointer to the physical address
    /// of the same byte: 0 when the kernel addresses memory directly (or by an
    /// identity map), or `kernel_vma` when the kernel runs at a high virtual
    /// address. Capabilities name physical addresses, so the free arena tail
    /// is lowered by it.
    phys_offset: u64 = 0,
};

/// launch builds and runs the first environment, returning the status it left
/// in a0.
pub fn launch(k: *Kernel, config: Config) !u64 {
    arena = config.arena;
    cursor = 0;

    // Copy the ELF into the arena, then map each segment where it belongs.
    var segments: [8]elf.Segment = undefined;
    const loaded = try elf.loadInto(config.arena, config.image, &segments);
    cursor = loaded.used;

    // The root environment's state lives in a page the boot sets aside for it.
    const block = try allocSpan(page_bytes);
    try k.reserve(@intFromPtr(block.ptr) - config.phys_offset);
    const id = try k.create(0, @intFromPtr(block.ptr) - config.phys_offset, null);
    for (loaded.segments) |seg| {
        try k.mount(id, seg.at, seg.start - config.phys_offset, seg.bytes);
    }

    // The stack is one contiguous span of the same region.
    const stack_len = config.stack_pages * page_bytes;
    const stack = try allocSpan(stack_len);
    try k.mount(id, config.stack_top - stack_len, @intFromPtr(stack.ptr) - config.phys_offset, stack_len);

    // The capability service's pipe, mapped into the kernel and the guest.
    try k.attachCapServer(id, config.caps_addr);

    // The UART, mapped so userspace can drive it directly.
    try k.mount(id, config.uart_addr, config.uart_addr, config.uart_pages * page_bytes);

    // The virtio-mmio register window, when the machine has one, so a driver in
    // the first process can reach a device's registers.
    if (config.virtio_pages != 0) {
        try k.mount(id, config.virtio_addr, config.virtio_addr, config.virtio_pages * page_bytes);
    }

    // The host's scenario region, if any.
    if (config.scenario_max != 0) {
        try k.mount(id, config.scenario_va, config.scenario_addr, config.scenario_max);
    }

    // The resources the first process may hand out: the free tail of the
    // arena, one full-core compute slice per core, and the UART. Nothing here
    // is test logic; the first process decides what to do with them.
    const free_start: u64 = @intCast(@intFromPtr(arena.ptr) + cursor);
    const free_len: u64 = @intCast(arena.len - cursor);
    const uart_cap: cap.Cap = .{
        .target = .{ .shared = .{
            .prefix = prefix(config.uart_addr, config.uart_pages * page_bytes),
            .read = true,
            .write = true,
            .execute = false,
        } },
        .tag = .mem,
    };

    // The `InitConfig` and the capability tokens it names live at the top of
    // the first process's stack, just below the guard the register save needs.
    // The span holds the struct plus one token per memory piece, one per core,
    // the UART, and one per interrupt line.
    const tok_base: u64 = boot.max_memory_pieces;
    const tok_count: u64 = tok_base + @as(u64, config.cores) + 1 + config.virtio_irq_count;
    const cfg_span: u64 = std.mem.alignForward(
        u64,
        @as(u64, @sizeOf(InitConfig)) + tok_count * @as(u64, @sizeOf(cap.Cap.Token)),
        16,
    );
    const cfg_va = config.stack_top - cfg_span;
    const cfg: *InitConfig = @ptrFromInt(@intFromPtr(stack.ptr) + stack_len - cfg_span);
    const tokens_va: [*]cap.Cap.Token = @ptrFromInt(cfg_va + @sizeOf(InitConfig));
    const tokens_phys: [*]cap.Cap.Token = @ptrFromInt(@intFromPtr(cfg) + @sizeOf(InitConfig));
    // The free arena tail is one range, but a capability names only an aligned
    // power-of-two prefix. Decompose the tail into such prefixes and mint one
    // capability each, so the first process gets the whole tail instead of the
    // largest single prefix that fits.
    var mem_n: u64 = 0;
    var at = std.mem.alignForward(u64, free_start, page_bytes);
    var rem: u64 = free_len - (at - free_start);
    while (rem >= page_bytes and mem_n < boot.max_memory_pieces) {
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
        tokens_phys[mem_n] = k.mint(mem_cap, id);
        mem_n += 1;
        at += bytes;
        rem -= bytes;
    }
    // One full-core time slice per core, then the UART.
    var core_i: u32 = 0;
    while (core_i < config.cores) : (core_i += 1) {
        const core_cap: cap.Cap = .{
            .target = .{ .time = .{
                .slice = cap.ComputeSlice.all(core_i),
                .read = true,
                .write = true,
            } },
            .tag = .time,
        };
        tokens_phys[tok_base + core_i] = k.mint(core_cap, id);
    }
    tokens_phys[tok_base + config.cores] = k.mint(uart_cap, id);
    // Seed the first process's random service from a fresh draw, domain-hashed
    // so it is never the kernel's capability secret even when the boot's
    // entropy source is deterministic (the amd64/arm64 test boot).
    var handoff_entropy: [32]u8 = undefined;
    try k.env.random(&handoff_entropy);
    handoff_entropy = deriveHandoffEntropy(handoff_entropy);

    // One interrupt capability per device line, in slot order. A holder turns
    // one into a futex wake with `irq_bind`; the boot enables the lines.
    if (config.virtio_irq_count != 0) {
        var irq_i: u32 = 0;
        while (irq_i < config.virtio_irq_count) : (irq_i += 1) {
            const irq_cap: cap.Cap = .{
                .target = .{ .irq = .{ .irq = config.virtio_irq_base + irq_i } },
                .tag = .irq,
            };
            tokens_phys[tok_base + config.cores + 1 + irq_i] = k.mint(irq_cap, id);
        }
    }
    cfg.* = .{
        .cap_queue = Slice(u8).init(@as([*]u8, @ptrFromInt(config.caps_addr))[0..cap.Client.pipe_config.size()]),
        .memory = boot.TokenSlice.init(tokens_va[0..mem_n]),
        .entropy = handoff_entropy,
        .cores = boot.Slice(cap.Cap.Token).init(tokens_va[tok_base .. tok_base + config.cores]),
        .uarts = boot.Slice(cap.Cap.Token).init(tokens_va[tok_base + config.cores .. tok_base + config.cores + 1]),
        .timers = boot.Slice(cap.Cap.Token).empty(),
        .irqs = boot.Slice(cap.Cap.Token).init(tokens_va[tok_base + config.cores + 1 .. tok_base + config.cores + 1 + config.virtio_irq_count]),
    };

    // Start the hart: the entry, the stack, a pointer to the `InitConfig` in
    // the last register, and the host scenario region in a0/a1. The first
    // process hardcodes no address.
    var state = try k.getState(id);
    mach.setEntry(&state, loaded.entry, cfg_va, cfg_va, config.scenario_va, config.scenario_max);
    try k.setState(id, state);

    try k.schedSet(.{ .core = 0, .slice = cap.ThreadSlice.all() }, id);
    try k.run(0);
    // The exit status is still in a0 of the stopped hart, which `getState`
    // returns, so the boot can report it without a status accessor.
    return (try k.getState(id)).ret();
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
