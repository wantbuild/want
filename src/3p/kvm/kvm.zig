//! kvm is the source-root of the third-party KVM integration. `api` holds the
//! Linux KVM ioctl/register ABI wrapper and `Boot` is the x86-64 direct guest
//! boot helper shared by the usermode VM executor and the dnu benchmarks.

const std = @import("std");
const builtin = @import("builtin");

pub const api = @import("api.zig");
pub const Boot = @import("boot.zig").Boot;
pub const Memory = @import("boot.zig").Memory;
pub const Options = @import("boot.zig").Options;
pub const available = @import("boot.zig").available;
pub const RunResult = @import("boot.zig").RunResult;
pub const Vm = api.Vm;
pub const Vcpu = api.Vcpu;
pub const Kvm = api.Kvm;
/// host_supported is true only on Linux x86-64, where the direct backend is
/// implemented.
pub const host_supported = api.host_supported;

/// GuestArch names the guest architectures the VM ops support. Direct KVM
/// currently implements only amd64, but native host detection is kept for all
/// three so callers choose the right backend without a host-specific switch.
pub const GuestArch = enum { amd64, arm64, riscv64 };

/// nativeArch maps this build's host CPU to the guest architecture it can run
/// natively, or null on unsupported hosts.
pub fn nativeArch() ?GuestArch {
    return switch (builtin.cpu.arch) {
        .x86_64 => .amd64,
        .aarch64 => .arm64,
        .riscv64 => .riscv64,
        else => null,
    };
}

/// supportsGuest reports whether direct KVM can boot `arch` on this host.
/// The direct backend is amd64-only, so only a native amd64 guest qualifies;
/// arm64 and riscv64 usermode guests stay on QEMU.
pub fn supportsGuest(arch: GuestArch) bool {
    return host_supported and arch == .amd64 and nativeArch() == .amd64;
}

/// availableFor reports whether direct KVM can run `arch` on this host.
pub fn availableFor(io: std.Io, arch: GuestArch) bool {
    if (!supportsGuest(arch)) return false;
    return available(io);
}

test {
    _ = api;
    _ = @import("boot.zig");
}

test "native arch detection maps every supported host and direct kvm is amd64-only" {
    const expected: ?GuestArch = switch (builtin.cpu.arch) {
        .x86_64 => .amd64,
        .aarch64 => .arm64,
        .riscv64 => .riscv64,
        else => null,
    };
    try std.testing.expectEqual(expected, nativeArch());
    if (host_supported) {
        try std.testing.expect(nativeArch() == .amd64);
        try std.testing.expect(supportsGuest(.amd64));
        try std.testing.expect(!supportsGuest(.arm64));
        try std.testing.expect(!supportsGuest(.riscv64));
    } else {
        try std.testing.expect(!supportsGuest(.amd64));
        try std.testing.expect(!supportsGuest(.arm64));
        try std.testing.expect(!supportsGuest(.riscv64));
    }
}
