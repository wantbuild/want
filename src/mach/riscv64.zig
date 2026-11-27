const std = @import("std");

pub const Thread = extern struct {
    /// pc is the program counter.
    pc: u64 = 0,
    /// regs is x0..x31. x0 is hard-wired to zero; go through `x`/`setX`.
    regs: [32]u64 = @splat(0),
    /// cycle and instret back the read-only counters of the same name.
    cycle: u64 = 0,
    instret: u64 = 0,
    ext_A: ExtA = .{},
    ext_F: ExtF = .{},

    pub const nregs = 32;

    /// ExtA is the A extension's state: the load-reserved address, or `none`
    /// when the reservation is not armed.
    pub const ExtA = extern struct {
        reservation: u64 = none,

        /// none marks an unarmed reservation (`?u64` is not extern-compatible).
        pub const none = std.math.maxInt(u64);

        pub fn reserve(self: *ExtA, addr: u64) void {
            self.reservation = addr;
        }
        pub fn clear(self: *ExtA) void {
            self.reservation = none;
        }
        pub fn matches(self: *const ExtA, addr: u64) bool {
            return self.reservation != none and self.reservation == addr;
        }
    };

    /// ExtF is the F and D extensions' shared register file and control word.
    pub const ExtF = extern struct {
        regs: [32]u64 = @splat(0),
        fcsr: u32 = 0,
    };

    pub fn x(self: *const Thread, i: usize) u64 {
        return if (i == 0) 0 else self.regs[i];
    }

    pub fn setX(self: *Thread, i: usize, v: u64) void {
        if (i != 0) self.regs[i] = v;
    }

    pub fn reset(self: *Thread) void {
        self.* = .{};
    }
};

/// Pte is one RISC-V Sv48 page-table entry. Bits 0-7 are the flags, bits 8-9
/// are reserved for supervisor software, bits 10-53 are the physical page
/// number, and bits 54-63 are reserved. A non-leaf entry names the next level
/// and needs only V; a `Space` only makes 4 KiB leaves, so a higher-level leaf
/// (a megapage or gigapage) never appears.
pub const Pte = packed struct(u64) {
    /// V: the entry is present.
    v: u1 = 0,
    /// R: readable.
    r: u1 = 0,
    /// W: writable.
    w: u1 = 0,
    /// X: executable.
    x: u1 = 0,
    /// U: accessible from user mode.
    u: u1 = 0,
    /// G: global, not flushed on an address-space switch.
    g: u1 = 0,
    /// A: accessed (hardware sets this on a read, write, or execute).
    a: u1 = 0,
    /// D: dirty (hardware sets this on a write).
    d: u1 = 0,
    /// RSW: reserved for supervisor software.
    rsw: u2 = 0,
    /// PPN: the physical page number.
    ppn: u44 = 0,
    /// Reserved for future standard use.
    reserved: u10 = 0,

    /// leaf reports whether the entry names a page rather than a lower table:
    /// the spec makes any of R/W/X set the leaf case.
    pub fn leaf(self: Pte) bool {
        return self.r == 1 or self.w == 1 or self.x == 1;
    }

    /// paddr is the page-aligned address the entry names, for a PPN that is a
    /// real physical page number. A `Space` stores a frame index instead.
    pub fn paddr(self: Pte) u64 {
        return @as(u64, self.ppn) << page_log_bytes;
    }
};

/// page_log_bytes is the log2 of the page size a `Pte`'s PPN counts.
pub const page_log_bytes = 12;

comptime {
    // The point is the layout; pin every field's offset.
    std.debug.assert(@sizeOf(Pte) == 8);
    std.debug.assert(@bitOffsetOf(Pte, "v") == 0);
    std.debug.assert(@bitOffsetOf(Pte, "r") == 1);
    std.debug.assert(@bitOffsetOf(Pte, "w") == 2);
    std.debug.assert(@bitOffsetOf(Pte, "x") == 3);
    std.debug.assert(@bitOffsetOf(Pte, "u") == 4);
    std.debug.assert(@bitOffsetOf(Pte, "a") == 6);
    std.debug.assert(@bitOffsetOf(Pte, "d") == 7);
    std.debug.assert(@bitOffsetOf(Pte, "rsw") == 8);
    std.debug.assert(@bitOffsetOf(Pte, "ppn") == 10);
    std.debug.assert(@bitOffsetOf(Pte, "reserved") == 54);
}

pub const Space = struct {};
