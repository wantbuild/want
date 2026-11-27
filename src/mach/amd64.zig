/// Thread is the x86-64 hart state: rip, rflags, and the 16 general-purpose
/// registers.
pub const Thread = extern struct {
    rip: u64 = 0,
    rflags: u64 = 0,
    /// regs is rax, rcx, rdx, rbx, rsp, rbp, rsi, rdi, r8..r15.
    regs: [16]u64 = @splat(0),

    pub const nregs = 16;

    pub fn reset(self: *Thread) void {
        self.* = .{};
    }
};

/// Space is this machine's address space. It is a placeholder until the
/// per-machine page table is moved here.
pub const Space = struct {};
