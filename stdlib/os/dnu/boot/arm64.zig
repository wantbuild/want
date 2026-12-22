//! arm64 is the AArch64 entry point for the kernel's capability bootstrap: the
//! boot assembly (`arm64_entry.S`) has already built the kernel's translation
//! regime and jumped to the high half, and `bootMain` finishes the machine
//! setup and starts the first environment.
//!
//! Everything that is policy -- the futex parking, the capability handler, the
//! driver -- lives in `stdlib/os/dnu/kernel/`. This file is only the board: the
//! PL011 console, the allocator, the hart, and the ELF the host placed in RAM.

const std = @import("std");
const dev = @import("dnu/dev");
const mach = @import("dnu/mach");
const kernel_mod = @import("dnu/kernel");

const boot_mod = @import("dnu/boot");
const launch = @import("launch.zig").launch;
const launch_mod = @import("dnu/launch");
const Config = launch_mod.Config;

/// panic prints the message and halts, so a safety check is not a silent hang.
pub const panic = std.debug.FullPanic(panicFn);

fn panicFn(msg: []const u8, first_trace_addr: ?usize) noreturn {
    serialWrite("PANIC: ");
    serialWrite(msg);
    serialWrite(" at ");
    if (first_trace_addr) |addr| putHex(addr) else serialWrite("?");
    serialPutc('\n');
    halt();
}

/// uart0 is where the `virt` machine maps the PL011. The kernel reaches it
/// through the TTBR1 device mapping; the guest sees it at the same low address.
const uart0: u64 = 0x0900_0000;

/// plan_addr is where the host places the `launch_mod` image descriptor with
/// QEMU's `-device loader`; the boot reads it there through the high mapping.
const plan_addr: u64 = 0x4200_0000;
/// arena_start is the first byte of RAM the boot hands the first process. It
/// sits above the kernel image and the descriptor page.
const arena_start: u64 = 0x4400_0000;

/// arena_bytes is the arena size; it must match `boot.default_scratch`.
const arena_bytes: u64 = 64 << 20;

/// pool backs the kernel's allocator, including its page tables, the pipe, and
/// the userspace pages.
var pool: [16 << 20]u8 align(4096) = undefined;

/// fba_state backs the kernel's allocator. A `FixedBufferAllocator` is not
/// thread-safe, so `locked_alloc` serializes every core's allocation; both are
/// global so their addresses stay stable for the kernel's lifetime.
var fba_state: std.heap.FixedBufferAllocator = undefined;
var locked_alloc: kernel_mod.LockedAllocator = undefined;

/// max_cores bounds the harts this boot starts, matching the machine's
/// per-hart scratch table.
const max_cores: u32 = mach.arm64.max_harts;
/// stack_bytes is each secondary hart's kernel stack.
const stack_bytes: usize = 64 * 1024;

/// ap_stacks is one kernel stack per secondary hart. The trampoline picks its
/// own by MPIDR before calling `secondaryMain`.
export var ap_stacks: [max_cores][stack_bytes]u8 align(16) = undefined;

/// harts is the per-hart machine state, indexed by core id.
var harts: [max_cores]mach.arm64.Hart = @splat(.{});

/// boot_ready is set once hart 0 has initialized the kernel and installed its
/// own trap vector, so a secondary knows the shared kernel is usable.
var boot_ready: std.atomic.Value(bool) = .init(false);

/// alive records the secondary harts that arrived through PSCI, so hart 0 can
/// size the kernel to the machine: it starts every possible core and counts
/// which ones actually check in.
var alive: [max_cores]std.atomic.Value(bool) = @splat(.init(false));

/// settle_cycles bounds the wait for the secondaries to check in.
const settle_cycles: usize = 1 << 20;

/// core_wake is set by `wakeCore` for a core with nothing to do. `idle` polls
/// it instead of sleeping: no interrupt wakes a `wfe` yet.
var core_wake: [max_cores]std.atomic.Value(bool) = @splat(.init(false));

/// kernel is the one kernel this boot runs.
var kernel: kernel_mod.Kernel = undefined;

/// secondary_entry is the physical trampoline `arm64_entry.S` defines for PSCI
/// CPU_ON.
extern fn secondary_entry() callconv(.c) noreturn;

/// uartPtr views the PL011 through the kernel's TTBR1 device mapping.
inline fn uartPtr() *volatile dev.UART {
    return dev.UART.initAt(@ptrFromInt(mach.arm64.kernel_link_vma + uart0));
}

fn serialWrite(bytes: []const u8) void {
    uartPtr().write(bytes);
}

fn serialPutc(c: u8) void {
    uartPtr().putc(c);
}

/// randomFill fills `buf` with a deterministic pattern. It is the kernel's
/// randomness for the capability secret; a real board would seed from RNDR,
/// but the test only needs a source the kernel accepts.
var entropy_seed: u64 = 0;
var random_calls: u64 = 0;

fn mixSeed(input: u64) u64 {
    var z = input;
    z = (z ^ (z >> 30)) *% 0xbf58_476d_1ce4_e5b9;
    z = (z ^ (z >> 27)) *% 0x94d0_49bb_1331_11eb;
    return z ^ (z >> 31);
}

