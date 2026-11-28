//! kernel is the machine-mode kernel: it owns the environments, schedules them
//! across cores, and runs each through a user-mode runner. The runner itself
//! lives in `riscv64.zig`, so the kernel needs no machine details of its own.
//!
//! `Kernel` takes its randomness as a function pointer rather than a `std.Io`,
//! so a bare-metal build can supply whatever source it has.

const std = @import("std");
const dev = @import("dev");
const svc = @import("svc");

const kernel = @import("kernel.zig");
pub const Kernel = kernel.Kernel;
pub const ID = kernel.ID;
pub const Env = kernel.Env;
pub const Ctx = kernel.Ctx;

const mach = @import("mach");
/// Space is the Sv48 page table the runner installs for the QEMU `virt`
/// machine.
pub const Space = mach.riscv64.Space(.sv48);
/// Root is the page-table root `enterUser` installs in `satp`; it is
/// `space.root`.
pub const Root = mach.riscv64.Table;
/// Thread is the machine's register file.
pub const Thread = mach.riscv64.Thread;
