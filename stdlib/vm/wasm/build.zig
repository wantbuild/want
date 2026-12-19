//! build.zig builds the dnu/userspace wasm shim: a small sandbox-root guest
//! that embeds zwasm and runs a module from its mounted filesystem.
//!
//! The dnu modules come from the `dnu` package dependency, not from local
//! `createModule` calls: that keeps the shim's module graph identical to every
//! other dnu consumer, so a new import on a dnu module never has to be
//! mirrored here.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .cpu_model = .baseline,
    });

    const dnu = b.dependency("dnu", .{ .target = target });
    const user = dnu.module("dnu/user");
    const svc = dnu.module("dnu/svc");

    const zwasm_dep = b.dependency("zwasm", .{
        .target = target,
        .optimize = .ReleaseSmall,
    });
    const zwasm = zwasm_dep.module("zwasm");

    const exe = b.addExecutable(.{
        .name = "wasm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "zwasm", .module = zwasm },
            },
        }),
    });
    b.installArtifact(exe);
}
