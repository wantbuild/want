//! dnu is the guest-side layer above the machine: the device view, the service
//! layer, the kernel scaffolding, the user-space package, and the Linux emulator
//! payloads. This file is both the dnu package (its `build` creates and exposes
//! the modules and builds `linuxemu`) and the step-builder the root calls
//! (`add`) for the bare-metal guests, the boot path, the benches, and the tests.

const std = @import("std");

/// Modules are the dnu package's exposed modules. A consumer reaches them
/// through `b.dependency("dnu").module(name)`.
pub const Modules = struct {
    dev: *std.Build.Module,
    svc: *std.Build.Module,
    scenario: *std.Build.Module,
    boot: *std.Build.Module,
    user: *std.Build.Module,
    kernel: *std.Build.Module,
    init: *std.Build.Module,
    launch: *std.Build.Module,
    dnu: *std.Build.Module,
};

/// build is the package entry: it creates the dnu modules so a consumer can
/// reach them by name through `b.dependency("dnu")`, and builds the linuxemu
/// payloads that live under `linuxemu/`. The `mach` and `faayn` sources are
/// re-exported as `dnu/mach` and `dnu/faayn`, so every dnu module uses one set
/// of those instances and a consumer shares them.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const modules = wire(b, target);
    wireLinuxemu(b, modules);
}

/// LinuxArch pairs a dnu userspace target with the Linux guest it hosts. The
/// emulator's two payloads are fixed-architecture artifacts, so they are built
/// regardless of the package's target.
const LinuxArch = struct {
    name: []const u8,
    dnu: std.Target.Query,
    linux: std.Target.Query,
};

const linux_arches = [_]LinuxArch{
    .{
        .name = "amd64",
        .dnu = .{ .cpu_arch = .x86_64, .os_tag = .freestanding, .cpu_model = .baseline },
        .linux = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl },
    },
    .{
        .name = "riscv64",
        .dnu = .{ .cpu_arch = .riscv64, .os_tag = .freestanding },
        .linux = .{ .cpu_arch = .riscv64, .os_tag = .linux, .abi = .musl },
    },
};

/// wireLinuxemu builds the emulator payloads as part of the dnu package. The
/// `binaries` step installs them for both guest architectures; a consumer can
/// also import `linuxemu_<arch>` directly.
fn wireLinuxemu(b: *std.Build, modules: Modules) void {
    const binaries_step = b.step("binaries", "Install the dnu linuxemu payloads");
    binaries_step.dependOn(b.getInstallStep());

    const linux = b.dependency("linux", .{}).module("linux");
    for (linux_arches) |arch| {
        const dnu_target = b.resolveTargetQuery(arch.dnu);
        const linux_target = b.resolveTargetQuery(arch.linux);

        // The tiny Linux guest, compiled as a real static Linux ELF and
        // embedded, so the emulator executable is self-contained.
        const guest = b.addExecutable(.{
            .name = b.fmt("linux-guest-{s}", .{arch.name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("linuxemu/testdata/guest.zig"),
                .target = linux_target,
                .optimize = .ReleaseSmall,
            }),
        });
        const guest_wf = b.addWriteFiles();
        _ = guest_wf.addCopyFile(guest.getEmittedBin(), "linux_guest.elf");
        const linux_guest = b.addModule(b.fmt("linux_guest_{s}", .{arch.name}), .{
            .root_source_file = guest_wf.add(b.fmt("linux_guest_{s}.zig", .{arch.name}), "pub const elf = @embedFile(\"linux_guest.elf\");\n"),
            .target = dnu_target,
        });

        const linuxemu = b.addModule(b.fmt("linuxemu_{s}", .{arch.name}), .{
            .root_source_file = b.path("linuxemu/linuxemu.zig"),
            .target = dnu_target,
            .imports = &.{
                .{ .name = "dnu/user", .module = modules.user },
                .{ .name = "dnu/svc", .module = modules.svc },
                .{ .name = "dnu/dev", .module = modules.dev },
                .{ .name = "linux", .module = linux },
            },
        });

        const exe = b.addExecutable(.{
            .name = b.fmt("linuxemu-{s}", .{arch.name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("linuxemu/main.zig"),
                .target = dnu_target,
                .optimize = .ReleaseSmall,
                .imports = &.{
                    .{ .name = "dnu/user", .module = modules.user },
                    .{ .name = "dnu/svc", .module = modules.svc },
                    .{ .name = "dnu/dev", .module = modules.dev },
                    .{ .name = "dnu/boot", .module = modules.boot },
                    .{ .name = "dnu/launch", .module = modules.launch },
                    .{ .name = "linuxemu", .module = linuxemu },
                    .{ .name = "linux_guest", .module = linux_guest },
                },
            }),
        });
        b.installArtifact(exe);
    }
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
            .{ .name = "faayn", .module = faayn },
        },
    });
    const scenario_mod = b.addModule("dnu/scenario", .{
        .root_source_file = b.path("boot/scenario.zig"),
    });
    const launch = b.addModule("dnu/launch", .{
        .root_source_file = b.path("launch/launch.zig"),
        .imports = &.{
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "dnu/svc", .module = svc },
        },
    });
    const user = b.addModule("dnu/user", .{
        .root_source_file = b.path("user/root.zig"),
        .imports = &.{
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/launch", .module = launch },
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
    const boot_mod = b.addModule("dnu/boot", .{
        .root_source_file = b.path("boot/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/mach", .module = mach },
            .{ .name = "dnu/launch", .module = launch },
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
    return .{ .dev = dev, .svc = svc, .scenario = scenario_mod, .boot = boot_mod, .user = user, .kernel = kernel, .init = init_mod, .launch = launch, .dnu = dnu };
}
