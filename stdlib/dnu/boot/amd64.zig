//! amd64 is the x86-64 entry point for the kernel's capability bootstrap. It
//! is the amd64 twin of `riscv64.zig`: the boot assembly (`amd64_entry.S`) has
//! already set up long mode and paging and jumped to the high half, and
//! `bootMain` finishes the machine setup and starts the first environment.
//!
//! Everything that is policy -- the futex parking, the capability handler, the
//! driver -- lives in `stdlib/dnu/kernel/`. This file is only the board: the UART,
//! the allocator, the hart, and the ELF the host placed in RAM.

const std = @import("std");
const dev = @import("dnu/dev");
const mach = @import("dnu/mach");
const plan = @import("dnu/plan");
const kernel_mod = @import("dnu/kernel");

/// amd64_boot_pml4 is the boot's static top-level table, defined in
/// `amd64_entry.S`. The machine runtime installs it as the kernel root.
extern var amd64_boot_pml4: mach.amd64.Table;

const launch = @import("launch.zig").launch;
const Config = @import("launch.zig").Config;

/// com1 is the QEMU `pc` machine's first serial port.
const com1: u16 = 0x3f8;

/// plan_addr is where the host places the `plan.BootPlan` descriptor with
/// QEMU's `-device loader`; the boot reads it there.
const plan_addr: u64 = 0x0200_0000;
/// arena_start is the first byte of RAM the boot hands the first process. It
/// sits above the kernel image and the descriptor page.
const arena_start: u64 = 0x0400_0000;
/// scenario_addr is where the host places the scenario blob: a `plan.Plan`
/// page followed by the scenario ELF. It sits below the arena.
const scenario_addr: u64 = 0x0300_0000;
/// scenario_max bounds the scenario region the boot maps into the first
/// process.
const scenario_max: u64 = 8 << 20;
/// scenario_va is where that region appears in the first process.
const scenario_va: u64 = 0x6_0000_0000;

/// pool backs the kernel's allocator, including its page tables, the pipe, and
/// the userspace pages.
var pool: [32 << 20]u8 align(4096) = undefined;

/// fba_state backs the kernel's allocator. A `FixedBufferAllocator` is not
/// thread-safe, so `locked_alloc` serializes every core's allocation; both are
/// global so their addresses stay stable for the kernel's lifetime.
var fba_state: std.heap.FixedBufferAllocator = undefined;
var locked_alloc: kernel_mod.LockedAllocator = undefined;

/// max_cores bounds the harts this boot starts, matching the machine's
/// per-hart tables.
const max_cores: u32 = mach.amd64.max_harts;
/// stack_bytes is each hart's kernel stack.
const stack_bytes: usize = 64 * 1024;

/// harts is the per-hart machine state, indexed by core id (== APIC id).
var harts: [max_cores]mach.amd64.Hart = @splat(.{});

/// ap_stacks is one kernel stack per hart. The AP trampoline picks its own by
/// APIC id before calling `apMain`.
export var ap_stacks: [max_cores][stack_bytes]u8 align(16) = undefined;

/// boot_ready is set once hart 0 has initialized the kernel and installed its
/// own trap vector, so an AP knows the shared kernel is usable.
var boot_ready: std.atomic.Value(bool) = .init(false);

/// core_wake is set by `wakeCore` for a core with nothing to do. `idle` polls
/// it instead of `hlt`: no interrupt wakes a halted core yet.
var core_wake: [max_cores]std.atomic.Value(bool) = @splat(.init(false));

/// ap_trampoline_start and ap_trampoline_end bracket the AP bring-up blob in
/// `amd64_entry.S`; `copyTrampoline` moves it to physical 0x8000.
extern var ap_trampoline_start: u8;
extern var ap_trampoline_end: u8;

/// kernel is the one kernel this boot runs.
var kernel: kernel_mod.Kernel = undefined;

fn outb(port: u16, value: u8) void {
    asm volatile ("outb %[v], %[p]"
        :
        : [v] "{al}" (value),
          [p] "{dx}" (port),
        : .{ .memory = true });
}

fn serialPutc(c: u8) void {
    outb(com1, c);
}

fn serialWrite(bytes: []const u8) void {
    for (bytes) |b| serialPutc(b);
}

/// randomFill fills `buf` with a deterministic pattern. It is the kernel's
/// randomness for the capability secret; a real board would seed from rdrand,
/// but the test only needs a source the kernel accepts.
fn randomFill(buf: []u8) error{NoEntropy}!void {
    var x: u64 = 0x9e37_79b9_7f4a_7c15;
    for (buf) |*b| {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        b.* = @truncate(x);
    }
}

