//! riscv64 is the riscv64 entry point for the kernel's capability bootstrap:
//! it sets up the kernel and then initializes the first environment. It does
//! only machine setup — the UART, the allocator, the hart, and the ELF the host
//! placed in RAM — and hands the kernel the board addresses. Everything that is
//! policy (the futex parking, the capability handler, the driver) lives in
//! `src/dnu/kernel/init.zig`.

const std = @import("std");
const dev = @import("dev");
const mach = @import("mach");
const kernel_mod = @import("kernel");

const launch = @import("launch.zig").launch;
const Config = @import("launch.zig").Config;

/// uart0 is where the `virt` machine maps the SiFive UART.
const uart0 = 0x1000_0000;
const uart = dev.UART.initAt(@ptrFromInt(uart0));

/// test_finisher is the SiFive test device; writing finisher_pass powers off.
const test_finisher: *volatile u32 = @ptrFromInt(0x10_0000);
const finisher_pass: u32 = 0x5555;
const finisher_fail: u32 = 0x3333;

/// elf_max bounds the slice the loader parses.
const elf_max: usize = 1 << 20;

/// image_addr is where the host places the userspace ELF with QEMU's
/// `-device loader`. It is the old plan's `load_addr + page_bytes`, inlined now
/// that the boot carries its own config.
const image_addr: u64 = 0x8400_1000;

/// scenario_addr is where the host places the scenario blob with QEMU's
/// `-device loader`: a `plan.Plan` page followed by the scenario ELF.
const scenario_addr: u64 = 0x8500_0000;
/// scenario_max bounds the scenario region the boot maps into the first
/// process.
const scenario_max: u64 = 1 << 20;
/// scenario_va is where that region appears in the first process.
const scenario_va: u64 = 0x6_0000_0000;
/// scratch_va is where the region the first process carves child memory from
/// appears.
const scratch_va: u64 = 0x7_0000_0000;
/// scratch_pages is how much scratch the first process gets: child stacks,
/// shared pages, and service buffers.
const scratch_pages: u64 = 256;

/// config is the one bootstrap this image always runs: `testinit`, the first
/// userspace process and payload of the boot, at `image_addr`, plus the board
/// addresses the first environment uses. A test varies the blob the host loads
/// here; the image itself does not change.
const config: Config = .{
    .image = @as([*]const u8, @ptrFromInt(image_addr))[0..elf_max],
    .stack_top = 0x2_0000_0000,
    .stack_pages = 16,
    .caps_addr = 0x1_0000_8000,
    .tokens_addr = 0x3_0000_0000,
    .round_cycles = 100_000,
    .slot_min_cycles = 1000,
    .scenario_addr = scenario_addr,
    .scenario_max = scenario_max,
    .scenario_va = scenario_va,
    .scratch_va = scratch_va,
    .scratch_pages = scratch_pages,
};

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
const RunnerFn = @typeInfo(kernel_mod.Kernel.Runner).pointer.child;
const VM = @typeInfo(@typeInfo(RunnerFn).@"fn".param_types[0].?).pointer.child;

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

    var fba = std.heap.FixedBufferAllocator.init(&pool);
    const a = fba.allocator();
    kernel = kernel_mod.Kernel.init(.{
        .random = randomFill,
        .allocator = a,
        .sleep = sleep,
    }, 1, .{
        .round_cycles = config.round_cycles,
        .slot_min_cycles = config.slot_min_cycles,
    }) catch {
        uart.write("dnu init: failed\n");
        test_finisher.* = finisher_fail;
        unreachable;
    };
    mach.riscv64.install(&hart, ecall);

    // The image the host placed in RAM with QEMU's `-device loader`.
    const status = launch(&kernel, config, &runner) catch unreachable;

    uart.write("init status = ");
    putHex(status);
    uart.putc('\n');
    // Report every scenario environment the first process created, in identity
    // order, so the host can check each role's exit status.
    var id: u32 = 2;
    while (kernel.getState(id)) |st| : (id += 1) {
        uart.write("env status = ");
        putHex(st.regs[10]);
        uart.putc('\n');
    } else |_| {}
    test_finisher.* = finisher_pass;
    unreachable;
}

/// ecall is the machine trap handler: it decodes the futex ABI and hands every
/// operation straight to the kernel. The guest re-executes an AWAIT ecall on
/// resume, so nothing here advances its pc.
pub fn ecall(hart_ptr: *mach.riscv64.Hart, thread: *mach.riscv64.Thread, cause: u64, tval: u64) void {
    _ = hart_ptr;
    _ = tval;
    // 8 is "environment call from U-mode"; anything else ends the hart.
    if (cause != 8) {
        kernel.exit(kernel.currentOf(0), cause);
        return;
    }
    const raw: i64 = @bitCast(thread.regs[17]);
    if (raw == 0) {
        kernel.exit(kernel.currentOf(0), thread.regs[10]);
    } else if (raw < 0) {
        kernel.notify(kernel.currentOf(0), thread.regs[10], @intCast(-raw));
        thread.pc += 4;
    } else {
        kernel.await(kernel.currentOf(0), @intCast(raw), thread.regs[10]);
    }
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
