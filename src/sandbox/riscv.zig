//! riscv64 ptrace register set and syscall emulation hooks.
//!
//! `Regs` is the kernel's `struct user_regs_struct` for riscv64. `a7` holds the
//! syscall number and `a0` the return value, both part of the struct, so
//! `neutralize`/`setReturn` work through `PTRACE_SETREGS`.
//!
//! These hooks follow the kernel ABI but are untested: the sandbox has only
//! been exercised on x86_64.

/// Regs is the riscv64 `struct user_regs_struct`.
pub const Regs = extern struct {
    pc: u64,
    ra: u64,
    sp: u64,
    gp: u64,
    tp: u64,
    t0: u64,
    t1: u64,
    t2: u64,
    s0: u64,
    s1: u64,
    a0: u64,
    a1: u64,
    a2: u64,
    a3: u64,
    a4: u64,
    a5: u64,
    a6: u64,
    a7: u64,
    s2: u64,
    s3: u64,
    s4: u64,
    s5: u64,
    s6: u64,
    s7: u64,
    s8: u64,
    s9: u64,
    s10: u64,
    s11: u64,
    t3: u64,
    t4: u64,
    t5: u64,
    t6: u64,
};

/// skip_request is null: riscv64 keeps the syscall number in `a7`, part of
/// `Regs`, so `neutralize` can clear it through `PTRACE_SETREGS`.
pub const skip_request: ?u32 = null;

/// neutralize sets the syscall number (`a7`) to -1 so the kernel skips it.
pub fn neutralize(regs: *Regs) void {
    regs.a7 = @bitCast(@as(i64, -1));
}

/// setReturn writes the value into `a0`, the syscall return register.
pub fn setReturn(regs: *Regs, value: usize) void {
    regs.a0 = value;
}

/// setEntry points the guest at the image's entry point and stack.
pub fn setEntry(regs: *Regs, entry: u64, stack: u64) void {
    regs.pc = entry;
    regs.sp = stack;
}

/// Every architecture exposes the same UMI type; it is arch-independent and
/// re-exported through the per-arch module so `root.zig` can select both with
/// the same compile-time switch.
pub const Umi = @import("umi.zig").UMI;
