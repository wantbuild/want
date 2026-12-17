//! mach.zig is the per-architecture machine state: the registers a hart keeps
//! so a thread can be suspended and resumed.
//!
//! The definitions are duplicated here rather than imported, so a service can
//! hold a thread's state without depending on any one machine. The target picks
//! the definition, and this file exposes only `Thread`.
const std = @import("std");
const builtin = @import("builtin");

pub const Mach = switch (builtin.cpu.arch) {
    .riscv64 => @import("riscv64.zig"),
    .x86_64 => @import("amd64.zig"),
    .aarch64 => @import("arm64.zig"),
    else => @compileError("mach: no Thread for " ++ @tagName(builtin.cpu.arch)),
};

/// The machines by name, so a server can be told which machine its peer uses
/// even when that is not the machine this code is compiled for.
pub const riscv64 = @import("riscv64.zig");
pub const amd64 = @import("amd64.zig");
pub const arm64 = @import("arm64.zig");

pub const Thread = Mach.Thread;
/// UThread is the target's usermode-visible thread state. On every machine it
/// is the same as `Thread`, whose fields are only the state an unprivileged
/// program can observe.
pub const UThread = Mach.UThread;
/// Space is the target's address space: an Sv48 page table on riscv64, an
/// x86-64 4-level page table on amd64.
pub const Space = switch (builtin.cpu.arch) {
    .riscv64 => riscv64.Space(.sv48),
    .x86_64 => amd64.Space,
    .aarch64 => arm64.Space,
    else => @compileError("mach: no Space for " ++ @tagName(builtin.cpu.arch)),
};
/// Root is the page-table root a runner installs for the target's `Space`.
pub const Root = Space.Root;

/// ecall_cause is the machine's trap cause for a user environment call.
pub const ecall_cause = Mach.ecall_cause;
/// counter_cause is the machine's trap cause for a user counter read, or a
/// sentinel that never appears when the machine has none.
pub const counter_cause = Mach.counter_cause;
/// emulateCounter handles a trapped counter read in software, or returns false
/// when the machine has none to emulate.
pub const emulateCounter = Mach.emulateCounter;
/// isInterrupt reports whether a trap cause is an asynchronous interrupt.
pub const isInterrupt = Mach.isInterrupt;
/// interruptClaim takes the pending device interrupt for a core, or null.
pub const interruptClaim = Mach.interruptClaim;
/// interruptComplete finishes servicing a claimed interrupt.
pub const interruptComplete = Mach.interruptComplete;
/// interruptMask masks or unmasks a device interrupt.
pub const interruptMask = Mach.interruptMask;
/// irq_base is the first device IRQ number on the machine.
pub const irq_base = Mach.irq_base;
/// irqInit initializes the machine's interrupt controller.
pub const irqInit = Mach.irqInit;
/// irqEnable unmasks one device interrupt line on a core.
pub const irqEnable = Mach.irqEnable;
/// setEntry installs the boot handoff registers for the target machine.
pub const setEntry = Mach.setEntry;
/// flushTlb invalidates the current core's non-global TLB entries.
pub const flushTlb = Mach.flushTlb;
/// isTlbIpi reports whether a trap cause is a TLB shootdown IPI.
pub const isTlbIpi = Mach.isTlbIpi;
/// sendTlbIpi sends a TLB shootdown IPI to all other cores.
pub const sendTlbIpi = Mach.sendTlbIpi;
/// currentCore returns the calling core's logical index.
pub const currentCore = Mach.currentCore;

/// tlb_service_hook is installed by the kernel so contended spinlocks can
/// service an in-flight cross-core TLB shootdown and break lock-order cycles.
var tlb_service_hook: ?*const fn () void = null;
pub fn setTlbServiceHook(hook: ?*const fn () void) void {
    tlb_service_hook = hook;
}
pub fn serviceTlbShootdown() void {
    if (tlb_service_hook) |hook| hook();
}

/// invalidateRange invalidates translations for `[va, va + len)`.
pub const invalidateRange = Mach.invalidateRange;

/// elf loads a static riscv64 userspace image into a `Space`.
pub const elf = @import("elf.zig");
