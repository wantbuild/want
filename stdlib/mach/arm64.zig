/// Thread is the aarch64 hart state: pc, sp, pstate, and the 31 general
/// registers.
pub const Thread = extern struct {
    pc: u64 = 0,
    sp: u64 = 0,
    pstate: u64 = 0,
    /// regs is x0..x30.
    regs: [31]u64 = @splat(0),

    pub const nregs = 31;

    pub fn reset(self: *Thread) void {
        self.* = .{};
    }
};

/// Space is this machine's address space. It is a placeholder until the
/// per-machine page table is moved here.
pub const Space = struct {};
