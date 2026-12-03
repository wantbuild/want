//! dnu is the guest-side layer above the machine: the device view, the service
//! layer, the kernel scaffolding, and the user-space package. This file owns
//! the build targets for that layer — the modules, the bare-metal guests they
//! embed, the boot path, and the tests — so the root `build.zig` only wires the
//! top-level steps together.
//!
//! It is not a package. The root `build.zig` imports this file and calls
//! `add`, so the sharing is a build-time call, not a dependency.

const std = @import("std");

/// add defines every dnu build target. `zio` is the async I/O runtime the
/// benches link; it is built by the root. `test_step` and `test_fast_step` are
/// the root's aggregate test steps, and `check_step` is its type-check-only
/// step; `add` hangs the dnu tests and check artifacts off them so the root
/// needs no handles back.
pub fn add(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    zio: *std.Build.Module,
    ordered: *std.Build.Module,
    mach: *std.Build.Module,
    test_step: *std.Build.Step,
    test_fast_step: *std.Build.Step,
    check_step: *std.Build.Step,
) void {
    // `mach` is owned by the root build: the machine state and the emulation
    // are used outside dnu too, so `add` takes it rather than registering a
    // second module under the same name.
    //
    // The ECall ABI lives in `src/ecall/faayn/`; the guest-side layer above the
    // machine (device view, services, kernel scaffolding, user-space package)
    // lives in `src/dnu/`.
    //
    // `faayn` is the futex-only ECall ABI and its per-architecture wrappers. It
    // depends on nothing but `std`. Nothing in the emulator imports it; the
    // guest side does.
    const faayn = b.addModule("faayn", .{
        .root_source_file = b.path("src/ecall/faayn/faayn.zig"),
    });
    // `dev` is the guest's view of the memory-mapped devices. It depends on
    // nothing but `std`.
    const dev = b.addModule("dev", .{
        .root_source_file = b.path("src/dnu/dev/root.zig"),
        .target = b.graph.host,
    });
    // `svc` is the guest-side service layer. Its server halves resolve
    // capabilities through the hart's `Space`, so it imports `mach` as well as
    // the device view.
    const svc = b.addModule("svc", .{
        .root_source_file = b.path("src/dnu/svc/root.zig"),
        .imports = &.{
            .{ .name = "dev", .module = dev },
            .{ .name = "mach", .module = mach },
        },
    });
    // `plan` is the scenario descriptor the host writes ahead of the scenario
    // ELF and `testinit` reads back. It is plain data, shared by both builds.
    const plan_mod = b.addModule("plan", .{
        .root_source_file = b.path("src/dnu/plan.zig"),
    });
    // `boot` is the host side of the boot image: it assembles the boot ELF, a
    // PID 1 program, and an optional scenario into what QEMU loads. It also
    // names the `InitConfig`/`Slice` handoff, so `user` and the boot share one
    // type without `user` importing the image builder.
    const boot_mod = b.addModule("boot", .{
        .root_source_file = b.path("src/dnu/boot/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "plan", .module = plan_mod },
            .{ .name = "svc", .module = svc },
        },
    });
    // `user` is the user-space package. It imports the ABI, the services, the
    // handoff, and the hart.
    const user = b.addModule("user", .{
        .root_source_file = b.path("src/dnu/user/root.zig"),
        .imports = &.{
            .{ .name = "mach", .module = mach },
            .{ .name = "dev", .module = dev },
            .{ .name = "svc", .module = svc },
            .{ .name = "boot", .module = boot_mod },
            .{ .name = "faayn", .module = faayn },
        },
    });
    // kernel is still being built. It gets a root so the `dnu` aggregate can
    // name it; nothing compiles the aggregate, so its unfinished half is never
    // analyzed.
    const kernel = b.addModule("kernel", .{
        .root_source_file = b.path("src/dnu/kernel/root.zig"),
        .imports = &.{
            .{ .name = "mach", .module = mach },
            .{ .name = "dev", .module = dev },
            .{ .name = "svc", .module = svc },
            .{ .name = "faayn", .module = faayn },
            .{ .name = "ordered", .module = ordered },
        },
    });
    // `init` boots the first userspace process with a machine-mode capability
    // service. It is the arch-invariant half of the boot path; `boot/<arch>.zig`
    // supplies the machine setup and the board addresses.
    const init_mod = b.addModule("init", .{
        .root_source_file = b.path("src/dnu/init.zig"),
        .imports = &.{
            .{ .name = "mach", .module = mach },
            .{ .name = "dev", .module = dev },
            .{ .name = "svc", .module = svc },
            .{ .name = "kernel", .module = kernel },
        },
    });
    // `dnu` names the guest-side layer's parts together. The re-exports are
    // lazy, so a build analyzes only the members it names. Nothing compiles the
    // aggregate while kernel is unfinished, so the binding is not kept.
    _ = b.addModule("dnu", .{
        .root_source_file = b.path("src/dnu/dnu.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "dev", .module = dev },
            .{ .name = "kernel", .module = kernel },
            .{ .name = "mach", .module = mach },
            .{ .name = "svc", .module = svc },
            .{ .name = "user", .module = user },
        },
    });

    // The bare-metal riscv64 guest programs the user-space tests embed. Each
    // `src/dnu/testdata/prog*.zig` becomes an executable and an entry in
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
            .root_source_file = b.path("src/ecall/linux/linuxemu/testdata/guest.zig"),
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

    // The Go runtime is the real test of the emulator: it is a full-sized
    // Linux program whose startup alone exercises mmap, sched, clocks, signals
    // and clone. It is built here with the host's Go toolchain and embedded
    // like the tiny guest, so `prog15` hosts it without a separate blob. The
    // binary is a build artifact, not source: it lands in the cache (and, when
    // `testdata/gotest/rebuild.sh` is run by hand, next to the source, where
    // `.gitignore` keeps it out of the tree).
    // `go` is not necessarily on the build runner's PATH: a hermetic container
    // fixes PATH, and Zig's environment map keeps the last duplicate, so a
    // caller cannot put `go` on PATH by prepending one. A caller that supplies
    // a toolchain names its root in GOROOT, so prefer `<GOROOT>/bin/go` and
    // fall back to a PATH lookup otherwise.
    const go_exe = if (b.graph.environ_map.get("GOROOT")) |goroot|
        b.fmt("{s}/bin/go", .{goroot})
    else
        "go";
    const go_build = b.addSystemCommand(&.{ go_exe, "build", "-trimpath", "-ldflags=-s -w", "-o" });
    const go_elf = go_build.addOutputFileArg("go_guest.elf");
    go_build.setCwd(b.path("src/ecall/linux/linuxemu/testdata/gotest"));
    go_build.setEnvironmentVariable("GOOS", "linux");
    go_build.setEnvironmentVariable("GOARCH", "riscv64");
    const go_guest_wf = b.addWriteFiles();
    _ = go_guest_wf.addCopyFile(go_elf, "go_guest.elf");
    const go_guest = b.addModule("go_guest", .{
        .root_source_file = go_guest_wf.add("go_guest.zig", "pub const elf = @embedFile(\"go_guest.elf\");\n"),
        .target = faayn_user_target,
    });
    // `linux` is the Linux/RISC-V ABI: the syscall table, the constants an
    // ecall carries, and the host `Service` interface the emulator implements.
    const linux_abi = b.addModule("linux", .{
        .root_source_file = b.path("src/ecall/linux/linux.zig"),
    });
    // `linuxemu` is the emulator itself, as a module a guest can import.
    const linuxemu = b.addModule("linuxemu", .{
        .root_source_file = b.path("src/ecall/linux/linuxemu/linuxemu.zig"),
        .target = faayn_user_target,
        .imports = &.{
            .{ .name = "user", .module = user },
            .{ .name = "svc", .module = svc },
            .{ .name = "dev", .module = dev },
            .{ .name = "linux", .module = linux_abi },
        },
    });
    const guest_dir = "src/dnu/testdata";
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
        const guest = b.addExecutable(.{
            .name = b.fmt("faayn-riscv-{s}", .{stem}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.pathJoin(&.{ guest_dir, b.fmt("{s}.zig", .{stem}) })),
                .target = faayn_user_target,
                .optimize = .ReleaseSmall,
                .imports = &.{
                    .{ .name = "user", .module = user },
                    .{ .name = "svc", .module = svc },
                    .{ .name = "linuxemu", .module = linuxemu },
                    .{ .name = "linux_guest", .module = linux_guest },
                    .{ .name = "go_guest", .module = go_guest },
                },
            }),
        });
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
    // linuxemu is a dnu user-space program that hosts a Linux/RISC-V binary,
    // forwarding and emulating its syscalls. It embeds one guest image so the
    // build type-checks the whole emulator for the target it runs on.
    const linuxemu_exe = b.addExecutable(.{
        .name = "faayn-riscv-linuxemu",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ecall/linux/linuxemu/main.zig"),
            .target = faayn_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "user", .module = user },
                .{ .name = "svc", .module = svc },
                .{ .name = "dev", .module = dev },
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
            .root_source_file = b.path("src/dnu/testdata/testinit.zig"),
            .target = faayn_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "user", .module = user },
                .{ .name = "svc", .module = svc },
                .{ .name = "plan", .module = plan_mod },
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
            .root_source_file = b.path("src/dnu/boot/riscv64.zig"),
            .target = faayn_user_target,
            .optimize = .ReleaseSmall,
            .code_model = .medany,
            .imports = &.{
                .{ .name = "dev", .module = dev },
                .{ .name = "mach", .module = mach },
                .{ .name = "svc", .module = svc },
                .{ .name = "boot", .module = boot_mod },
                .{ .name = "kernel", .module = kernel },
                .{ .name = "init", .module = init_mod },
                .{ .name = "plan", .module = plan_mod },
            },
        }),
    });
    boot_exe.linker_script = b.path("src/dnu/boot/riscv64.ld");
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
            .root_source_file = b.path("src/dnu/boot/amd64.zig"),
            .target = amd64_user_target,
            .optimize = .ReleaseSmall,
            .code_model = .kernel,
            .imports = &.{
                .{ .name = "dev", .module = dev },
                .{ .name = "mach", .module = mach },
                .{ .name = "svc", .module = svc },
                .{ .name = "boot", .module = boot_mod },
                .{ .name = "kernel", .module = kernel },
                .{ .name = "init", .module = init_mod },
                .{ .name = "plan", .module = plan_mod },
            },
        }),
    });
    boot_amd64_exe.root_module.addAssemblyFile(b.path("src/dnu/boot/amd64_entry.S"));
    boot_amd64_exe.linker_script = b.path("src/dnu/boot/amd64.ld");
    const boot_amd64_wf = b.addWriteFiles();
    _ = boot_amd64_wf.addCopyFile(boot_amd64_exe.getEmittedBin(), "boot-amd64.elf");
    const boot_image_amd64 = b.addModule("boot_image_amd64", .{
        .root_source_file = boot_amd64_wf.add("boot_image_amd64.zig", "pub const elf = @embedFile(\"boot-amd64.elf\");\n"),
        .target = target,
    });
    const dnu_boot_amd64_step = b.step("dnu-boot-amd64", "Build the bare-metal amd64 boot image");
    dnu_boot_amd64_step.dependOn(&boot_amd64_exe.step);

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
            .root_source_file = b.path("src/ecall/linux/linuxemu/testdata/guest.zig"),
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

    const go_build_amd64 = b.addSystemCommand(&.{ go_exe, "build", "-trimpath", "-ldflags=-s -w", "-o" });
    const go_elf_amd64 = go_build_amd64.addOutputFileArg("go_guest.elf");
    go_build_amd64.setCwd(b.path("src/ecall/linux/linuxemu/testdata/gotest"));
    go_build_amd64.setEnvironmentVariable("GOOS", "linux");
    go_build_amd64.setEnvironmentVariable("GOARCH", "amd64");
    const go_guest_wf_amd64 = b.addWriteFiles();
    _ = go_guest_wf_amd64.addCopyFile(go_elf_amd64, "go_guest.elf");
    const go_guest_amd64 = b.addModule("go_guest_amd64", .{
        .root_source_file = go_guest_wf_amd64.add("go_guest_amd64.zig", "pub const elf = @embedFile(\"go_guest.elf\");\n"),
        .target = amd64_user_target,
    });

    const linuxemu_amd64 = b.addModule("linuxemu_amd64", .{
        .root_source_file = b.path("src/ecall/linux/linuxemu/linuxemu.zig"),
        .target = amd64_user_target,
        .imports = &.{
            .{ .name = "user", .module = user },
            .{ .name = "svc", .module = svc },
            .{ .name = "dev", .module = dev },
            .{ .name = "linux", .module = linux_abi },
        },
    });
    const amd64_guest_wf = b.addWriteFiles();
    var amd64_guest_source: std.ArrayList(u8) = .empty;
    defer amd64_guest_source.deinit(b.allocator);
    for (guest_stems.items) |stem| {
        const guest = b.addExecutable(.{
            .name = b.fmt("faayn-amd64-{s}", .{stem}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.pathJoin(&.{ guest_dir, b.fmt("{s}.zig", .{stem}) })),
                .target = amd64_user_target,
                .optimize = .ReleaseSmall,
                .imports = &.{
                    .{ .name = "user", .module = user },
                    .{ .name = "svc", .module = svc },
                    .{ .name = "linuxemu", .module = linuxemu_amd64 },
                    .{ .name = "linux_guest", .module = linux_guest_amd64 },
                    .{ .name = "go_guest", .module = go_guest_amd64 },
                },
            }),
        });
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
            .root_source_file = b.path("src/dnu/testdata/testinit.zig"),
            .target = amd64_user_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "user", .module = user },
                .{ .name = "svc", .module = svc },
                .{ .name = "plan", .module = plan_mod },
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

    // health_bench measures a heartbeat round trip over the health protocol's
    // pipe. It is its own module so it can import the service and device
    // modules directly. Run it with `zig build health-bench`.
    const health_bench_mod = b.addModule("health_bench", .{
        .root_source_file = b.path("src/dnu/health_bench.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "svc", .module = svc },
            .{ .name = "dev", .module = dev },
            .{ .name = "zio", .module = zio },
        },
    });
    const health_bench_exe = b.addExecutable(.{
        .name = "health-bench",
        .root_module = health_bench_mod,
    });
    const health_bench_step = b.step("health-bench", "Run the health heartbeat benchmark");
    health_bench_step.dependOn(&b.addRunArtifact(health_bench_exe).step);

    // console_bench measures console write throughput: one chunk produced and
    // consumed per iteration, with the reader XORing what it takes. Like
    // health_bench it imports the service and device modules directly. Run it
    // with `zig build console-bench`.
    const console_bench_mod = b.addModule("console_bench", .{
        .root_source_file = b.path("src/dnu/console_bench.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "svc", .module = svc },
            .{ .name = "dev", .module = dev },
            .{ .name = "zio", .module = zio },
        },
    });
    const console_bench_exe = b.addExecutable(.{
        .name = "console-bench",
        .root_module = console_bench_mod,
    });
    const console_bench_step = b.step("console-bench", "Run the console write benchmark");
    console_bench_step.dependOn(&b.addRunArtifact(console_bench_exe).step);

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
            .root_source_file = b.path("src/ecall/linux/linux.zig"),
            .target = target,
        }),
    });
    // The service layer's own tests. Its server halves resolve capabilities
    // through the hart's `Space`, so this compilation unit imports the
    // emulator as well as the device view.
    const svc_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/dnu/svc/test.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "dev", .module = dev },
                .{ .name = "mach", .module = mach },
            },
        }),
    });
    // The kernel scheduler is its own compilation unit until the rest of
    // `kernel` compiles, so its tests get a root of their own.
    const sched_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/dnu/kernel/sched.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "svc", .module = svc },
                .{ .name = "ordered", .module = ordered },
            },
        }),
    });
    // The kernel's own unit tests: identity, scheduling, mounts, minting, and
    // the futex park/wake path, all with a fake runner and no QEMU.
    const kernel_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/dnu/kernel/test.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "kernel", .module = kernel },
                .{ .name = "mach", .module = mach },
                .{ .name = "dev", .module = dev },
                .{ .name = "svc", .module = svc },
                .{ .name = "faayn", .module = faayn },
            },
        }),
    });
    // The kernel integration harness boots the boot image with the `testinit`
    // userspace payload. It embeds both, so it imports both generated modules.
    const test_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/dnu/test.zig"),
            .target = target,
            .link_libc = true,
            .imports = &.{
                .{ .name = "boot_image", .module = boot_image },
                .{ .name = "testinit_image", .module = testinit_image },
                .{ .name = "user_guest", .module = user_guest },
                .{ .name = "boot_image_amd64", .module = boot_image_amd64 },
                .{ .name = "testinit_image_amd64", .module = testinit_image_amd64 },
                .{ .name = "user_guest_amd64", .module = user_guest_amd64 },
                .{ .name = "plan", .module = plan_mod },
                .{ .name = "boot", .module = boot_mod },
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
        test_tests.root_module,
    };
    for (check_modules) |module| {
        const check = b.addTest(.{ .root_module = module });
        check_step.dependOn(&check.step);
    }

    // `faayn` is the riscv64 hart, its services, and the host-arch sandbox
    // guests. It is the aggregate the root's test steps depend on.
    const faayn_step = b.step("faayn", "Build and test faayn: the riscv64 hart, its services, and the host-arch sandbox guests");
    faayn_step.dependOn(&b.addRunArtifact(dev_tests).step);
    faayn_step.dependOn(&b.addRunArtifact(linux_tests).step);
    faayn_step.dependOn(&b.addRunArtifact(svc_tests).step);
    faayn_step.dependOn(&b.addRunArtifact(sched_tests).step);
    faayn_step.dependOn(&b.addRunArtifact(kernel_tests).step);
    faayn_step.dependOn(&b.addRunArtifact(test_tests).step);
    // Build the bare-metal guests themselves, not just the host test that
    // embeds them.
    for (guest_steps.items) |step| faayn_step.dependOn(step);
    test_step.dependOn(faayn_step);
    test_fast_step.dependOn(faayn_step);

    // `dnu-test` is the kernel integration harness: it boots the kernel with a
    // userspace ELF under QEMU. It is its own step so the QEMU dependency is
    // visible; the test skips without a usable qemu-system-riscv64.
    const dnu_test_step = b.step("dnu-test", "Boot the kernel with a userspace ELF under QEMU");
    dnu_test_step.dependOn(&b.addRunArtifact(test_tests).step);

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
    dnu_step.dependOn(&b.addRunArtifact(test_tests).step);
    for (guest_steps.items) |step| dnu_step.dependOn(step);
}

/// guestLessThan orders the guest program stems so the build is deterministic.
fn guestLessThan(_: void, a: []const u8, c: []const u8) bool {
    return std.mem.lessThan(u8, a, c);
}
