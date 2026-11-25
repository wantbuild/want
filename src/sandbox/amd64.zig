//! x86_64 (`amd64`) ptrace register set and syscall emulation hooks.
//!
//! `Regs` is the kernel's `struct user_regs_struct`, the layout
//! `PTRACE_GETREGS`/`PTRACE_SETREGS` use on x86_64.

/// Regs is the x86_64 `struct user_regs_struct`.
pub const Regs = extern struct {
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    rbp: u64,
    rbx: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rax: u64,
    rcx: u64,
    rdx: u64,
    rsi: u64,
    rdi: u64,
    orig_rax: u64,
    rip: u64,
    cs: u64,
    eflags: u64,
    rsp: u64,
    ss: u64,
    fs_base: u64,
    gs_base: u64,
    ds: u64,
    es: u64,
    fs: u64,
    gs: u64,
};

/// skip_request is null: x86_64 keeps the syscall number in `orig_rax`, which
/// is part of `Regs`, so `neutralize` can clear it through `PTRACE_SETREGS`.
pub const skip_request: ?u32 = null;

/// neutralize sets the syscall number to -1 so the kernel skips the syscall at
/// the next exit stop.
pub fn neutralize(regs: *Regs) void {
    regs.orig_rax = @bitCast(@as(i64, -1));
}

/// setReturn writes the value the guest receives as the syscall's result.
pub fn setReturn(regs: *Regs, value: usize) void {
    regs.rax = value;
}

/// setEntry points the guest at the image's entry point and stack.
pub fn setEntry(regs: *Regs, entry: u64, stack: u64) void {
    regs.rip = entry;
    regs.rsp = stack;
}

/// Every architecture exposes the same UMI type; it is arch-independent and
/// re-exported through the per-arch module so `root.zig` can select both with
/// the same compile-time switch.
pub const UMI = @import("umi.zig").UMI;
