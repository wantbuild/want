//! faayn is a package: the futex-only ECall ABI and its per-architecture
//! wrappers. It depends on nothing but `std`.
const std = @import("std");

pub fn build(b: *std.Build) void {
    _ = b.addModule("faayn", .{
        .root_source_file = b.path("faayn.zig"),
    });
}
