//! riscv64 is the riscv64 entry point for the kernel's capability bootstrap:
//! it sets up the kernel and then initializes the first environment. It does
//! only machine setup — the UART, the allocator, the hart, and the ELF the host
//! placed in RAM — and hands the kernel the board addresses. Everything that is
//! policy (the futex parking, the capability handler, the driver) lives in
//! `stdlib/dnu/kernel/init.zig`.

const std = @import("std");
const dev = @import("dnu/dev");
const mach = @import("dnu/mach");
const plan = @import("dnu/plan");
const kernel_mod = @import("dnu/kernel");

const launch = @import("launch.zig").launch;
const Config = @import("launch.zig").Config;

/// uart0 is where the `virt` machine maps the SiFive UART.
const uart0 = 0x1000_0000;
const uart = dev.UART.initAt(@ptrFromInt(uart0));

/// test_finisher is the SiFive test device; writing finisher_pass powers off.
const test_finisher: *volatile u32 = @ptrFromInt(0x10_0000);
const finisher_pass: u32 = 0x5555;
const finisher_fail: u32 = 0x3333;

/// plan_addr is where the host places the `plan.BootPlan` descriptor with
/// QEMU's `-device loader`; the boot reads it there. It is the one address the
/// host and boot must agree on beyond the board itself.
const plan_addr: u64 = 0x8100_0000;

/// arena_start is the first byte of the RAM the boot hands the first process.
/// It sits above the boot image (whose `pool` and stack are linked here) and
/// the descriptor page, so nothing the boot already owns is reused.
const arena_start: u64 = 0x8190_0000;

/// scenario_addr is where the host places the scenario blob with QEMU's
/// `-device loader`: a `plan.Plan` page followed by the scenario ELF. It sits
/// below the arena, so the two never overlap.
const scenario_addr: u64 = 0x8110_0000;
/// scenario_max bounds the scenario region the boot maps into the first
/// process.
const scenario_max: u64 = 8 << 20;
/// scenario_va is where that region appears in the first process.
const scenario_va: u64 = 0x6_0000_0000;
/// scratch_va is where the region the first process carves child memory from
/// appears.
const scratch_va: u64 = 0x7_0000_0000;

/// pool backs the kernel's allocator, including its page tables, the pipe, and
/// the userspace pages.
var pool: [8 << 20]u8 align(4096) = undefined;

/// hart is the kernel's per-core machine state.
var hart: mach.riscv64.Hart = undefined;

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
fn randomFill(buf: []u8) error{NoEntropy}!void {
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

/// VM is the kernel's guest type, derived from its public `Runner` so the
/// boot need not name it.
const RunnerFn = @typeInfo(kernel_mod.Env.Runner).pointer.child;
const VM = @typeInfo(@typeInfo(RunnerFn).@"fn".param_types[0].?).pointer.child;

/// mount maps `bytes` of hardware starting at `hw` into `space` at `at`.
/// mount and unmount are the kernel-side memory hooks. In machine mode the
/// kernel addresses hardware directly, so there is nothing to do; the guest
/// mappings are `Space.mount`/`unmount`.
fn mount(space: ?*mach.Space, at: u64, hw: u64, bytes: u64) anyerror!void {
    _ = space;
    _ = at;
    _ = hw;
    _ = bytes;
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

/// runner enters the guest for one slice through the riscv64 runner.
fn runner(vm: *VM, max_cycles: u64) u64 {
    const thread = &vm.thread;
    const before = thread.cycle;
    mach.riscv64.run(&hart, thread, &vm.space, max_cycles);
    return thread.cycle - before;
}

/// _start is the image entry, pinned to the start of RAM because QEMU's
/// `-bios none -kernel` jumps there rather than to the ELF entry.
export fn _start() linksection(".text.boot") callconv(.naked) noreturn {
    asm volatile (
        \\ la sp, __stack_top
        \\ call bootMain
    );
}

export fn bootMain() callconv(.c) noreturn {
    uart.write("dnu init: riscv64 qemu virt\n");

    // The descriptor the host placed in RAM with QEMU's `-device loader`. It
    // names the first process and the arena; nothing about them is linked in,
    // so one boot runs any program.
    const bp: *const plan.BootPlan = @ptrFromInt(plan_addr);
    if (bp.magic != plan.boot_magic) {
        uart.write("dnu init: bad boot plan\n");
        test_finisher.* = finisher_fail;
        unreachable;
    }
    const image = @as([*]const u8, @ptrFromInt(bp.program_at))[0..@intCast(bp.program_len)];
    const arena = @as([*]align(4096) u8, @ptrFromInt(arena_start))[0..@intCast(bp.program_at - arena_start)];
    const config = Config{
        .image = image,
        .arena = arena,
        .stack_top = 0x2_0000_0000,
        .stack_pages = 16,
        .caps_addr = 0x1_0000_8000,
        .uart_addr = uart0,
        .uart_pages = 1,
        .round_cycles = 100_000,
        .slot_min_cycles = 1000,
        .scenario_addr = scenario_addr,
        .scenario_max = scenario_max,
        .scenario_va = scenario_va,
    };

    var fba = std.heap.FixedBufferAllocator.init(&pool);
    const a = fba.allocator();
    kernel = kernel_mod.Kernel.init(.{
        .random = randomFill,
        .allocator = a,
        .sleep = sleep,
        .runner = &runner,
        .mount = &mount,
        .unmount = &unmount,
        .resolve = &resolve,
    }, 1, .{
        .round_cycles = config.round_cycles,
        .slot_min_cycles = config.slot_min_cycles,
    }) catch {
        uart.write("dnu init: failed\n");
        test_finisher.* = finisher_fail;
        unreachable;
    };
    mach.riscv64.install(&hart, ecall);

    const status = launch(&kernel, config) catch unreachable;

    uart.write("init status = ");
    putHex(status);
    uart.putc('\n');
    // Report every scenario environment the first process created, in identity
    // order, so the host can check each role's exit status.
    var id: u32 = 2;
    while (kernel.getState(id)) |st| : (id += 1) {
        uart.write("env status = ");
        putHex(st.ret());
        uart.putc('\n');
    } else |_| {}
    test_finisher.* = finisher_pass;
    unreachable;
}

/// ecall is the machine trap handler: it forwards the trap to the kernel, which
/// owns the decoding and the policy.
pub fn ecall(hart_ptr: *mach.riscv64.Hart, thread: *mach.riscv64.Thread, cause: u64, tval: u64) void {
    _ = hart_ptr;
    kernel.trap(thread, cause, tval);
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
