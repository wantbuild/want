//! build.zig builds the Cloudflare Pages deploy guest for x86_64-freestanding.
//! The spore `github.sp` assembles this directory together with `dnu/`,
//! `mach/`, and `faayn/` from the embedded stdlib and runs
//! `zig build --build-file com/github/build.zig`, so the `../../dnu` paths
//! below resolve inside that one tree.
//!
//! The dnu modules are wired directly rather than through `b.dependency("dnu")`:
//! `dnu/build.zig` also creates `dnu/kernel`, which pulls the external
//! `ordered` package. `dnu/user` only needs dev/svc/boot/plan/mach/faayn, so
//! wiring them by path keeps the build hermetic with no package directory.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .cpu_model = .baseline,
    });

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
    const plan = b.createModule(.{ .root_source_file = b.path("../../dnu/plan.zig") });
    const launch = b.createModule(.{
        .root_source_file = b.path("../../dnu/launch/launch.zig"),
        .imports = &.{
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/plan", .module = plan },
        },
    });
    const boot = b.createModule(.{
        .root_source_file = b.path("../../dnu/boot/root.zig"),
        .imports = &.{
            .{ .name = "dnu/plan", .module = plan },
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
        .name = "cloudflare",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
            },
        }),
    });
    b.installArtifact(exe);
}
