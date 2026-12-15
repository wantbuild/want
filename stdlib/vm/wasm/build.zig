//! build.zig builds the dnu/userspace wasm shim: a small sandbox-root guest
//! that embeds zwasm and runs a module from its mounted filesystem.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .cpu_model = .baseline,
    });

    const zwasm_dep = b.dependency("zwasm", .{
        .target = target,
        .optimize = .ReleaseSmall,
    });
    const zwasm = zwasm_dep.module("zwasm");

    const mach = b.createModule(.{ .root_source_file = b.path("../../mach/mach.zig") });
    const faayn = b.createModule(.{ .root_source_file = b.path("../../faayn/faayn.zig") });
    const dev = b.createModule(.{ .root_source_file = b.path("../../dnu/dev/root.zig") });
    const svc = b.createModule(.{
        .root_source_file = b.path("../../dnu/svc/root.zig"),
        .imports = &.{
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "dnu/mach", .module = mach },
        },
    });
    const launch = b.createModule(.{
        .root_source_file = b.path("../../dnu/launch/launch.zig"),
        .imports = &.{
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "dnu/svc", .module = svc },
        },
    });
    const boot = b.createModule(.{
        .root_source_file = b.path("../../dnu/boot/root.zig"),
        .imports = &.{
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/launch", .module = launch },
        },
    });
    const user = b.createModule(.{
        .root_source_file = b.path("../../dnu/user/root.zig"),
        .imports = &.{
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/boot", .module = boot },
            .{ .name = "dnu/launch", .module = launch },
            .{ .name = "dnu/faayn", .module = faayn },
        },
    });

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