fn fillPseudo(buf: []u8, seed: u64) void {
    var x = seed;
    for (buf) |*b| {
        x = mixSeed(x +% 0x9e37_79b9_7f4a_7c15);
        b.* = @truncate(x);
    }
}

fn randomFill(buf: []u8) error{NoEntropy}!void {
    if (entropy_seed != 0) {
        random_calls +%= 1;
        fillPseudo(buf, entropy_seed ^ (random_calls *% 0x9e37_79b9_7f4a_7c15));
        return;
    }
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

/// idle parks a core with nothing to do until another core wakes it. WFE
/// sleeps until an event (SEV from the waking core) or a pending interrupt.
fn idle(core_id: u32) void {
    while (!core_wake[core_id].swap(false, .acquire)) {
        asm volatile ("wfe");
        _ = kernel.pollInterrupts(core_id);
    }
}

/// wakeCore posts a wake for `core_id` and broadcasts an event to release WFE.
fn wakeCore(core_id: u32) void {
    if (core_id < max_cores) {
        core_wake[core_id].store(true, .release);
        asm volatile ("sev");
    }
}

/// cpuOn asks PSCI to start `target` at the physical `entry` with `context`.
fn cpuOn(target: u64, entry: u64, context: u64) i64 {
    var ret: i64 = undefined;
    asm volatile (".inst 0xd4000003"
        : [r] "={x0}" (ret),
        : [f] "{x0}" (@as(u64, 0xC4000003)),
          [t] "{x1}" (target),
          [e] "{x2}" (entry),
          [c] "{x3}" (context),
        : .{ .memory = true });
    return ret;
}

/// startAps starts every possible secondary hart through PSCI CPU_ON. A core
/// the machine does not have gets an invalid-parameter reply and never checks
/// in; the ones it does have record themselves in `alive`.
fn startAps() void {
    const entry = @intFromPtr(&secondary_entry);
    var core: u64 = 1;
    while (core < max_cores) : (core += 1) {
        _ = cpuOn(core, entry, core);
    }
}

/// VM is the kernel's guest type, derived from its public `Runner` so the boot
/// need not name it.
const RunnerFn = @typeInfo(kernel_mod.Env.Runner).pointer.child;
const VM = @typeInfo(@typeInfo(RunnerFn).@"fn".param_types[1].?).pointer.child;

/// mount turns the hardware address `hw` into the kernel address of the same
/// bytes. The kernel runs at `kernel_link_vma`, so a raw physical device
/// address gets that offset; a kernel pointer is already dereferenceable.
fn mount(space: ?*mach.Space, hw: u64, bytes: u64) anyerror!u64 {
    _ = space;
    _ = bytes;
    return if (hw >= mach.arm64.kernel_link_vma) hw else hw + mach.arm64.kernel_link_vma;
}

/// unmount is the inverse of `mount`; see there.
fn unmount(space: ?*mach.Space, at: u64, len: u64) anyerror!void {
    _ = space;
    _ = at;
    _ = len;
}

/// resolve turns a kernel address into the hardware address used as a lock
/// key, matching `Space.resolve`'s physical keys.
fn resolve(space: ?*mach.Space, va: u64) anyerror!u64 {
    _ = space;
    return if (va >= mach.arm64.kernel_link_vma) va - mach.arm64.kernel_link_vma else va;
}

/// runner enters the guest for one slice through the arm64 runner, on the hart
/// named by `ctx.core`.
fn runner(ctx: kernel_mod.Ctx, vm: *VM, max_cycles: u64) u64 {
    _ = max_cycles;
    mach.arm64.run(&harts[ctx.core], &vm.thread, &vm.space);
    return 1;
}

export fn bootMain() callconv(.c) noreturn {
    serialWrite("dnu init: arm64 qemu virt\n");

    const kv = mach.arm64.kernel_link_vma;
    const plan: [*]const u8 = @ptrFromInt(kv + plan_addr);
    if (launch_mod.headerMagic(plan) != launch_mod.image_magic) {
        serialWrite("dnu init: bad boot plan\n");
        poweroff();
    }
    const plan_slice: []const u8 = plan[0..@intCast(launch_mod.headerLen(plan))];

    // Start every secondary the machine has and count the ones that check in,
    // so the kernel is sized to the machine rather than to the image.
    startAps();
    var settle: usize = 0;
    while (settle < settle_cycles) : (settle += 1) std.atomic.spinLoopHint();
    var ncores: u32 = 1;
    for (&alive) |a| {
        if (a.load(.acquire)) ncores += 1;
    }
    const default_arena = @as([*]align(4096) u8, @ptrFromInt(kv + arena_start))[0..arena_bytes];

    // Decode the image against the arena; the launcher carves its spans from
    // where the decode left off so nothing the image lives on is reused.
    var decode_fba = std.heap.FixedBufferAllocator.init(default_arena);
    const dalloc = decode_fba.allocator();
    const mounts = dalloc.alloc(launch_mod.Mount, launch_mod.headerNumMounts(plan)) catch |err| launchFail(err);
    var image = launch_mod.decode(dalloc, plan_slice, mounts) catch |err| launchFail(err);
    const taken = boot_mod.takeBootConfig(mounts);
    entropy_seed = taken.config.entropy;
    image.mounts = mounts[0..taken.mounts_len];
    const arena_used = std.mem.alignForward(usize, decode_fba.end_index, 4096);
    const scratch_bytes: u64 = if (taken.config.scratch_bytes >= arena_used and taken.config.scratch_bytes != 0) taken.config.scratch_bytes else arena_bytes;
    const arena = @as([*]align(4096) u8, @ptrFromInt(kv + arena_start))[0..@intCast(scratch_bytes)];

    const devices = [_]launch_mod.Device{
        .{ .kind = .pipe, .data = .{ .pipe = .{ .phys = 0x1_0000_8000, .config = launch_mod.Slice(dev.LaneSpec).empty(), .side = .left } } },
        .{ .kind = .uart, .data = .{ .uart = .{ .phys = uart0 } } },
        .{ .kind = .virtio, .data = .{ .virtio = .{ .phys = 0x0a00_0000, .pages = 16, .irq_base = 16, .irq_count = 32 } } },
    };
    const virtio = blk: {
        for (&devices) |*d| switch (d.kind) {
            .virtio => break :blk d.data.virtio,
            else => {},
        };
        unreachable;
    };
    const config = Config{
        .arena = @alignCast(arena[arena_used..]),
        .arena_zeroed = true,
        .page_bytes = mach.Space.PAGE_BYTES,
        .max_cores = max_cores,
        .devices = &devices,
        .round_cycles = 100_000,
        .slot_min_cycles = 1000,
        .cores = ncores,
        .resolve = resolveAddr,
        .shutdown_sink = serialWrite,
    };

    mach.arm64.identity_base = 0x4000_0000;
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
        poweroff();
    };
    serialWrite("dnu init: kernel up\n");
    mach.arm64.install(&harts[0], ecall);
    serialWrite("dnu init: installed\n");
    // Release the APs, then run hart 0's own schedule. They may reach
    // `kernel.run` before `launch` schedules ID 1; they idle until it does.
    boot_ready.store(true, .release);

    // Enable the device interrupt lines the first process may route.
    mach.irqInit();
    {
        var c: u32 = 0;
        while (c < ncores) : (c += 1) {
            var irq_i: u32 = 0;
            while (irq_i < virtio.irq_count) : (irq_i += 1) mach.irqEnable(c, virtio.irq_base + irq_i);
        }
    }

    const status = launch(&kernel, config, image) catch |err| launchFail(err);

    serialWrite("init status = ");
    putHex(status);
    serialPutc('\n');
    var id: u32 = 2;
    while (kernel.getState(id)) |st| : (id += 1) {
        serialWrite("env status = ");
        putHex(kernel.exitStatus(id) orelse st.ret());
        serialPutc('\n');
    } else |_| {}
    poweroff();
}

