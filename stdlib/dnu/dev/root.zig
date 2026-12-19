//! dev is the guest's view of the machine's devices: the `Pipe`, the `Timer`,
//! the `Uart`, the device tree's `rng-seed`, and `virtio`, the split
//! virtqueues and MMIO transport of a virtio device, plus `DynPipe`, which
//! builds a pipe's memory at runtime. Everything else about a device (lane
//! layout, cursors, sizes, ring layout) hangs off those types.
//!
//! The module depends on nothing but `std`: blocking device operations take a
//! `std.Io`, so the caller decides how waits are implemented (on a hart that is
//! the synchronization syscalls, on the host it can be anything else).
const std = @import("std");

/// Pipe is a single-producer single-consumer pipe device.
pub const Pipe = @import("Pipe.zig");
/// Waiter is the pluggable wait/wake pair a pipe can use instead of the raw
/// `std.Io` futex pair.
pub const Waiter = Pipe.Waiter;
/// LaneSpec, Origin, and Direction describe a pipe's lanes and which end
/// writes what, so an embedder (the launcher, say) can configure a pipe's
/// memory without importing `Pipe`.
pub const LaneSpec = Pipe.LaneSpec;
pub const Origin = Pipe.Origin;
pub const Direction = Pipe.Direction;
pub const Timer = @import("Timer.zig").Timer;
/// Uart is the machine's first console: memory-mapped on riscv64, port I/O on
/// an amd64 guest.
pub const UART = @import("UART.zig").UART;
/// random is the entropy the machine's device tree carries: QEMU's
/// `/chosen/rng-seed`.
pub const random = @import("random.zig");
/// DynPipe is a `Pipe` whose lanes are added and dropped at runtime, with the
/// queue memory allocated from an arena the pipe owns.
pub const DynPipe = @import("DynPipe.zig");
/// virtio is the guest's split virtqueues and the modern virtio-mmio transport
/// a driver programs to hand them to the device.
pub const virtio = @import("virtio.zig");

pub const PipeView = struct {
    pipe: Pipe,
    lane_offset: usize,
};

test {
    _ = @import("test.zig");
    _ = @import("random.zig");
}
