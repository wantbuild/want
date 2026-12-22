//! riscv64 is the riscv64 entry point for the kernel's capability bootstrap:
//! it sets up the kernel and then initializes the first environment. It does
//! only machine setup — the UART, the allocator, the hart, and the ELF the host
//! placed in RAM — and hands the kernel the board addresses. Everything that is
//! policy (the futex parking, the capability handler, the driver) lives in
//! `stdlib/os/dnu/kernel/init.zig`.

const std = @import("std");
const dev = @import("dnu/dev");
const mach = @import("dnu/mach");
const kernel_mod = @import("dnu/kernel");

const boot_mod = @import("dnu/boot");
const launch = @import("launch.zig").launch;
const launch_mod = @import("dnu/launch");
const Config = launch_mod.Config;

/// uart0 is where the `virt` machine maps the SiFive UART.
const uart0 = 0x1000_0000;
const uart = dev.UART.initAt(@ptrFromInt(uart0));

/// test_finisher is the SiFive test device; writing finisher_pass powers off.
const test_finisher: *volatile u32 = @ptrFromInt(0x10_0000);
const finisher_pass: u32 = 0x5555;
const finisher_fail: u32 = 0x3333;

/// plan_addr is where the host places the `launch_mod` image descriptor with
/// QEMU's `-device loader`; the boot reads it there. It is the one address the
/// host and boot must agree on beyond the board itself.
const plan_addr: u64 = 0x8100_0000;

/// arena_start is the first byte of the RAM the boot hands the first process.
/// It sits above the boot image (whose `pool` and stack are linked here) and
/// the descriptor page, so nothing the boot already owns is reused.
const arena_start: u64 = 0x8190_0000;

/// arena_bytes is the arena size; it must match `boot.default_scratch`.
const arena_bytes: u64 = 64 << 20;

/// pool backs the kernel's allocator, including its page tables, the pipe, and
/// the userspace pages.
var pool: [8 << 20]u8 align(4096) = undefined;

/// fba_state backs the kernel's allocator. A `FixedBufferAllocator` is not
/// thread-safe, so `locked_alloc` serializes every core's allocation; both are
/// global so their addresses stay stable for the kernel's lifetime.
var fba_state: std.heap.FixedBufferAllocator = undefined;
var locked_alloc: kernel_mod.LockedAllocator = undefined;

/// max_cores bounds the harts this boot starts, matching the machine's
/// per-hart trap table.
const max_cores: u32 = mach.riscv64.max_harts;
/// stack_bytes is each hart's boot and kernel stack.
const stack_bytes: usize = 64 * 1024;

/// stacks holds one stack per hart. Every hart starts at the same entry as
/// hart 0, so each needs its own stack before it can park.
export var stacks: [max_cores][stack_bytes]u8 align(16) = undefined;

/// harts is the per-hart machine state, indexed by hart id (== core id).
var harts: [max_cores]mach.riscv64.Hart = undefined;

/// boot_ready is set once hart 0 has initialized the kernel and installed its
/// own trap vector; a secondary waits on it before installing and running.
var boot_ready: std.atomic.Value(bool) = .init(false);

/// alive records the harts that actually entered the boot. Every hart the
/// machine started runs `bootMain`; hart 0 counts them after a short settle,
/// so the kernel is sized to the machine rather than to anything the host
/// wrote in the image.
var alive: [max_cores]std.atomic.Value(bool) = @splat(.init(false));

/// settle_cycles bounds the wait for every started hart to check in.
const settle_cycles: usize = 1 << 20;

/// core_wake is set by `wakeCore` for a core with nothing to do. `idle` parks
/// in WFI; a sleeping core receives a machine software interrupt for the wake.
var core_wake: [max_cores]std.atomic.Value(bool) = @splat(.init(false));
/// core_sleeping records that a core is parked, so `wakeCore` knows to send it
/// the software-interrupt IPI instead of only setting the flag.
var core_sleeping: [max_cores]std.atomic.Value(bool) = @splat(.init(false));

