//! dnu is the guest-side layer above the machine: the device view, the service
//! layer, the kernel scaffolding, and the user-space package. This file is both
//! the dnu package (its `build` creates and exposes the modules) and the
//! step-builder the root calls (`add`) for the bare-metal guests, the boot
//! path, the benches, and the tests.

const std = @import("std");

/// Modules are the dnu package's exposed modules. A consumer reaches them
/// through `b.dependency("dnu").module(name)`.
pub const Modules = struct {
    dev: *std.Build.Module,
    svc: *std.Build.Module,
    plan: *std.Build.Module,
    boot: *std.Build.Module,
    user: *std.Build.Module,
    kernel: *std.Build.Module,
    init: *std.Build.Module,
    dnu: *std.Build.Module,
};

/// build is the package entry: it creates the dnu modules so a consumer can
/// reach them by name through `b.dependency("dnu")`. The `mach` and `faayn`
/// sources are re-exported as `dnu/mach` and `dnu/faayn`, so every dnu module
/// uses one set of those instances and a consumer shares them.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    _ = wire(b, target);
}

fn wire(b: *std.Build, target: std.Build.ResolvedTarget) Modules {
    const mach = b.addModule("dnu/mach", .{ .root_source_file = b.dependency("mach", .{}).path("mach.zig") });
    const faayn = b.addModule("dnu/faayn", .{ .root_source_file = b.dependency("faayn", .{}).path("faayn.zig") });
    const ordered = b.addModule("dnu/ordered", .{ .root_source_file = b.dependency("ordered", .{}).path("src/lib.zig") });
    const dev = b.addModule("dnu/dev", .{
        .root_source_file = b.path("dev/root.zig"),
        .target = b.graph.host,
    });
    const svc = b.addModule("dnu/svc", .{
        .root_source_file = b.path("svc/root.zig"),
        .imports = &.{
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "dnu/mach", .module = mach },
        },
    });
    const plan_mod = b.addModule("dnu/plan", .{
        .root_source_file = b.path("plan.zig"),
    });
    const boot_mod = b.addModule("dnu/boot", .{
        .root_source_file = b.path("boot/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "dnu/plan", .module = plan_mod },
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/mach", .module = mach },
        },
    });
    const user = b.addModule("dnu/user", .{
        .root_source_file = b.path("user/root.zig"),
        .imports = &.{
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/boot", .module = boot_mod },
            .{ .name = "dnu/faayn", .module = faayn },
        },
    });
    const kernel = b.addModule("dnu/kernel", .{
        .root_source_file = b.path("kernel/root.zig"),
        .imports = &.{
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/faayn", .module = faayn },
            .{ .name = "dnu/ordered", .module = ordered },
        },
    });
    const init_mod = b.addModule("init", .{
        .root_source_file = b.path("init.zig"),
        .imports = &.{
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/kernel", .module = kernel },
        },
    });
    const dnu = b.addModule("dnu", .{
        .root_source_file = b.path("dnu.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "dnu/kernel", .module = kernel },
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/user", .module = user },
        },
    });
    return .{ .dev = dev, .svc = svc, .plan = plan_mod, .boot = boot_mod, .user = user, .kernel = kernel, .init = init_mod, .dnu = dnu };
}
