//! handoff is the boot-to-userspace ABI: the `InitConfig` the boot hands ID 1,
//! and the `Slice` helper its fields use. `boot/root.zig` re-exports them, so
//! the boot and the `user` library share one definition by importing `boot`.

const svc = @import("dnu/svc");
const cap = svc.cap;

/// Slice is a stable ABI slice: a pointer and a length. It is `extern` so a
/// parent that is compiled separately still agrees on the layout.
pub fn Slice(comptime T: type) type {
    return extern struct {
        ptr: ?[*]T,
        len: u64,

        pub fn init(x: []T) @This() {
            return .{ .ptr = x.ptr, .len = @intCast(x.len) };
        }

        pub fn empty() @This() {
            return .{ .ptr = null, .len = 0 };
        }

        pub fn present(self: @This()) bool {
            return self.ptr != null;
        }

        pub fn slice(self: @This()) []T {
            const p = self.ptr orelse return &.{};
            return p[0..@intCast(self.len)];
        }
    };
}

pub const TokenSlice = Slice(cap.Cap.Token);

/// InitConfig is the environment the boot hands ID 1. It is `extern`, so the
/// layout is fixed and a parent compiled separately can build it: a pointer to
/// one is passed in the last 64-bit register.
///
/// ID 1 gets raw resources (`memory`, `entropy`, `cores`, `uarts`, `timers`) and
/// sets userspace up from them. A scenario a dnu program launches gets a
/// `user.Config` instead, not this.
pub const InitConfig = extern struct {
    /// cap_queue points to where the capability queue is mounted.
    cap_queue: Slice(u8),
    /// memory is a capability to all of the memory the system granted.
    memory: cap.Cap.Token,
    /// entropy seeds the first process's random service. It is derived from a
    /// fresh draw and is not the kernel's capability secret, so handing it over
    /// does not let userspace forge capabilities.
    entropy: [32]u8,
    /// cores is a slice of capabilities to each CPU core: each token points to
    /// a `ComputeSlice` for a full core.
    cores: Slice(cap.Cap.Token),

    /// uarts contains capabilities to each UART device available to the system.
    uarts: Slice(cap.Cap.Token),
    /// timers contains capabilities to each system timer, when the kernel can
    /// mint them.
    timers: Slice(cap.Cap.Token),
    /// irqs contains capabilities to each device interrupt line the machine
    /// wires to userspace, in device-slot order. A holder binds one to a futex
    /// word so an interrupt wakes the word instead of being handled.
    irqs: Slice(cap.Cap.Token),
};