/// kernel is the one kernel this boot runs.
var kernel: kernel_mod.Kernel = undefined;

/// readSeed reads the Zkr entropy CSR. A `csrrw` returns the operation status
/// in bits 31:30 — 0 BIST, 1 WAIT, 2 ES16 (16 bits available), 3 DEAD — and the
/// entropy in bits 15:0.
inline fn readSeed() u32 {
    return asm volatile ("csrrw %[ret], 0x015, x0"
        : [ret] "=r" (-> u32),
        :
        : .{ .memory = true });
}

/// randomFill fills `buf` from the machine's `seed` CSR. It is the kernel's
/// randomness, so if the source is dead — or never becomes ready — it reports
/// no entropy and the kernel refuses to start rather than derive a weak secret.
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
    const opst_es16: u32 = 2;
    var i: usize = 0;
    while (i < buf.len) {
        var chunk: [16]u8 = undefined;
        var have: usize = 0;
        var waits: usize = 0;
        while (have < chunk.len) {
            const v = readSeed();
            switch ((v >> 30) & 3) {
                // BIST (not yet seeded) and WAIT (building entropy): retry, but
                // not forever.
                0, 1 => {
                    waits += 1;
                    if (waits > 1_000_000) return error.NoEntropy;
                },
                opst_es16 => {
                    chunk[have] = @truncate(v);
                    chunk[have + 1] = @truncate(v >> 8);
                    have += 2;
                    waits = 0;
                },
                // DEAD: the source will not recover.
                else => return error.NoEntropy,
            }
        }
        const n = @min(buf.len - i, chunk.len);
        @memcpy(buf[i..][0..n], chunk[0..n]);
        i += n;
    }
}

fn sleep(cycles: u64) void {
    // A bounded spin until a real idle/wait is wired up: the machine timer
    // preempts anyway, so this only fills the rest of the slice in machine mode.
    var i: u64 = 0;
    while (i < cycles) : (i += 1) std.atomic.spinLoopHint();
}

/// idle parks a core with nothing to do until another core or a device wakes
/// it. WFI sleeps the hart; a pending locally enabled interrupt wakes it, and
/// an IPI or device line is handled before checking for work again.
fn idle(core_id: u32) void {
    while (true) {
        if (core_wake[core_id].swap(false, .acquire)) return;
        core_sleeping[core_id].store(true, .release);
        if (core_wake[core_id].load(.acquire)) {
            core_sleeping[core_id].store(false, .release);
            return;
        }
        asm volatile (
            \\ csrw mscratch, sp
            \\ csrsi mstatus, 8
            \\ wfi
            \\ csrci mstatus, 8
        );
        core_sleeping[core_id].store(false, .release);
        mach.riscv64.setSoftwareInterrupt(core_id, false);
        _ = kernel.pollInterrupts(core_id);
    }
}

/// wakeCore posts a wake for `core_id`, raising its software interrupt when it
/// is asleep so WFI returns.
fn wakeCore(core_id: u32) void {
    if (core_id < max_cores) {
        core_wake[core_id].store(true, .release);
        if (core_sleeping[core_id].load(.acquire)) {
            mach.riscv64.setSoftwareInterrupt(core_id, true);
        }
    }
}

/// VM is the kernel's guest type, derived from its public `Runner` so the
/// boot need not name it.
const RunnerFn = @typeInfo(kernel_mod.Env.Runner).pointer.child;
const VM = @typeInfo(@typeInfo(RunnerFn).@"fn".param_types[1].?).pointer.child;

/// mount maps `bytes` of hardware starting at `hw` into `space` at `at`.
/// mount and unmount are the kernel-side memory hooks. In machine mode the
/// kernel addresses hardware directly, so there is nothing to map; the guest
/// mappings are `Space.mount`/`unmount`.
fn mount(space: ?*mach.Space, hw: u64, bytes: u64) anyerror!u64 {
    _ = space;
    _ = bytes;
    return hw;
}

