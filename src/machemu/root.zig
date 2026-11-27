//! machemu is the machine-emulation layer. It currently has one machine: the
//! riscv64 user-mode hart.
pub const riscv64 = @import("riscv64/root.zig");

comptime {
    // Referencing the machine pulls its `test` blocks into a `machemu` test
    // build.
    _ = riscv64;
}
