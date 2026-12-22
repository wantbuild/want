//! kernel is the machine-mode kernel: it owns the environments, schedules them
//! across cores, and runs each through a user-mode runner. The runner itself
//! lives in `riscv64.zig`, so the kernel needs no machine details of its own.
//!
//! `Kernel` takes its randomness as a function pointer rather than a `std.Io`,
//! so a bare-metal build can supply whatever source it has.

const std = @import("std");
const dev = @import("dnu/dev");
const svc = @import("dnu/svc");

const kernel = @import("kernel.zig");
pub const Kernel = kernel.Kernel;
pub const ID = kernel.ID;
/// service is the kernel's implementation of `svc.kernel.Service`, so the boot
/// can drive the launcher directly with the machine kernel behind it.
pub const service = @import("service.zig");
pub const Env = kernel.Env;
pub const Ctx = kernel.Ctx;
pub const DeviceRegion = kernel.DeviceRegion;
pub const LineOps = kernel.LineOps;
pub const LockedAllocator = @import("LockedAllocator.zig").LockedAllocator;

const mach = @import("dnu/mach");
/// Space is the target's page table: the runner installs its root in `satp` or
/// CR3.
pub const Space = mach.Space;
/// Root is the page-table root a runner installs.
pub const Root = mach.Root;
/// Thread is the machine's register file.
pub const Thread = mach.Thread;