/// secondaryMain is a secondary hart: it records that it arrived, waits for
/// hart 0's kernel to be ready, installs its own trap vector, and drives the
/// run loop until shutdown.
export fn secondaryMain(core: u32) callconv(.c) noreturn {
    if (core >= max_cores) halt();
    alive[core].store(true, .release);
    while (!boot_ready.load(.acquire)) std.atomic.spinLoopHint();
    mach.arm64.install(&harts[core], ecall);
    kernel.run(core) catch {};
    halt();
}

/// ecall is the machine trap handler: it forwards the trap to the kernel, which
/// owns the decoding and the policy.
pub fn ecall(hart_ptr: *mach.arm64.Hart, thread: *mach.Thread, cause: u64, tval: u64) void {
    kernel.trap(coreOf(hart_ptr), thread, cause, tval);
}

fn coreOf(hart_ptr: *mach.arm64.Hart) u32 {
    const base: usize = @intFromPtr(&harts[0]);
    return @intCast((@intFromPtr(hart_ptr) - base) / @sizeOf(mach.arm64.Hart));
}

/// poweroff asks QEMU's PSCI to enter SYSTEM_OFF, which ends the emulator
/// cleanly.
/// launchFail reports a decode or launch error and powers off.
fn launchFail(err: anyerror) noreturn {
    serialWrite("dnu init: launch failed: ");
    serialWrite(@errorName(err));
    serialPutc('\n');
    halt();
}

fn poweroff() noreturn {
    var ret: i64 = undefined;
    asm volatile (".inst 0xd4000003"
        : [r] "={x0}" (ret),
        : [f] "{x0}" (@as(u64, 0x84000008)),
        : .{ .memory = true });
    halt();
}

fn halt() noreturn {
    while (true) {
        asm volatile ("wfe");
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

/// resolveAddr maps a kernel pointer to the physical address it backs: the
/// kernel links at `kernel_link_vma`, so subtracting it yields hardware.
fn resolveAddr(_: ?*anyopaque, addr: u64) u64 {
    return addr - mach.arm64.kernel_link_vma;
}
