//! build.zig builds the Cloudflare Pages deploy guest for x86_64-freestanding.
//! The spore `cloudflare.sp` assembles this directory together with `os/dnu/`,
//! `mach/`, and `os/faayn/` from the embedded stdlib and runs
//! `zig build --build-file com/cloudflare/build.zig`, so the `../../os/dnu` paths
//! below resolve inside that one tree.
//!
//! The dnu modules are wired directly rather than through `b.dependency("dnu")`:
//! `os/dnu/build.zig` also creates `dnu/kernel`, which pulls the external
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
    const faayn = b.createModule(.{ .root_source_file = b.path("../../os/faayn/faayn.zig") });
    const dev = b.createModule(.{ .root_source_file = b.path("../../os/dnu/dev/root.zig") });
    const svc = b.createModule(.{
        .root_source_file = b.path("../../os/dnu/svc/root.zig"),
        .imports = &.{
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "faayn", .module = faayn },
        },
    });
    const launch = b.createModule(.{
        .root_source_file = b.path("../../os/dnu/launch/launch.zig"),
        .imports = &.{
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "dnu/svc", .module = svc },
        },
    });
    const boot = b.createModule(.{
        .root_source_file = b.path("../../os/dnu/boot/root.zig"),
        .imports = &.{
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/launch", .module = launch },
        },
    });
    const user = b.createModule(.{
        .root_source_file = b.path("../../os/dnu/user/root.zig"),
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
