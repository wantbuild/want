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
var pool: [8 << 20]u8 align(4096) = undefined;

/// hart is the kernel's per-core machine state.
var hart: mach.amd64.Hart = .{};

/// kernel is the one kernel this boot runs.
var kernel: kernel_mod.Kernel = undefined;

fn outb(port: u16, value: u8) void {
    asm volatile ("outb %[v], %[p]"
        :
        : [v] "{al}" (value), [p] "{dx}" (port),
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

/// VM is the kernel's guest type, derived from its public `Runner` so the boot
/// need not name it.
const RunnerFn = @typeInfo(kernel_mod.Env.Runner).pointer.child;
const VM = @typeInfo(@typeInfo(RunnerFn).@"fn".param_types[0].?).pointer.child;

/// mount maps `bytes` of hardware starting at `hw` into `space` at `at`. A
/// kernel pool address is offset by `kernel_vma`; a device address is already
/// physical.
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

/// resolve turns a kernel address into a hardware address. The kernel's RAM is
/// identity-mapped, and its high-half pointers alias the physical frame at
/// `va - kernel_vma`.
fn resolve(space: ?*mach.Space, va: u64) anyerror!u64 {
    _ = space;
    return if (va >= mach.amd64.kernel_vma) va - mach.amd64.kernel_vma else va;
}

/// runner enters the guest for one slice through the amd64 runner.
fn runner(vm: *VM, max_cycles: u64) u64 {
    _ = max_cycles;
    mach.amd64.run(&hart, &vm.thread, &vm.space);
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
    const config = Config{
        .image = image,
        .arena = arena,
        .stack_top = 0x2_0000_0000,
        .stack_pages = 16,
        .caps_addr = 0x1_0000_8000,
        .uart_addr = 0x3f8,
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
        serialWrite("dnu init: failed\n");
        halt();
    };
    serialWrite("dnu init: kernel up\n");
    mach.amd64.install(&hart, &amd64_boot_pml4, ecall);
    serialWrite("dnu init: installed\n");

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
    _ = hart_ptr;
    kernel.trap(thread, cause, tval);
}

/// poweroff asks QEMU's ACPI PM to enter S5, which ends the emulator cleanly.
fn poweroff() noreturn {
    // PM1a control block on the `pc` machine; SLP_TYP S5 is 0x2000.
    asm volatile ("outw %[v], %[p]"
        :
        : [v] "{ax}" (@as(u16, 0x2000)), [p] "{dx}" (@as(u16, 0x604)),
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
