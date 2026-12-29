//! dnu-step is the root side of the dnu build: it builds the bare-metal guests,
//! the boot path, the benches, and the tests off the root's aggregate steps,
//! using the modules the `dnu` package exposes.

const std = @import("std");

/// add builds the bare-metal guests, the boot path, the benches, and the tests
/// off the root's aggregate steps. It uses the modules the `dnu` dependency
/// exposes, so the root and the package share one set of module instances.
/// Payloads are the install steps for the linuxemu sandbox-root ELFs, so the
/// root `binaries` step can expose them without pulling the whole install.
pub const Payloads = struct {
    linuxemu_amd64: *std.Build.Step,
    linuxemu_riscv64: *std.Build.Step,
    guest_amd64: *std.Build.Step,
    guest_riscv64: *std.Build.Step,
    httpguest_amd64: *std.Build.Step,
    httpguest_riscv64: *std.Build.Step,
    github_guest_amd64: *std.Build.Step,
    cloudflare_guest_amd64: *std.Build.Step,
    pipeguest_amd64: *std.Build.Step,
};

pub fn add(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    zio: *std.Build.Module,
    exec_mod: *std.Build.Module,
    elf_mod: *std.Build.Module,
    kvm_mod: *std.Build.Module,
    test_step: *std.Build.Step,
    test_fast_step: *std.Build.Step,
    check_step: *std.Build.Step,
) Payloads {
    const dep = b.dependency("dnu", .{});
    const mach = dep.module("dnu/mach");
    const ordered = dep.module("dnu/ordered");
    const faayn = dep.module("dnu/faayn");
    const dev = dep.module("dnu/dev");
    const svc = dep.module("dnu/svc");
    const boot_mod = dep.module("dnu/boot");
    const user = dep.module("dnu/user");
    const kernel = dep.module("dnu/kernel");
    const init_mod = dep.module("init");
    const launch_mod = dep.module("dnu/launch");
    const scenario_mod = dep.module("dnu/scenario");

    // The bare-metal riscv64 guest programs the user-space tests embed. Each
    // `stdlib/os/dnu/testdata/prog*.zig` becomes an executable and an entry in
    // the generated `user_guest` module, so adding a program is just adding
    // a file.
    const faayn_user_target = b.resolveTargetQuery(.{
        .cpu_arch = .riscv64,
        .os_tag = .freestanding,
    });
    // The amd64 userspace and boot target. The same sources build for both;
    // the kernel picks `mach.Space`/`mach.Thread` from the target.
    const amd64_user_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .cpu_model = .baseline,
    });
    // The arm64 userspace and boot target. The same sources build for all
    // three; the kernel picks `mach.Space`/`mach.Thread` from the target.
    const arm64_user_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .freestanding,
        .cpu_model = .baseline,
    });

    // linuxemu hosts a Linux/RISC-V binary. Its guest image is a real Linux ELF
    // cross-compiled here, embedded as bytes so the test is self-contained.
    const linux_guest_target = b.resolveTargetQuery(.{
        .cpu_arch = .riscv64,
        .os_tag = .linux,
        .abi = .musl,
    });
    const linux_guest_exe = b.addExecutable(.{
        .name = "linux-guest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/linuxemu/testdata/guest.zig"),
            .target = linux_guest_target,
            .optimize = .ReleaseSmall,
        }),
    });
    const linux_guest_wf = b.addWriteFiles();
    _ = linux_guest_wf.addCopyFile(linux_guest_exe.getEmittedBin(), "linux_guest.elf");
    const linux_guest = b.addModule("linux_guest", .{
        .root_source_file = linux_guest_wf.add("linux_guest.zig", "pub const elf = @embedFile(\"linux_guest.elf\");\n"),
        .target = faayn_user_target,
    });

    // `linux` is the Linux/RISC-V ABI: the syscall table, the constants an
    // ecall carries, and the host `Service` interface the emulator implements.
    const linux_abi = b.addModule("linux", .{
        .root_source_file = b.path("stdlib/os/linux/linux.zig"),
    });
    // `linuxemu` is the emulator itself, as a module a guest can import.
    const linuxemu = b.addModule("linuxemu", .{
        .root_source_file = b.path("stdlib/os/dnu/linuxemu/linuxemu.zig"),
        .target = faayn_user_target,
        .imports = &.{
            .{ .name = "dnu/user", .module = user },
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "linux", .module = linux_abi },
        },
    });
    const guest_dir = "stdlib/os/dnu/testdata";
    b.dependOnDirectoryContents(b.path(guest_dir));
    const guest_io = b.graph.io;
    const guest_handle = b.root.openDir(guest_io, guest_dir, .{ .iterate = true }) catch |err|
        std.debug.panic("build: cannot open {s}: {s}", .{ guest_dir, @errorName(err) });
    defer guest_handle.close(guest_io);
    var guest_stems: std.ArrayList([]const u8) = .empty;
    defer guest_stems.deinit(b.allocator);
    var guest_walker = guest_handle.walk(b.allocator) catch |err|
        std.debug.panic("build: cannot walk {s}: {s}", .{ guest_dir, @errorName(err) });
    defer guest_walker.deinit();
    while (guest_walker.next(guest_io) catch |err|
        std.debug.panic("build: cannot walk {s}: {s}", .{ guest_dir, @errorName(err) })) |entry|
    {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.path, "prog")) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const stem = entry.path[0 .. entry.path.len - ".zig".len];
        guest_stems.append(b.allocator, b.allocator.dupe(u8, stem) catch @panic("OOM")) catch @panic("OOM");
    }
    std.mem.sort([]const u8, guest_stems.items, {}, guestLessThan);
    const guest_wf = b.addWriteFiles();
    var guest_module_source: std.ArrayList(u8) = .empty;
    defer guest_module_source.deinit(b.allocator);
    var guest_steps: std.ArrayList(*std.Build.Step) = .empty;
    defer guest_steps.deinit(b.allocator);
    for (guest_stems.items) |stem| {
        // httpguest is a sandbox-root guest, installed by the httpguest_* steps
        // below; it is not a testinit scenario.
        if (std.mem.eql(u8, stem, "httpguest")) continue;
        const guest = addWrappedGuest(
            b,
            b.fmt("faayn-riscv-{s}", .{stem}),
            b.pathJoin(&.{ guest_dir, b.fmt("{s}.zig", .{stem}) }),
            faayn_user_target,
            user,
            &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "linuxemu", .module = linuxemu },
                .{ .name = "linux_guest", .module = linux_guest },
            },
        );
        guest_steps.append(b.allocator, &guest.step) catch @panic("OOM");
        _ = guest_wf.addCopyFile(guest.getEmittedBin(), stem);
        guest_module_source.appendSlice(b.allocator, b.fmt("pub const {s} = @embedFile(\"{s}\");\n", .{ stem, stem })) catch @panic("OOM");
    }
    // The generated Zig file and copies of the artifacts live in the
    // write-files directory, so `@embedFile` resolves next to the source.
    const guest_zig = guest_wf.add("user_guest.zig", guest_module_source.items);
    const user_guest = b.addModule("user_guest", .{
        .root_source_file = guest_zig,
        .target = faayn_user_target,
    });
    // linuxemu built as the sandbox root: a dnu program the QEMU sandbox
    // boots as PID 1, reading the Linux ELF, argv/env, and service queues from
    // the scenario blob. Building it type-checks the whole emulator for the
    // target it runs on.
    const linuxemu_exe = b.addExecutable(.{
        .name = "faayn-riscv-linuxemu",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/linuxemu/main.zig"),
            .target = faayn_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/dev", .module = dev },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "linuxemu", .module = linuxemu },
                .{ .name = "linux_guest", .module = linux_guest },
            },
        }),
    });
    guest_steps.append(b.allocator, &linuxemu_exe.step) catch @panic("OOM");
    const linuxemu_step = b.step("linuxemu", "Build the linuxemu guest program");
    linuxemu_step.dependOn(&linuxemu_exe.step);

    // testinit is the kernel's first userspace process. It is built like a
    // guest but is not one of the `prog*` scenarios, so it is staged on its own.
    const testinit_exe = b.addExecutable(.{
        .name = "faayn-riscv-test-init",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/testdata/testinit.zig"),
            .target = faayn_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "dnu/scenario", .module = scenario_mod },
            },
        }),
    });
    guest_steps.append(b.allocator, &testinit_exe.step) catch @panic("OOM");
    const testinit_wf = b.addWriteFiles();
    _ = testinit_wf.addCopyFile(testinit_exe.getEmittedBin(), "testinit");
    const testinit_image = b.addModule("testinit_image", .{
        .root_source_file = testinit_wf.add("testinit_image.zig", "pub const elf = @embedFile(\"testinit\");\n"),
        .target = faayn_user_target,
    });
    // `init` is the capability bootstrap image: it starts ID 1 and hands it a
    // capability service and a slice of tokens.
    const boot_exe = b.addExecutable(.{
        .name = "dnu-boot",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/boot/riscv64.zig"),
            .target = faayn_user_target,
            .optimize = .ReleaseSmall,
            .code_model = .medany,
            .imports = &.{
                .{ .name = "dnu/dev", .module = dev },
                .{ .name = "dnu/mach", .module = mach },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "dnu/kernel", .module = kernel },
                .{ .name = "init", .module = init_mod },
            },
        }),
    });
    boot_exe.linker_script = b.path("stdlib/os/dnu/boot/riscv64.ld");
    const boot_wf = b.addWriteFiles();
    _ = boot_wf.addCopyFile(boot_exe.getEmittedBin(), "boot.elf");
    const boot_image = b.addModule("boot_image", .{
        .root_source_file = boot_wf.add("boot_image.zig", "pub const elf = @embedFile(\"boot.elf\");\n"),
        .target = target,
    });
    // `dnu-boot` is the bare-metal riscv64 boot image: the kernel plus the
    // `testinit` payload it starts. It is named for the artifact, so the step
    // and what it builds read the same.
    const dnu_boot_step = b.step("dnu-boot", "Build the bare-metal riscv64 boot image");
    dnu_boot_step.dependOn(&boot_exe.step);

    // The amd64 twin of the boot image: the same kernel sources, an x86-64
    // entry stub, and the high-half linker script.
    const boot_amd64_exe = b.addExecutable(.{
        .name = "dnu-boot-amd64",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/boot/amd64.zig"),
            .target = amd64_user_target,
            .optimize = .ReleaseSmall,
            .code_model = .kernel,
            .imports = &.{
                .{ .name = "dnu/dev", .module = dev },
                .{ .name = "dnu/mach", .module = mach },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "dnu/kernel", .module = kernel },
                .{ .name = "init", .module = init_mod },
            },
        }),
    });
    boot_amd64_exe.root_module.addAssemblyFile(b.path("stdlib/os/dnu/boot/amd64_entry.S"));
    boot_amd64_exe.linker_script = b.path("stdlib/os/dnu/boot/amd64.ld");
    const boot_amd64_wf = b.addWriteFiles();
    _ = boot_amd64_wf.addCopyFile(boot_amd64_exe.getEmittedBin(), "boot-amd64.elf");
    const boot_image_amd64 = b.addModule("boot_image_amd64", .{
        .root_source_file = boot_amd64_wf.add("boot_image_amd64.zig", "pub const elf = @embedFile(\"boot-amd64.elf\");\n"),
        .target = target,
    });
    // The usermode driver (src/exec/vm/user.zig) boots these images, so the
    // exec module embeds them too.
    exec_mod.addImport("boot_image", boot_image);
    exec_mod.addImport("boot_image_amd64", boot_image_amd64);
    const dnu_boot_amd64_step = b.step("dnu-boot-amd64", "Build the bare-metal amd64 boot image");
    dnu_boot_amd64_step.dependOn(&boot_amd64_exe.step);

    // The arm64 twin of the boot image: the same kernel sources, an AArch64
    // entry trampoline, and the high-half linker script.
    const boot_arm64_exe = b.addExecutable(.{
        .name = "dnu-boot-arm64",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/boot/arm64.zig"),
            .target = arm64_user_target,
            // ReleaseSmall miscompiles the arm64 boot (the guest hangs before
            // its first ecall); ReleaseSafe is correct, so keep checks on.
            .optimize = .ReleaseSafe,
            .imports = &.{
                .{ .name = "dnu/dev", .module = dev },
                .{ .name = "dnu/mach", .module = mach },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "dnu/kernel", .module = kernel },
                .{ .name = "init", .module = init_mod },
            },
        }),
    });
    boot_arm64_exe.root_module.addAssemblyFile(b.path("stdlib/os/dnu/boot/arm64_entry.S"));
    boot_arm64_exe.linker_script = b.path("stdlib/os/dnu/boot/arm64.ld");
    const boot_arm64_wf = b.addWriteFiles();
    _ = boot_arm64_wf.addCopyFile(boot_arm64_exe.getEmittedBin(), "boot-arm64.elf");
    const boot_image_arm64 = b.addModule("boot_image_arm64", .{
        .root_source_file = boot_arm64_wf.add("boot_image_arm64.zig", "pub const elf = @embedFile(\"boot-arm64.elf\");\n"),
        .target = target,
    });
    const dnu_boot_arm64_step = b.step("dnu-boot-arm64", "Build the bare-metal arm64 boot image");
    dnu_boot_arm64_step.dependOn(&boot_arm64_exe.step);

    // The amd64 twins of the userspace programs and PID 1, including the
    // x86_64 linuxemu and the Linux guests it hosts.
    const linux_guest_target_amd64 = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .musl,
    });
    const linux_guest_exe_amd64 = b.addExecutable(.{
        .name = "linux-guest-amd64",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/linuxemu/testdata/guest.zig"),
            .target = linux_guest_target_amd64,
            .optimize = .ReleaseSmall,
        }),
    });
    const linux_guest_wf_amd64 = b.addWriteFiles();
    _ = linux_guest_wf_amd64.addCopyFile(linux_guest_exe_amd64.getEmittedBin(), "linux_guest.elf");
    const linux_guest_amd64 = b.addModule("linux_guest_amd64", .{
        .root_source_file = linux_guest_wf_amd64.add("linux_guest_amd64.zig", "pub const elf = @embedFile(\"linux_guest.elf\");\n"),
        .target = amd64_user_target,
    });

    const linuxemu_amd64 = b.addModule("linuxemu_amd64", .{
        .root_source_file = b.path("stdlib/os/dnu/linuxemu/linuxemu.zig"),
        .target = amd64_user_target,
        .imports = &.{
            .{ .name = "dnu/user", .module = user },
            .{ .name = "dnu/svc", .module = svc },
            .{ .name = "dnu/dev", .module = dev },
            .{ .name = "linux", .module = linux_abi },
        },
    });
    // The usermode sandbox payloads, installed under fixed names so `zig
    // build binaries` exposes them to the want build system's `zig.build`.
    const linuxemu_amd64_exe = b.addExecutable(.{
        .name = "faayn-amd64-linuxemu",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/linuxemu/main.zig"),
            .target = amd64_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/dev", .module = dev },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "linuxemu", .module = linuxemu_amd64 },
                .{ .name = "linux_guest", .module = linux_guest_amd64 },
            },
        }),
    });
    // Link linuxemu above the guest's low address space so the root guest
    // process can share the emulator's page table without overlapping it.
    linuxemu_amd64_exe.image_base = 0x6000_0000;
    guest_steps.append(b.allocator, &linuxemu_amd64_exe.step) catch @panic("OOM");
    const install_linuxemu_riscv = b.addInstallFile(linuxemu_exe.getEmittedBin(), "bin/linuxemu-riscv64");
    const install_linuxemu_amd64 = b.addInstallFile(linuxemu_amd64_exe.getEmittedBin(), "bin/linuxemu-amd64");
    const install_guest_riscv = b.addInstallFile(linux_guest_exe.getEmittedBin(), "bin/linux-guest-riscv64");
    const install_guest_amd64 = b.addInstallFile(linux_guest_exe_amd64.getEmittedBin(), "bin/linux-guest-amd64");

    // Small Linux corpus programs under linuxemu/testdata/corpus_*.zig. Each
    // becomes an x86_64-linux-musl executable embedded with the linuxemu
    // payload and boot kernel for the dnu linuxemu corpus tests, so the tests
    // need no host install directory or executor plumbing.
    const corpus_dir = "stdlib/os/dnu/linuxemu/testdata";
    b.dependOnDirectoryContents(b.path(corpus_dir));
    const corpus_io = b.graph.io;
    const corpus_handle = b.root.openDir(corpus_io, corpus_dir, .{ .iterate = true }) catch |err|
        std.debug.panic("build: cannot open {s}: {s}", .{ corpus_dir, @errorName(err) });
    defer corpus_handle.close(corpus_io);
    var corpus_names: std.ArrayList([]const u8) = .empty;
    defer corpus_names.deinit(b.allocator);
    var corpus_walker = corpus_handle.walk(b.allocator) catch |err|
        std.debug.panic("build: cannot walk {s}: {s}", .{ corpus_dir, @errorName(err) });
    defer corpus_walker.deinit();
    while (corpus_walker.next(corpus_io) catch |err|
        std.debug.panic("build: cannot walk {s}: {s}", .{ corpus_dir, @errorName(err) })) |entry|
    {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.path, "corpus_")) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const stem = entry.path["corpus_".len .. entry.path.len - ".zig".len];
        corpus_names.append(b.allocator, b.allocator.dupe(u8, stem) catch @panic("OOM")) catch @panic("OOM");
    }
    std.mem.sort([]const u8, corpus_names.items, {}, guestLessThan);
    const linuxemu_test_wf = b.addWriteFiles();
    _ = linuxemu_test_wf.addCopyFile(boot_amd64_exe.getEmittedBin(), "boot-amd64.elf");
    _ = linuxemu_test_wf.addCopyFile(linuxemu_amd64_exe.getEmittedBin(), "linuxemu-amd64.elf");
    var linuxemu_testdata_source: std.ArrayList(u8) = .empty;
    defer linuxemu_testdata_source.deinit(b.allocator);
    linuxemu_testdata_source.appendSlice(b.allocator,
        \\pub const boot_kernel_amd64 = @embedFile("boot-amd64.elf");
        \\pub const linuxemu_amd64 = @embedFile("linuxemu-amd64.elf");
        \\
    ) catch @panic("OOM");
    for (corpus_names.items) |name| {
        const exe = b.addExecutable(.{
            .name = b.fmt("linuxemu-corpus-{s}", .{name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.pathJoin(&.{ corpus_dir, b.fmt("corpus_{s}.zig", .{name}) })),
                .target = linux_guest_target_amd64,
                .optimize = .ReleaseSmall,
            }),
        });
        guest_steps.append(b.allocator, &exe.step) catch @panic("OOM");
        const file_name = b.fmt("corpus-{s}.elf", .{name});
        _ = linuxemu_test_wf.addCopyFile(exe.getEmittedBin(), file_name);
        linuxemu_testdata_source.appendSlice(b.allocator, b.fmt("pub const corpus_{s} = @embedFile(\"{s}\");\n", .{ name, file_name })) catch @panic("OOM");
    }
    const linuxemu_testdata = b.addModule("linuxemu_testdata", .{
        .root_source_file = linuxemu_test_wf.add("linuxemu_testdata.zig", linuxemu_testdata_source.items),
        .target = target,
    });

    // The dnu usermode smoke guest: a pure dnu program (only `dnu/user`),
    // built freestanding and installed under `bin/` for the spore stdlib to
    // run. It is deliberately not one of the `testdata` guests, which are
    // compiled with linuxemu bundled in.
    const httpguest_amd64_exe = b.addExecutable(.{
        .name = "faayn-amd64-httpguest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/testdata/httpguest.zig"),
            .target = amd64_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
            },
        }),
    });
    guest_steps.append(b.allocator, &httpguest_amd64_exe.step) catch @panic("OOM");
    const httpguest_riscv64_exe = b.addExecutable(.{
        .name = "faayn-riscv-httpguest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/testdata/httpguest.zig"),
            .target = faayn_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
            },
        }),
    });
    guest_steps.append(b.allocator, &httpguest_riscv64_exe.step) catch @panic("OOM");
    const install_httpguest_amd64 = b.addInstallFile(httpguest_amd64_exe.getEmittedBin(), "bin/httpguest-amd64");
    const install_httpguest_riscv64 = b.addInstallFile(httpguest_riscv64_exe.getEmittedBin(), "bin/httpguest-riscv64");

    // The pipeguest is the guest half of the direct-KVM host<->userspace Pipe
    // test: it uses only the normal dev.Pipe API and never an IRQ capability.
    const pipeguest_amd64_exe = b.addExecutable(.{
        .name = "faayn-amd64-pipeguest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/testdata/pipeguest.zig"),
            .target = amd64_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/launch", .module = launch_mod },
            },
        }),
    });
    guest_steps.append(b.allocator, &pipeguest_amd64_exe.step) catch @panic("OOM");
    const install_pipeguest_amd64 = b.addInstallFile(pipeguest_amd64_exe.getEmittedBin(), "bin/pipeguest-amd64");

    // The boot benchmark's two guests: a minimal dnu root program and a
    // minimal static Linux ELF it hosts through linuxemu.
    const bootguest_amd64_exe = b.addExecutable(.{
        .name = "faayn-amd64-bootguest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/testdata/bootguest.zig"),
            .target = amd64_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
            },
        }),
    });
    guest_steps.append(b.allocator, &bootguest_amd64_exe.step) catch @panic("OOM");
    const linuxboot_amd64_exe = b.addExecutable(.{
        .name = "linuxboot-amd64",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/testdata/linuxboot.zig"),
            .target = linux_guest_target_amd64,
            .optimize = .ReleaseSmall,
        }),
    });
    guest_steps.append(b.allocator, &linuxboot_amd64_exe.step) catch @panic("OOM");
    const boot_bench_wf = b.addWriteFiles();
    _ = boot_bench_wf.addCopyFile(bootguest_amd64_exe.getEmittedBin(), "bootguest");
    _ = boot_bench_wf.addCopyFile(linuxboot_amd64_exe.getEmittedBin(), "linuxboot");
    const boot_bench_guests = b.addModule("bench_boot_guests", .{
        .root_source_file = boot_bench_wf.add("bench_boot_guests.zig", "pub const dnu_amd64 = @embedFile(\"bootguest\");\n" ++
            "pub const linux_amd64 = @embedFile(\"linuxboot\");\n"),
        .target = target,
    });

    // The GitHub release-upload guest: a pure dnu program (only `dnu/user`)
    // installed for the com/github spore package to run. It reads a request
    // and assets from the fs mount and uploads through the http device.
    const github_guest_amd64_exe = b.addExecutable(.{
        .name = "faayn-amd64-github-guest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/com/github/main.zig"),
            .target = amd64_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
            },
        }),
    });
    guest_steps.append(b.allocator, &github_guest_amd64_exe.step) catch @panic("OOM");
    const install_github_guest_amd64 = b.addInstallFile(github_guest_amd64_exe.getEmittedBin(), "bin/github-guest-amd64");

    // The Cloudflare Pages deploy guest: the same shape as the GitHub one, but
    // it walks the asset tree and talks to the Pages Direct Upload API.
    const cloudflare_guest_amd64_exe = b.addExecutable(.{
        .name = "faayn-amd64-cloudflare-guest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/com/cloudflare/main.zig"),
            .target = amd64_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
            },
        }),
    });
    guest_steps.append(b.allocator, &cloudflare_guest_amd64_exe.step) catch @panic("OOM");
    const install_cloudflare_guest_amd64 = b.addInstallFile(cloudflare_guest_amd64_exe.getEmittedBin(), "bin/cloudflare-guest-amd64");
    const amd64_guest_wf = b.addWriteFiles();
    var amd64_guest_source: std.ArrayList(u8) = .empty;
    defer amd64_guest_source.deinit(b.allocator);
    for (guest_stems.items) |stem| {
        // httpguest is a sandbox-root guest, installed by the httpguest_* steps
        // below; it is not a testinit scenario.
        if (std.mem.eql(u8, stem, "httpguest")) continue;
        const guest = addWrappedGuest(
            b,
            b.fmt("faayn-amd64-{s}", .{stem}),
            b.pathJoin(&.{ guest_dir, b.fmt("{s}.zig", .{stem}) }),
            amd64_user_target,
            user,
            &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "linuxemu", .module = linuxemu_amd64 },
                .{ .name = "linux_guest", .module = linux_guest_amd64 },
            },
        );
        guest_steps.append(b.allocator, &guest.step) catch @panic("OOM");
        _ = amd64_guest_wf.addCopyFile(guest.getEmittedBin(), stem);
        amd64_guest_source.appendSlice(b.allocator, b.fmt("pub const {s} = @embedFile(\"{s}\");\n", .{ stem, stem })) catch @panic("OOM");
    }
    const amd64_guest_zig = amd64_guest_wf.add("user_guest_amd64.zig", amd64_guest_source.items);
    const user_guest_amd64 = b.addModule("user_guest_amd64", .{
        .root_source_file = amd64_guest_zig,
        .target = amd64_user_target,
    });
    const testinit_exe_amd64 = b.addExecutable(.{
        .name = "faayn-amd64-test-init",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/testdata/testinit.zig"),
            .target = amd64_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "dnu/scenario", .module = scenario_mod },
            },
        }),
    });
    guest_steps.append(b.allocator, &testinit_exe_amd64.step) catch @panic("OOM");
    const testinit_wf_amd64 = b.addWriteFiles();
    _ = testinit_wf_amd64.addCopyFile(testinit_exe_amd64.getEmittedBin(), "testinit");
    const testinit_image_amd64 = b.addModule("testinit_image_amd64", .{
        .root_source_file = testinit_wf_amd64.add("testinit_image_amd64.zig", "pub const elf = @embedFile(\"testinit\");\n"),
        .target = amd64_user_target,
    });

    // The arm64 twins of the userspace programs and PID 1. `prog13` hosts a
    // Linux binary, and the `linux` ABI and `linuxemu` only define the riscv64
    // and amd64 guest architectures, so it is left out here; the test that runs
    // it stays riscv64/amd64.
    const arm64_guest_wf = b.addWriteFiles();
    var arm64_guest_source: std.ArrayList(u8) = .empty;
    defer arm64_guest_source.deinit(b.allocator);
    for (guest_stems.items) |stem| {
        if (std.mem.eql(u8, stem, "prog13")) continue;
        if (std.mem.eql(u8, stem, "httpguest")) continue;
        const guest = addWrappedGuest(
            b,
            b.fmt("faayn-arm64-{s}", .{stem}),
            b.pathJoin(&.{ guest_dir, b.fmt("{s}.zig", .{stem}) }),
            arm64_user_target,
            user,
            &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
            },
        );
        guest_steps.append(b.allocator, &guest.step) catch @panic("OOM");
        _ = arm64_guest_wf.addCopyFile(guest.getEmittedBin(), stem);
        arm64_guest_source.appendSlice(b.allocator, b.fmt("pub const {s} = @embedFile(\"{s}\");\n", .{ stem, stem })) catch @panic("OOM");
    }
    const arm64_guest_zig = arm64_guest_wf.add("user_guest_arm64.zig", arm64_guest_source.items);
    const user_guest_arm64 = b.addModule("user_guest_arm64", .{
        .root_source_file = arm64_guest_zig,
        .target = arm64_user_target,
    });
    const testinit_exe_arm64 = b.addExecutable(.{
        .name = "faayn-arm64-test-init",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/testdata/testinit.zig"),
            .target = arm64_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "dnu/user", .module = user },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "dnu/scenario", .module = scenario_mod },
            },
        }),
    });
    guest_steps.append(b.allocator, &testinit_exe_arm64.step) catch @panic("OOM");
    const testinit_wf_arm64 = b.addWriteFiles();
    _ = testinit_wf_arm64.addCopyFile(testinit_exe_arm64.getEmittedBin(), "testinit");
    const testinit_image_arm64 = b.addModule("testinit_image_arm64", .{
        .root_source_file = testinit_wf_arm64.add("testinit_image_arm64.zig", "pub const elf = @embedFile(\"testinit\");\n"),
        .target = arm64_user_target,
    });

    // The dnu benchmarks: each `stdlib/os/dnu/bench/*.zig` becomes an executable
    // and one run under `dnu-bench`, so adding a benchmark is just adding a
    // file. A benchmark imports the service and device layers directly. Each
    // also keeps its own `<stem>-bench` step for running it alone. Benchmarks
    // always build ReleaseFast: a Debug build measures safety checks and
    // unoptimized copies, not the code under test.
    const bench_dir = "stdlib/os/dnu/bench";
    b.dependOnDirectoryContents(b.path(bench_dir));
    const bench_io = b.graph.io;
    const bench_handle = b.root.openDir(bench_io, bench_dir, .{ .iterate = true }) catch |err|
        std.debug.panic("build: cannot open {s}: {s}", .{ bench_dir, @errorName(err) });
    defer bench_handle.close(bench_io);
    var bench_stems: std.ArrayList([]const u8) = .empty;
    defer bench_stems.deinit(b.allocator);
    var bench_walker = bench_handle.walk(b.allocator) catch |err|
        std.debug.panic("build: cannot walk {s}: {s}", .{ bench_dir, @errorName(err) });
    defer bench_walker.deinit();
    while (bench_walker.next(bench_io) catch |err|
        std.debug.panic("build: cannot walk {s}: {s}", .{ bench_dir, @errorName(err) })) |entry|
    {
        if (entry.kind != .file) continue;
        if (std.mem.indexOfAny(u8, entry.path, "/\\") != null) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const stem = entry.path[0 .. entry.path.len - ".zig".len];
        bench_stems.append(b.allocator, b.allocator.dupe(u8, stem) catch @panic("OOM")) catch @panic("OOM");
    }
    std.mem.sort([]const u8, bench_stems.items, {}, guestLessThan);
    const dnu_bench_step = b.step("dnu-bench", "Run the dnu benchmarks");
    for (bench_stems.items) |stem| {
        const bench_mod = b.addModule(b.fmt("bench_{s}", .{stem}), .{
            .root_source_file = b.path(b.pathJoin(&.{ bench_dir, b.fmt("{s}.zig", .{stem}) })),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/dev", .module = dev },
                .{ .name = "zio", .module = zio },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "dnu/scenario", .module = scenario_mod },
                .{ .name = "dnu/mach", .module = mach },
                .{ .name = "boot_image", .module = boot_image },
                .{ .name = "testinit_image", .module = testinit_image },
                .{ .name = "user_guest", .module = user_guest },
                .{ .name = "boot_image_amd64", .module = boot_image_amd64 },
                .{ .name = "testinit_image_amd64", .module = testinit_image_amd64 },
                .{ .name = "user_guest_amd64", .module = user_guest_amd64 },
                .{ .name = "boot_image_arm64", .module = boot_image_arm64 },
                .{ .name = "testinit_image_arm64", .module = testinit_image_arm64 },
                .{ .name = "user_guest_arm64", .module = user_guest_arm64 },
                .{ .name = "elf", .module = elf_mod },
                .{ .name = "kvm", .module = kvm_mod },
                .{ .name = "linuxemu_testdata", .module = linuxemu_testdata },
                .{ .name = "bench_boot_guests", .module = boot_bench_guests },
            },
        });
        const bench_exe = b.addExecutable(.{
            .name = b.fmt("{s}-bench", .{stem}),
            .root_module = bench_mod,
        });
        const bench_step = b.step(b.fmt("{s}-bench", .{stem}), b.fmt("Run the {s} benchmark", .{stem}));
        bench_step.dependOn(&b.addRunArtifact(bench_exe).step);
        dnu_bench_step.dependOn(&b.addRunArtifact(bench_exe).step);
        // `check` type-checks every first-party executable, so the benchmarks
        // ride along as check-only duplicates, like the test roots below.
        const bench_check = b.addExecutable(.{
            .name = b.fmt("{s}-bench-check", .{stem}),
            .root_module = bench_mod,
        });
        check_step.dependOn(&bench_check.step);
    }

    // The device module is a compilation unit of its own, so its layout tests
    // run as their own binary.
    const dev_tests = b.addTest(.{
        .root_module = dev,
    });
    // The Linux ABI's own test anchors the syscall table, so a wrong table is
    // caught without booting anything. The ABI module itself is target-agnostic
    // so `linuxemu` can import it for the guest; the test needs a host root of
    // its own.
    const linux_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/linux/linux.zig"),
            .target = target,
        }),
    });
    // The service layer's own tests. Its server halves resolve capabilities
    // through the hart's `Space`, so this compilation unit imports the
    // emulator as well as the device view.
    const svc_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/svc/test.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "dnu/dev", .module = dev },
                .{ .name = "dnu/mach", .module = mach },
                .{ .name = "faayn", .module = faayn },
            },
        }),
    });
    // The kernel scheduler is its own compilation unit until the rest of
    // `kernel` compiles, so its tests get a root of their own.
    const sched_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/kernel/sched.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/ordered", .module = ordered },
            },
        }),
    });
    // The kernel's own unit tests: identity, scheduling, mounts, minting, and
    // the futex park/wake path, all with a fake runner and no QEMU.
    const kernel_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/kernel/test.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "dnu/kernel", .module = kernel },
                .{ .name = "dnu/mach", .module = mach },
                .{ .name = "dnu/dev", .module = dev },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/faayn", .module = faayn },
            },
        }),
    });
    // The userspace package's own tests. They cover `spawn` and the userspace
    // launcher adapter it drives, so the userspace launch path stays live even
    // though nothing else in the tree calls it yet.
    const user_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/user/root.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "dnu/mach", .module = mach },
                .{ .name = "dnu/dev", .module = dev },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "dnu/faayn", .module = faayn },
            },
        }),
    });
    // The kernel integration harness boots the boot image with the `testinit`
    // userspace payload. It embeds both, so it imports both generated modules.
    const test_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/test.zig"),
            .target = target,
            .link_libc = true,
            .imports = &.{
                .{ .name = "boot_image", .module = boot_image },
                .{ .name = "testinit_image", .module = testinit_image },
                .{ .name = "user_guest", .module = user_guest },
                .{ .name = "boot_image_amd64", .module = boot_image_amd64 },
                .{ .name = "testinit_image_amd64", .module = testinit_image_amd64 },
                .{ .name = "user_guest_amd64", .module = user_guest_amd64 },
                .{ .name = "boot_image_arm64", .module = boot_image_arm64 },
                .{ .name = "testinit_image_arm64", .module = testinit_image_arm64 },
                .{ .name = "user_guest_arm64", .module = user_guest_arm64 },
                .{ .name = "dnu/dev", .module = dev },
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "dnu/scenario", .module = scenario_mod },
                .{ .name = "dnu/mach", .module = mach },
                .{ .name = "elf", .module = elf_mod },
            },
        }),
    });

    // The linuxemu syscall corpus: a host test that boots the real linuxemu
    // payload under the dnu boot image and serves its in-memory virtio-fs
    // mount over shared RAM. It imports only dnu modules and the generated
    // testdata module, with no executor-host dependencies.
    const linuxemu_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/linuxemu/test.zig"),
            .target = target,
            .link_libc = true,
            .imports = &.{
                .{ .name = "dnu/boot", .module = boot_mod },
                .{ .name = "dnu/launch", .module = launch_mod },
                .{ .name = "dnu/mach", .module = mach },
                .{ .name = "dnu/svc", .module = svc },
                .{ .name = "linuxemu_testdata", .module = linuxemu_testdata },
            },
        }),
    });

    // The root's `check` step type-checks every test root without running it.
    // These are the dnu roots; the root lists the rest. A check-only `addTest`
    // has no matching `addRunArtifact`, so the build runner stops after
    // semantic analysis.
    const check_modules = [_]*std.Build.Module{
        dev_tests.root_module,
        linux_tests.root_module,
        svc_tests.root_module,
        sched_tests.root_module,
        kernel_tests.root_module,
        user_tests.root_module,
        test_tests.root_module,
        linuxemu_tests.root_module,
    };
    for (check_modules) |module| {
        const check = b.addTest(.{ .root_module = module });
        check_step.dependOn(&check.step);
    }

    // `faayn` is the riscv64 hart, its services, and the host-arch sandbox
    // guests. It is the aggregate the root's test steps depend on, so it runs
    // the kernel integration harness too; the container it runs in carries a
    // QEMU snapshot (see build/test.want), so QEMU is a hard requirement.
    const faayn_step = b.step("faayn", "Build and test faayn: the riscv64 hart, its services, and the host-arch sandbox guests");
    faayn_step.dependOn(&b.addRunArtifact(dev_tests).step);
    faayn_step.dependOn(&b.addRunArtifact(linux_tests).step);
    faayn_step.dependOn(&b.addRunArtifact(svc_tests).step);
    faayn_step.dependOn(&b.addRunArtifact(sched_tests).step);
    faayn_step.dependOn(&b.addRunArtifact(kernel_tests).step);
    faayn_step.dependOn(&b.addRunArtifact(user_tests).step);
    faayn_step.dependOn(&b.addRunArtifact(test_tests).step);
    // Build the bare-metal guests themselves, not just the host test that
    // embeds them.
    for (guest_steps.items) |step| faayn_step.dependOn(step);
    test_step.dependOn(faayn_step);
    test_fast_step.dependOn(faayn_step);

    // `dnu-test` is the kernel integration harness: it boots the kernel with a
    // userspace ELF under QEMU. It is its own step because it needs a usable
    // QEMU on the host (and, for the guest-booting scenarios, a kernel and
    // initrd in the environment); those are hard requirements, so a host
    // without them fails rather than skips.
    const dnu_test_step = b.step("dnu-test", "Boot the kernel with a userspace ELF under QEMU");
    dnu_test_step.dependOn(&b.addRunArtifact(test_tests).step);
    const linuxemu_test_run = b.addRunArtifact(linuxemu_tests);
    const linuxemu_test_step = b.step("linuxemu-test", "Run the linuxemu syscall corpus tests");
    linuxemu_test_step.dependOn(&linuxemu_test_run.step);
    test_step.dependOn(&linuxemu_test_run.step);

    // `kernel-test` runs the kernel's own unit tests, with no QEMU.
    const kernel_test_step = b.step("kernel-test", "Run the kernel unit tests (no QEMU)");
    kernel_test_step.dependOn(&b.addRunArtifact(kernel_tests).step);

    // `dnu` is the guest-side layer's parts, tested together. Its own module is
    // an aggregate over dev/svc/user/kernel, so the step also runs the parts'
    // tests and builds the guests they embed.
    const dnu_step = b.step("dnu", "Build and test the dnu guest-side layer");
    dnu_step.dependOn(&b.addRunArtifact(dev_tests).step);
    dnu_step.dependOn(&b.addRunArtifact(linux_tests).step);
    dnu_step.dependOn(&b.addRunArtifact(svc_tests).step);
    dnu_step.dependOn(&b.addRunArtifact(sched_tests).step);
    dnu_step.dependOn(&b.addRunArtifact(kernel_tests).step);
    dnu_step.dependOn(&b.addRunArtifact(user_tests).step);
    dnu_step.dependOn(&b.addRunArtifact(test_tests).step);
    dnu_step.dependOn(&linuxemu_test_run.step);
    for (guest_steps.items) |step| dnu_step.dependOn(step);

    return .{
        .linuxemu_amd64 = &install_linuxemu_amd64.step,
        .linuxemu_riscv64 = &install_linuxemu_riscv.step,
        .guest_amd64 = &install_guest_amd64.step,
        .guest_riscv64 = &install_guest_riscv.step,
        .httpguest_amd64 = &install_httpguest_amd64.step,
        .httpguest_riscv64 = &install_httpguest_riscv64.step,
        .github_guest_amd64 = &install_github_guest_amd64.step,
        .cloudflare_guest_amd64 = &install_cloudflare_guest_amd64.step,
        .pipeguest_amd64 = &install_pipeguest_amd64.step,
    };
}

