//! aarch64 (`arm64`) ptrace register set and syscall emulation hooks.
//!
//! `Regs` is the kernel's `struct user_pt_regs`. The syscall number is not part
//! of that struct on arm64 (the kernel keeps it in a separate `syscallno`
//! field), so skipping a syscall uses the arm64 `PTRACE_SET_SYSCALL` request
//! rather than `PTRACE_SETREGS`.
//!
//! These hooks follow the kernel ABI but are untested: the sandbox has only
//! been exercised on x86_64.

/// Regs is the aarch64 `struct user_pt_regs`.
pub const Regs = extern struct {
    regs: [31]u64,
    sp: u64,
    pc: u64,
    pstate: u64,
};

/// PTRACE_SET_SYSCALL is the arm64 request that writes the tracee's saved
/// syscall number.
pub const set_syscall_request: u32 = 23;

/// skip_request is non-null on arm64, so the sandbox issues this ptrace request
/// with data -1 instead of calling `neutralize`.
pub const skip_request: ?u32 = set_syscall_request;

/// neutralize is unused on arm64: the syscall number is outside `Regs`.
pub fn neutralize(regs: *Regs) void {
    _ = regs;
}

/// setReturn writes the value into x0, the syscall return register.
pub fn setReturn(regs: *Regs, value: usize) void {
    regs.regs[0] = value;
}

/// setEntry points the guest at the image's entry point and stack.
pub fn setEntry(regs: *Regs, entry: u64, stack: u64) void {
    regs.pc = entry;
    regs.sp = stack;
}

/// Every architecture exposes the same UMI type; it is arch-independent and
/// re-exported through the per-arch module so `root.zig` can select both with
/// the same compile-time switch.
pub const UMI = @import("umi.zig").UMI;
