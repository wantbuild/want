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
const mach = @import("mach");
const svc = @import("svc");
const cap = svc.cap;
const boot = @import("boot");
const root = @import("kernel");
const elf = mach.elf;

/// Slice and InitConfig are the boot-to-userspace handoff. They are named by
/// the `boot` module so the `user` library can share the same type without an
/// import cycle.
pub const Slice = boot.Slice;
pub const InitConfig = boot.InitConfig;

const Kernel = root.Kernel;

/// page_bytes is the page size the region and the mappings use.
const page_bytes: u64 = 4096;
/// uart_addr is where the `virt` machine maps the SiFive UART. The boot maps it
/// into the first process so a console server can drive it directly; the kernel
/// is never told about it.
const uart_addr: u64 = 0x1000_0000;
/// uart_pages is how many pages the UART device occupies.
const uart_pages: u64 = 1;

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
    /// round_cycles is how long a full round of a core runs, in the runner's
    /// units, and slot_min_cycles is the shortest a timeslice may be.
    round_cycles: u64,
    slot_min_cycles: u32,
    /// scenario_addr, scenario_max, and scenario_va describe an optional blob
    /// the host loaded with QEMU's `-device loader`. It is host data, not boot
    /// logic: the boot maps it and tells the first process where it is.
    scenario_addr: u64 = 0,
    scenario_max: u64 = 0,
    scenario_va: u64 = 0,
};

/// launch builds and runs the first environment, returning the status it left
/// in a0.
pub fn launch(k: *Kernel, config: Config) !u64 {
    arena = config.arena;
    cursor = 0;

    var ctx: root.Ctx = .{ .identity = 0, .deadline = 0 };
    const id = try k.create(&ctx, null);

    // Copy the ELF into the arena, then map each segment where it belongs.
    var segments: [8]elf.Segment = undefined;
    const loaded = try elf.loadInto(config.arena, config.image, &segments);
    cursor = loaded.used;
    for (loaded.segments) |seg| {
        try k.mount(id, seg.at, prefix(seg.start, seg.bytes));
    }

    // The stack is one contiguous span of the same region.
    const stack_len = config.stack_pages * page_bytes;
    const stack = try allocSpan(stack_len);
    try k.mount(id, config.stack_top - stack_len, prefix(@intFromPtr(stack.ptr), stack_len));

    // The capability service's pipe, mapped into the kernel and the guest.
    try k.attachCapServer(id, config.caps_addr);

    // The UART, mapped so userspace can drive it directly.
    try k.mount(id, uart_addr, prefix(uart_addr, uart_pages * page_bytes));

    // The host's scenario region, if any.
    if (config.scenario_max != 0) {
        try k.mount(id, config.scenario_va, prefix(config.scenario_addr, config.scenario_max));
    }

    // The resources the first process may hand out: the free tail of the
    // arena, one full-core compute slice per core, and the UART. Nothing here
    // is test logic; the first process decides what to do with them.
    const free_start: u64 = @intCast(@intFromPtr(arena.ptr) + cursor);
    const free_len: u64 = @intCast(arena.len - cursor);
    const memory_cap: cap.Cap = .{
        .target = .{ .shared = .{
            .prefix = floorPrefix(free_start, free_len),
            .read = true,
            .write = true,
            .execute = false,
        } },
        .tag = .mem,
    };
    const core_cap: cap.Cap = .{
        .target = .{ .time = .{
            .slice = cap.ComputeSlice.all(0),
            .read = true,
            .write = true,
        } },
        .tag = .time,
    };
    const uart_cap: cap.Cap = .{
        .target = .{ .shared = .{
            .prefix = prefix(uart_addr, uart_pages * page_bytes),
            .read = true,
            .write = true,
            .execute = false,
        } },
        .tag = .mem,
    };

    // The `InitConfig` and the capability tokens it names live at the top of
    // the first process's stack, just below the guard the register save needs.
    const cfg_span: u64 = 256;
    const cfg_va = config.stack_top - cfg_span;
    const cfg: *InitConfig = @ptrFromInt(@intFromPtr(stack.ptr) + stack_len - cfg_span);
    const tokens_va: [*]cap.Cap.Token = @ptrFromInt(cfg_va + @sizeOf(InitConfig));
    const tokens_phys: [*]cap.Cap.Token = @ptrFromInt(@intFromPtr(cfg) + @sizeOf(InitConfig));
    tokens_phys[0] = k.mint(core_cap, id);
    tokens_phys[1] = k.mint(uart_cap, id);
    cfg.* = .{
        .cap_queue = Slice(u8).init(@as([*]u8, @ptrFromInt(config.caps_addr))[0..cap.Client.pipe_config.size()]),
        .memory = k.mint(memory_cap, id),
        .cores = Slice(cap.Cap.Token).init(tokens_va[0..1]),
        .uarts = Slice(cap.Cap.Token).init(tokens_va[1..2]),
        .timers = Slice(cap.Cap.Token).empty(),
    };

    // Start the hart: the entry, the stack, a pointer to the `InitConfig` in
    // the last register, and the host scenario region in a0/a1. The first
    // process hardcodes no address.
    var state = try k.getState(id);
    state.pc = loaded.entry;
    state.regs[2] = cfg_va;
    state.regs[10] = config.scenario_va;
    state.regs[11] = config.scenario_max;
    state.regs[31] = cfg_va;
    try k.setState(id, state);

    try k.schedSet(.{ .core = 0, .slice = cap.ThreadSlice.all() }, id);
    try k.run(0);
    // The exit status is still in a0 of the stopped hart, which `getState`
    // returns, so the boot can report it without a status accessor.
    return (try k.getState(id)).regs[10];
}

/// prefix names the span `[start, start + bytes)`. `log_size` is rounded up to
/// a power of two, so `mount` may map a few trailing pages of the region.
fn prefix(start: u64, bytes: u64) cap.MemPrefix {
    const log_size: u6 = @intCast(std.math.log2_int_ceil(u64, bytes));
    return .{ .start = @intCast(start), .log_size = log_size };
}

/// floorPrefix names the largest power-of-two span that fits in
/// `[start, start + bytes)`, so a capability never names memory past the region.
fn floorPrefix(start: u64, bytes: u64) cap.MemPrefix {
    if (bytes < page_bytes) return .{ .start = @intCast(start), .log_size = 12 };
    const log_size: u6 = @intCast(std.math.log2_int(u64, bytes));
    return .{ .start = @intCast(start), .log_size = log_size };
}

/// allocSpan carves a page-aligned, contiguous span of `len` bytes.
fn allocSpan(len: u64) ![]u8 {
    const aligned = std.mem.alignForward(usize, cursor, @as(usize, @intCast(page_bytes)));
    if (aligned + len > arena.len) return error.OutOfMemory;
    const span = arena[aligned..][0..@as(usize, @intCast(len))];
    cursor = aligned + @as(usize, @intCast(len));
    return span;
}