/// addWrappedGuest builds a guest executable whose root sets the freestanding
/// std hooks the `dnu/user` filesystem adapter needs (`std_options_cwd` and
/// the path limits `std.Io.Dir` asks the root for), then imports the guest
/// program as a module so its own declarations and entrypoint exports run.
fn addWrappedGuest(
    b: *std.Build,
    name: []const u8,
    source_path: []const u8,
    target: std.Build.ResolvedTarget,
    user_mod: *std.Build.Module,
    imports: []const std.Build.Module.Import,
) *std.Build.Step.Compile {
    const guest_mod = b.createModule(.{
        .root_source_file = b.path(source_path),
        .target = target,
        .optimize = .ReleaseSmall,
        .imports = imports,
    });
    const root_name = b.fmt("{s}_root.zig", .{name});
    const root_src = std.fmt.allocPrint(b.allocator,
        \\pub const std_options: @import("std").Options = .{{ .page_size_min = 4096, .page_size_max = 4096 }};
        \\pub const std_options_cwd = @import("dnu/user").cwd;
        \\pub const os = @import("dnu/user").os;
        \\comptime {{ _ = @import("guest"); }}
        \\
    , .{}) catch @panic("OOM");
    const root_wf = b.addWriteFiles();
    const root_file = root_wf.add(root_name, root_src);
    const root_mod = b.createModule(.{
        .root_source_file = root_file,
        .target = target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "guest", .module = guest_mod },
            .{ .name = "dnu/user", .module = user_mod },
        },
    });
    return b.addExecutable(.{ .name = name, .root_module = root_mod });
}

/// guestLessThan orders the guest program stems so the build is deterministic.
fn guestLessThan(_: void, a: []const u8, c: []const u8) bool {
    return std.mem.lessThan(u8, a, c);
}