/// unmount is the inverse of `mount`; see there.
fn unmount(space: ?*mach.Space, at: u64, len: u64) anyerror!void {
    _ = space;
    _ = at;
    _ = len;
}

/// resolve is the identity in machine mode: the kernel's own addresses are
/// already hardware addresses.
fn resolve(space: ?*mach.Space, va: u64) anyerror!u64 {
    _ = space;
    return va;
}

/// runner enters the guest for one slice through the riscv64 runner, on the
/// hart named by `ctx.core`.
fn runner(ctx: kernel_mod.Ctx, vm: *VM, max_cycles: u64) u64 {
    const thread = &vm.thread;
    const before = thread.cycle;
    mach.riscv64.run(&harts[ctx.core], thread, &vm.space, max_cycles);
    return thread.cycle - before;
}

/// _start is the image entry, pinned to the start of RAM because QEMU's
/// `-bios none -kernel` jumps there rather than to the ELF entry. Every hart
/// lands here; hart 0 boots the kernel and the rest park until it is ready.
export fn _start() linksection(".text.boot") callconv(.naked) noreturn {
    asm volatile (
        \\ csrr a0, mhartid
        \\ la t0, stacks
        \\ slli t1, a0, 16
        \\ add t0, t0, t1
        \\ li t1, 65536
        \\ add t0, t0, t1
        \\ mv sp, t0
        \\ call bootMain
    );
}

/// shutdownSink writes the final machine state to the serial port.
fn shutdownSink(bytes: []const u8) void {
    uart.write(bytes);
}

/// launchFail reports a decode or launch error and fails the finisher.
fn launchFail(err: anyerror) noreturn {
    uart.write("dnu init: launch failed: ");
    uart.write(@errorName(err));
    uart.putc('\n');
    test_finisher.* = finisher_fail;
    unreachable;
}

