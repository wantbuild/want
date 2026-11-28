//! launch is the boot's bring-up of the first process. It loads the init ELF
//! into a fixed region of hardware memory, `mount`s its segments and the stack
//! into ID 1, attaches the capability service, mints the tokens, sets the hart
//! state, schedules, and runs.
//!
//! The kernel is machine mode, so a span in the region is already physical: the
//! loader fills it directly and hands its address to `Kernel.mount`. Nothing is
//! mapped into kernel virtual memory, and nothing is unmapped after.

const std = @import("std");
const mach = @import("mach");
const svc = @import("svc");
const cap = svc.cap;
const root = @import("kernel");
const elf = mach.elf;

const Kernel = root.Kernel;

/// page_bytes is the page size the region and the mappings use.
const page_bytes: u64 = 4096;
/// uart_addr is where the `virt` machine maps the SiFive UART. The boot maps it
/// into the first process so a console server can drive it directly; the kernel
/// is never told about it.
const uart_addr: u64 = 0x1000_0000;
/// payload_max caps the ELF plus the stack and token pages.
const payload_max: usize = 4 << 20;

/// payload is the fixed hardware region the first process's memory is built
/// in. It is a plain BSS array, so its address is physical.
var payload: [payload_max]u8 align(4096) = undefined;
/// cursor is the next free byte of `payload`.
var cursor: usize = 0;

/// Config is what the boot program tells the launcher.
pub const Config = struct {
    /// image is the static riscv64 ELF of the first process.
    image: []const u8,
    /// stack_top and stack_pages describe the first process's stack.
    stack_top: u64,
    stack_pages: u64,
    /// caps_addr is where the capability service pipe is mapped in ID 1.
    caps_addr: u64,
    /// tokens_addr is where the `Cap.Token` slice is mapped in ID 1.
    tokens_addr: u64,
    /// round_cycles is how long a full round of a core runs, in the runner's
    /// units, and slot_min_cycles is the shortest a timeslice may be.
    round_cycles: u64,
    slot_min_cycles: u32,
    /// scenario_addr and scenario_max describe the physical scenario region the
    /// host loaded with QEMU's `-device loader`; scenario_va is where ID 1 sees
    /// it.
    scenario_addr: u64,
    scenario_max: u64,
    scenario_va: u64,
    /// scratch_va and scratch_pages describe the region ID 1 carves child
    /// stacks, shared pages, and service buffers from.
    scratch_va: u64,
    scratch_pages: u64,
    /// content is the first byte of the page ID 1 mounts, so the test can see
    /// which page reached it.
    content: u8 = 0x42,
};

/// launch builds and runs the first environment, returning the status it left
/// in a0.
pub fn launch(k: *Kernel, config: Config, runner: Kernel.Runner) !u64 {
    var ctx: root.Ctx = .{ .identity = 0, .deadline = 0 };
    const id = try k.create(&ctx);

    // Copy the ELF into the region, then map each segment where it belongs.
    var segments: [8]elf.Segment = undefined;
    const loaded = try elf.loadInto(payload[0..], config.image, &segments);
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

    // One page for ID 1 to mount, and the tokens that name it and ID 1.
    const content = try allocSpan(page_bytes);
    content[0] = config.content;
    const iden: cap.Cap = .{ .target = .{ .iden = .{
        .id = id,
        .exec = true,
        .mount = true,
        .unmount = true,
        .get_state = true,
        .set_state = true,
        .destroy = true,
    } }, .tag = .iden };
    const contents: cap.Cap = .{ .target = .{ .shared = .{
        .prefix = prefix(@intFromPtr(content.ptr), page_bytes),
        .read = true,
        .write = true,
        .execute = false,
    } }, .tag = .mem };
    const token_page = try allocSpan(page_bytes);
    const tokens: *[2]cap.Cap.Token = @ptrCast(@alignCast(token_page.ptr));
    tokens[0] = k.mint(iden, id);
    tokens[1] = k.mint(contents, id);
    try k.mount(id, config.tokens_addr, prefix(@intFromPtr(tokens), page_bytes));

    // The real UART, mapped so userspace can drive it. The kernel does not know
    // about it; only the console server writes it.
    try k.mount(id, uart_addr, prefix(uart_addr, page_bytes));

    // The host's scenario region, and a scratch region the first process
    // carves child stacks and shared pages from.
    try k.mount(id, config.scenario_va, prefix(config.scenario_addr, config.scenario_max));
    const scratch_len = config.scratch_pages * page_bytes;
    const scratch = try allocSpan(scratch_len);
    try k.mount(id, config.scratch_va, prefix(@intFromPtr(scratch.ptr), scratch_len));

    // Start the hart: entry, stack, and the token slice in a0/a1. a2..a4 carry
    // the scenario and scratch regions for the first process.
    var state = try k.getState(id);
    state.pc = loaded.entry;
    state.regs[2] = config.stack_top;
    state.regs[10] = config.tokens_addr;
    state.regs[11] = 2;
    state.regs[12] = config.scenario_va;
    state.regs[13] = config.scratch_va;
    state.regs[14] = scratch_len;
    try k.setState(id, state);

    try k.schedSet(.{ .core = 0, .slice = cap.ThreadSlice.all() }, id);
    try k.run(0, runner);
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

/// allocSpan carves a page-aligned, contiguous span of `len` bytes.
fn allocSpan(len: u64) ![]u8 {
    const aligned = std.mem.alignForward(usize, cursor, @as(usize, @intCast(page_bytes)));
    if (aligned + len > payload.len) return error.OutOfMemory;
    const span = payload[aligned..][0..@as(usize, @intCast(len))];
    cursor = aligned + @as(usize, @intCast(len));
    return span;
}
