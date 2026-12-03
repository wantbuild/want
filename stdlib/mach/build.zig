//! mach is a package: the per-architecture machine state (hart registers,
//! page tables, and the per-arch ELF loader). It is target-agnostic, so a
//! consumer resolves it for its own compilation unit's target.
const std = @import("std");

pub fn build(b: *std.Build) void {
    _ = b.addModule("mach", .{
        .root_source_file = b.path("mach.zig"),
    });
}