export fn bootMain(hartid: u64) callconv(.c) noreturn {
    if (hartid < max_cores) alive[hartid].store(true, .release);
    if (hartid != 0) secondaryMain(@intCast(hartid));
    uart.write("dnu init: riscv64 qemu virt\n");

    // The image the host placed in RAM with QEMU's `-device loader`. It names
    // only the first process's layout; nothing about it is linked in, so one
    // boot runs any program.
    const plan: [*]const u8 = @ptrFromInt(plan_addr);
    if (launch_mod.headerMagic(plan) != launch_mod.image_magic) {
        uart.write("dnu init: bad boot plan\n");
        test_finisher.* = finisher_fail;
        unreachable;
    }
    const plan_slice: []const u8 = plan[0..@intCast(launch_mod.headerLen(plan))];

    // Count the harts the machine started: every live hart recorded itself
    // above, and they all start together, so a short settle suffices.
    var settle: usize = 0;
    while (settle < settle_cycles) : (settle += 1) std.atomic.spinLoopHint();
    var ncores: u32 = 0;
    for (&alive) |a| {
        if (a.load(.acquire)) ncores += 1;
    }

    const default_arena = @as([*]align(4096) u8, @ptrFromInt(arena_start))[0..arena_bytes];

    // Decode the image against the arena; the launcher carves its spans from
    // where the decode left off, so nothing the image's mount array, tags, or
    // pipe lanes live on is reused.
    var decode_fba = std.heap.FixedBufferAllocator.init(default_arena);
    const dalloc = decode_fba.allocator();
    const mounts = dalloc.alloc(launch_mod.Mount, launch_mod.headerNumMounts(plan)) catch |err| launchFail(err);
    var image = launch_mod.decode(dalloc, plan_slice, mounts) catch |err| launchFail(err);
    const taken = boot_mod.takeBootConfig(mounts);
    entropy_seed = taken.config.entropy;
    image.mounts = mounts[0..taken.mounts_len];
    const arena_used = std.mem.alignForward(usize, decode_fba.end_index, 4096);
    const scratch_bytes: u64 = if (taken.config.scratch_bytes >= arena_used and taken.config.scratch_bytes != 0) taken.config.scratch_bytes else arena_bytes;
    const arena = @as([*]align(4096) u8, @ptrFromInt(arena_start))[0..@intCast(scratch_bytes)];

    const devices = [_]launch_mod.Device{
        .{ .kind = .pipe, .data = .{ .pipe = .{ .phys = 0x1_0000_8000, .config = launch_mod.Slice(dev.LaneSpec).empty(), .side = .left } } },
        .{ .kind = .uart, .data = .{ .uart = .{ .phys = uart0 } } },
        .{ .kind = .virtio, .data = .{ .virtio = .{ .phys = 0x1000_1000, .pages = 8, .irq_base = 1, .irq_count = 8 } } },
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
        .shutdown_sink = shutdownSink,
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
        uart.write("dnu init: failed\n");
        test_finisher.* = finisher_fail;
        unreachable;
    };
    mach.riscv64.install(&harts[0], ecall);
    // Release the secondaries, then run hart 0's own schedule. They may reach
    // `kernel.run` before `launch` schedules ID 1; they idle until it does.
    boot_ready.store(true, .release);

    // Enable the device interrupt lines the first process may route. The boot
    // owns the controller; the kernel only claims and completes.
    mach.irqInit();
    {
        var c: u32 = 0;
        while (c < ncores) : (c += 1) {
            var irq_i: u32 = 0;
            while (irq_i < virtio.irq_count) : (irq_i += 1) {
                mach.irqEnable(c, virtio.irq_base + irq_i);
            }
        }
    }
    const status = launch(&kernel, config, image) catch |err| launchFail(err);

    uart.write("init status = ");
    putHex(status);
    uart.putc('\n');
    // Report every scenario environment the first process created, in identity
    // order, so the host can check each role's exit status.
    var id: u32 = 2;
    while (kernel.getState(id)) |st| : (id += 1) {
        uart.write("env status = ");
        putHex(kernel.exitStatus(id) orelse st.ret());
        uart.putc('\n');
    } else |_| {}
    test_finisher.* = finisher_pass;
    unreachable;
}

/// secondaryMain is a non-zero hart: it waits for hart 0's kernel to be ready,
/// installs its own trap vector, and drives the run loop until shutdown.
fn secondaryMain(core_id: u32) noreturn {
    if (core_id >= max_cores) {
        while (true) asm volatile ("wfi");
    }
    while (!boot_ready.load(.acquire)) std.atomic.spinLoopHint();
    mach.riscv64.install(&harts[core_id], ecall);
    kernel.run(core_id) catch {};
    while (true) asm volatile ("wfi");
}

/// ecall is the machine trap handler: it forwards the trap to the kernel, which
/// owns the decoding and the policy. The hart's pointer names its core, so the
/// kernel re-enters as the right caller.
pub fn ecall(hart_ptr: *mach.riscv64.Hart, thread: *mach.riscv64.Thread, cause: u64, tval: u64) void {
    const base: usize = @intFromPtr(&harts[0]);
    const core: u32 = @intCast((@intFromPtr(hart_ptr) - base) / @sizeOf(mach.riscv64.Hart));
    kernel.trap(core, thread, cause, tval);
}

/// putHex writes `value` in hexadecimal with a `0x` prefix.
fn putHex(value: u64) void {
    uart.write("0x");
    var lead = true;
    var shift: usize = 16;
    while (shift > 0) {
        shift -= 1;
        const nibble: u8 = @intCast((value >> @intCast(shift * 4)) & 0xf);
        if (nibble != 0 or !lead or shift == 0) {
            lead = false;
            uart.putc("0123456789abcdef"[nibble]);
        }
    }
}