fn sleep(cycles: u64) void {
    var i: u64 = 0;
    while (i < cycles) : (i += 1) std.atomic.spinLoopHint();
}

/// idle parks a core with nothing to do until another core wakes it. It polls
/// rather than `hlt`: no interrupt wakes a halted core yet.
fn idle(core_id: u32) void {
    while (!core_wake[core_id].swap(false, .acquire)) asm volatile ("pause");
}

/// wakeCore posts a wake for `core_id`, so its idle loop rechecks for work.
fn wakeCore(core_id: u32) void {
    if (core_id < max_cores) core_wake[core_id].store(true, .release);
}

/// lapic_base is the local APIC's MMIO page, mapped uncached by the boot.
const lapic_base: usize = 0xFEE0_0000;

fn lapicWrite(off: usize, value: u32) void {
    const p: *volatile u32 = @ptrFromInt(lapic_base + off);
    p.* = value;
}

/// lapicWait spins until the ICR's delivery-status bit clears.
fn lapicWait() void {
    const icr: *volatile u32 = @ptrFromInt(lapic_base + 0x300);
    var spins: usize = 0;
    while (icr.* & (1 << 12) != 0 and spins < 1_000_000) : (spins += 1) {
        asm volatile ("pause");
    }
}

/// sendIpi broadcasts an IPI to every AP but this hart; `bits` carries the
/// level/trigger flags. Destination shorthand 0b11 excludes the sender.
fn sendIpi(mode: u32, vector: u32, bits: u32) void {
    lapicWrite(0x300, (mode << 8) | bits | (0b11 << 18) | vector);
    lapicWait();
}

/// copyTrampoline places the AP trampoline at physical 0x8000, where the SIPI
/// vector points.
fn copyTrampoline() void {
    const len = @intFromPtr(&ap_trampoline_end) - @intFromPtr(&ap_trampoline_start);
    const src = @as([*]const u8, @ptrFromInt(@intFromPtr(&ap_trampoline_start)))[0..len];
    const dst: [*]u8 = @ptrFromInt(0x8000);
    @memcpy(dst[0..len], src);
}

/// startAps runs the INIT-SIPI-SIPI sequence that starts every AP in the
/// trampoline at 0x8000.
fn startAps() void {
    sendIpi(0b101, 0, 1 << 14); // INIT, level assert
    sleep(10_000_000);
    sendIpi(0b101, 0, (1 << 14) | (1 << 15)); // INIT, level deassert
    sleep(1_000_000);
    var round: usize = 0;
    while (round < 2) : (round += 1) {
        sendIpi(0b110, 0x08, 0); // SIPI to page 0x8000
        sleep(1_000_000);
    }
}

/// apMain is the AP trampoline's 64-bit target: it installs its own trap vector
/// and drives the run loop until shutdown. It is called by the trampoline, so
/// it must be exported under that name.
export fn apMain(core: u32) callconv(.c) noreturn {
    if (core >= max_cores) halt();
    mach.amd64.install(&harts[core], core, &amd64_boot_pml4, ecall);
    while (!boot_ready.load(.acquire)) asm volatile ("pause");
    kernel.run(core) catch {};
    halt();
}

/// VM is the kernel's guest type, derived from its public `Runner` so the boot
/// need not name it.
const RunnerFn = @typeInfo(kernel_mod.Env.Runner).pointer.child;
const VM = @typeInfo(@typeInfo(RunnerFn).@"fn".param_types[1].?).pointer.child;

/// mount returns the kernel address that names the same bytes as `hw`. The
/// kernel pool is reached through its high-half alias; a device address is
/// already physical and stays as it is.
fn mount(space: ?*mach.Space, hw: u64, bytes: u64) anyerror!u64 {
    _ = space;
    _ = bytes;
    return if (hw >= mach.amd64.kernel_vma) hw else hw + mach.amd64.kernel_vma;
}

/// unmount is the inverse of `mount`; see there.
fn unmount(space: ?*mach.Space, at: u64, len: u64) anyerror!void {
    _ = space;
    _ = at;
    _ = len;
}

/// resolve turns a kernel address into a hardware address. The kernel's RAM is
/// identity-mapped, and its high-half pointers alias the physical frame at
/// `va - kernel_vma`.
fn resolve(space: ?*mach.Space, va: u64) anyerror!u64 {
    _ = space;
    return if (va >= mach.amd64.kernel_vma) va - mach.amd64.kernel_vma else va;
}

