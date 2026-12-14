//! handoff is the boot-to-userspace ABI: the `InitConfig` the boot hands ID 1,
//! and the `Slice` helper its fields use. `boot/root.zig` re-exports them, so
//! the boot and the `user` library share one definition by importing `boot`.

const std = @import("std");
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

/// max_memory_pieces bounds the tokens a `memory` slice may name. A boot
/// decomposes a range into at most `2 * log2(bytes)` aligned power-of-two
/// pieces, so 64 covers any region a machine hands over.
pub const max_memory_pieces = 64;

/// MapEntry is one boot-installed virtual→physical mapping: the boot placed
/// `len` bytes of physical memory at virtual address `va`, backed by physical
/// `phys`. A guest that knows a region's virtual base (for example a scenario
/// service window) uses the map to name the device-visible physical address
/// its virtio descriptors carry, instead of assuming a fixed layout.
pub const MapEntry = extern struct {
    va: u64,
    phys: u64,
    len: u64,
};

/// mountMemory mounts every piece of a `memory` slice at `base + offset`,
/// concatenated, and returns the total length mapped. The pieces are
/// power-of-two prefixes (a capability names nothing else), but taken together
/// they cover the whole region the boot granted, not just the largest prefix
/// that fits.
pub fn mountMemory(caps: *cap.Client, io: std.Io, id: cap.Cap.Token, memory: TokenSlice, base: u64) !u64 {
    var total: u64 = 0;
    for (memory.slice()) |tok| {
        total += try caps.mount(io, id, .{ .start = @intCast(base + total), .log_size = 0 }, tok, std.math.maxInt(u64));
    }
    return total;
}

/// regionPhys translates `va`, a virtual address inside a region the boot
/// mapped, to the physical address backing it, or null when no mapped region
/// covers it. A guest names virtio buffers in device-visible physical
/// addresses; the boot places regions wherever the machine's RAM is, so the
/// map is the only truthful translation.
pub fn regionPhys(config: *const InitConfig, va: u64) ?u64 {
    for (config.mmap.slice()) |e| {
        if (va >= e.va and va < e.va + e.len) return e.phys + (va - e.va);
    }
    return null;
}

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
    /// memory is a set of capabilities covering all of the memory the system
    /// granted: the boot decomposes the free arena tail into aligned
    /// power-of-two pieces, one token each, so the first process gets the whole
    /// tail rather than only the largest single power-of-two that fits.
    memory: TokenSlice,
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
    /// mmap is the boot's virtual→physical map of the memory regions it
    /// installed. A guest translates the virtual base of a region it was told
    /// about to the physical address its device descriptors must use.
    mmap: Slice(MapEntry),
};
