//! stdlib/linux is the Linux package: the Linux ABI (`linux.zig`), the emulator
//! that hosts a Linux program as a dnu userspace program (`linuxemu/`), and the
//! Spore bindings (`linux.sp`). This build file makes it buildable on its own
//! (`cd stdlib/linux && zig build`) and exposes `linuxemu` for both guest
//! architectures, so the root build can depend on the package for the artifact.
//!
//! The dnu modules it needs (`dev`, `svc`, `user`, `boot`, `mach`, `faayn`) are
//! wired from the repository's `src/` tree by path, so the package needs no
//! copies and the root's build stays the source of truth for those modules.

const std = @import("std");

/// Arch pairs a dnu userspace target with the Linux guest it hosts.
const Arch = struct {
    name: []const u8,
    dnu: std.Target.Query,
    linux: std.Target.Query,
};

const arches = [_]Arch{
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

pub fn build(b: *std.Build) void {
    // `binaries` installs the linuxemu payloads for both guest architectures,
    // so `cd stdlib/linux && zig build binaries` leaves them under bin/. The
    // root build installs its own copies through the dnu step builder; no ELF
    // is committed.
    const binaries_step = b.step("binaries", "Install the linuxemu payloads");
    binaries_step.dependOn(b.getInstallStep());

    // The dnu modules come from the dnu package, so the emulator and the root
    // share one set of module instances.
    const dnu = b.dependency("dnu", .{});
    const dev = dnu.module("dnu/dev");
    const svc = dnu.module("dnu/svc");
    const user = dnu.module("dnu/user");
    // The Linux ABI and the emulator, the package's own sources.
    const linux = b.addModule("linux", .{
        .root_source_file = b.path("linux.zig"),
    });

    for (arches) |arch| {
        const dnu_target = b.resolveTargetQuery(arch.dnu);
        const linux_target = b.resolveTargetQuery(arch.linux);

        // The tiny Linux guest, compiled as a real static Linux ELF and
        // embedded, so the emulator executable is self-contained. Names are
        // per-arch because the build forbids duplicate module names.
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
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/dev", .module = dev },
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
                    .{ .name = "dnu/user", .module = user },
                    .{ .name = "dnu/svc", .module = svc },
                    .{ .name = "dnu/dev", .module = dev },
                    .{ .name = "linuxemu", .module = linuxemu },
                    .{ .name = "linux_guest", .module = linux_guest },
                },
            }),
        });
        b.installArtifact(exe);
    }
}