/// runner enters the guest for one slice through the amd64 runner, on the hart
/// named by `ctx.core`.
fn runner(ctx: kernel_mod.Ctx, vm: *VM, max_cycles: u64) u64 {
    _ = max_cycles;
    mach.amd64.run(&harts[ctx.core], &vm.thread, &vm.space);
    return 1;
}

export fn bootMain(magic: u32, info: u32) callconv(.c) noreturn {
    _ = magic;
    _ = info;
    serialWrite("dnu init: amd64 qemu pc\n");

    const bp: *const plan.BootPlan = @ptrFromInt(plan_addr);
    if (bp.magic != plan.boot_magic) {
        serialWrite("dnu init: bad boot plan\n");
        halt();
    }
    const image = @as([*]const u8, @ptrFromInt(bp.program_at))[0..@intCast(bp.program_len)];
    const arena = @as([*]align(4096) u8, @ptrFromInt(arena_start))[0..@intCast(bp.program_at - arena_start)];
    const ncores: u32 = @min(if (bp.cores == 0) 1 else bp.cores, max_cores);
    const config = Config{
        .image = image,
        .arena = arena,
        .stack_top = 0x2_0000_0000,
        .stack_pages = 2048,
        .caps_addr = 0x1_0000_8000,
        .uart_addr = 0x3f8,
        .uart_pages = 1,
        .round_cycles = 100_000,
        .slot_min_cycles = 1000,
        .scenario_addr = scenario_addr,
        .scenario_max = scenario_max,
        .scenario_va = scenario_va,
        .cores = ncores,
    };

    fba_state = std.heap.FixedBufferAllocator.init(&pool);
    locked_alloc = .init(fba_state.allocator());
    const a = locked_alloc.allocator();
    kernel = kernel_mod.Kernel.init(.{
        .random = randomFill,
        .allocator = a,
        .sleep = sleep,
        .idle = &idle,
        .wake_core = &wakeCore,
        .runner = &runner,
        .mount = &mount,
        .unmount = &unmount,
        .resolve = &resolve,
    }, ncores, .{
        .round_cycles = config.round_cycles,
        .slot_min_cycles = config.slot_min_cycles,
    }) catch {
        serialWrite("dnu init: failed\n");
        halt();
    };
    serialWrite("dnu init: kernel up\n");
    mach.amd64.install(&harts[0], 0, &amd64_boot_pml4, ecall);
    serialWrite("dnu init: installed\n");
    // Release the APs, then run hart 0's own schedule. They may reach
    // `kernel.run` before `launch` schedules ID 1; they idle until it does.
    boot_ready.store(true, .release);
    if (ncores > 1) {
        copyTrampoline();
        startAps();
    }

    const status = launch(&kernel, config) catch |err| {
        serialWrite("dnu init: launch failed: ");
        serialWrite(@errorName(err));
        serialPutc('\n');
        halt();
    };

    serialWrite("init status = ");
    putHex(status);
    serialPutc('\n');
    var id: u32 = 2;
    while (kernel.getState(id)) |st| : (id += 1) {
        serialWrite("env status = ");
        putHex(st.ret());
        serialPutc('\n');
    } else |_| {}
    poweroff();
}

/// ecall is the machine trap handler: it forwards the trap to the kernel, which
/// owns the decoding and the policy.
pub fn ecall(hart_ptr: *mach.amd64.Hart, thread: *mach.Thread, cause: u64, tval: u64) void {
    const base: usize = @intFromPtr(&harts[0]);
    const core: u32 = @intCast((@intFromPtr(hart_ptr) - base) / @sizeOf(mach.amd64.Hart));
    kernel.trap(core, thread, cause, tval);
}

/// poweroff asks QEMU's ACPI PM to enter S5, which ends the emulator cleanly.
fn poweroff() noreturn {
    // PM1a control block on the `pc` machine; SLP_TYP S5 is 0x2000.
    asm volatile ("outw %[v], %[p]"
        :
        : [v] "{ax}" (@as(u16, 0x2000)),
          [p] "{dx}" (@as(u16, 0x604)),
        : .{ .memory = true });
    halt();
}

fn halt() noreturn {
    while (true) {
        asm volatile ("hlt");
    }
}

/// putHex writes `value` in hexadecimal with a `0x` prefix.
fn putHex(value: u64) void {
    serialWrite("0x");
    var lead = true;
    var shift: usize = 16;
    while (shift > 0) {
        shift -= 1;
        const nibble: u8 = @intCast((value >> @intCast(shift * 4)) & 0xf);
        if (nibble != 0 or !lead or shift == 0) {
            lead = false;
            serialPutc("0123456789abcdef"[nibble]);
        }
    }
}
