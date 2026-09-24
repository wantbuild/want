const std = @import("std");

pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});

    // Debug builds keep DWARF for stack traces; release builds strip it by
    // default (debug info is the bulk of the binary size). Pass -Dstrip=false
    // to keep symbols in a release build, or -Dstrip=true to strip a Debug one.
    const strip = b.option(bool, "strip", "Strip debug info from installed executables") orelse (optimize != .debug);

    // raylib_display selects raylib's Linux display backend. The default is
    // `wayland` (no X11); `x11` and `both` opt into X11, and `headless` builds
    // raylib's memory platform (a software framebuffer with no display or GL
    // system libraries), which is what a container without a Wayland/X11 stack
    // uses to compile the UI.
    const raylib_display = b.option(
        []const u8,
        "raylib_display",
        "raylib display backend: wayland (default), x11, both, headless",
    ) orelse "wayland";

    // BEGIN outside dependencies
    const raylib_dep = blk: {
        if (std.mem.eql(u8, raylib_display, "wayland")) {
            break :blk b.dependency("raylib_zig", .{
                .target = target,
                .optimize = optimize,
                .linux_display_backend = .Wayland,
            });
        }
        if (std.mem.eql(u8, raylib_display, "x11")) {
            break :blk b.dependency("raylib_zig", .{
                .target = target,
                .optimize = optimize,
                .linux_display_backend = .X11,
            });
        }
        if (std.mem.eql(u8, raylib_display, "both")) {
            break :blk b.dependency("raylib_zig", .{
                .target = target,
                .optimize = optimize,
                .linux_display_backend = .Both,
            });
        }
        if (std.mem.eql(u8, raylib_display, "headless") or std.mem.eql(u8, raylib_display, "memory")) {
            break :blk b.dependency("raylib_zig", .{
                .target = target,
                .optimize = optimize,
                .platform = .memory,
                // rlsw.h (the memory platform's software renderer) self-includes
                // via `#include __FILE__` and re-typedefs; compile it as C11
                // with the build root on the include path.
                .config = "-std=c11 -I.",
            });
        }
        std.debug.panic("unknown -Draylib_display={s}; expected wayland, x11, both, or headless", .{raylib_display});
    };
    const raylib_module = raylib_dep.module("raylib");
    const raylib_artifact = raylib_dep.artifact("raylib");
    const ordered_dep = b.dependency("ordered", .{});
    const ordered_module = ordered_dep.module("ordered");
    const zwasm_dep = b.dependency("zwasm", .{
        .target = target,
        .optimize = optimize,
    });
    const zwasm_module = zwasm_dep.module("zwasm");
    const lmdb_dep = b.dependency("lmdb", .{
        .target = target,
        .optimize = optimize,
    });
    const lmdb_module = lmdb_dep.module("lmdb");
    // END outside dependencies

    const stores_mod = b.addModule("stores", .{
        .root_source_file = b.path("src/stores/stores.zig"),
        .target = target,
    });
    const mycelium_mod = b.addModule("mycelium", .{
        .root_source_file = b.path("src/mycelium/mycelium.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
        },
    });
    const zigcelium_mod = b.addModule("zigcelium", .{
        .root_source_file = b.path("src/zigcelium/zigcelium.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
        },
    });
    const myccanon_mod = b.addModule("myccanon", .{
        .root_source_file = b.path("src/myccanon/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
        },
    });
    // myccanon owns the canonical Struct/TaggedUnion (TypeInfo) definitions and
    // zigcelium's annotated-type path consumes them; allow the cyclical import
    // (Zig permits cyclical module imports).
    zigcelium_mod.addImport("myccanon", myccanon_mod);
    const mvm_mod = b.addModule("mvm", .{
        .root_source_file = b.path("src/mvm/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
        },
    });
    const wantfs_mod = b.addModule("wantfs", .{
        .root_source_file = b.path("src/wantfs/wantfs.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "ordered", .module = ordered_module },
            .{ .name = "lmdb", .module = lmdb_module },
        },
    });
    // The wasm payloads import wantfs only for its pure filesystem code
    // (importStream/materialize/Iter/Writer) and must stay libc-free. A second
    // module of the same sources omits the LMDB import so its C library is not
    // pulled into a wasm build; porting.zig's lmdb import is comptime-gated on
    // the target and is never analyzed here.
    const wantfs_wasm_mod = b.addModule("wantfs_wasm", .{
        .root_source_file = b.path("src/wantfs/wantfs.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = .wasi,
        }),
        .link_libc = false,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "ordered", .module = ordered_module },
        },
    });
    // `wantignore` parses the root `.wantignore` file and matches import paths
    // against it (gitignore semantics). It is its own module so `pipeline`
    // (which owns the worktree) can use it without a module cycle.
    const wantignore_mod = b.addModule("wantignore", .{
        .root_source_file = b.path("src/wantignore/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "wantfs", .module = wantfs_mod },
        },
    });
    // Generate a Zig source containing the standard library as a JSON object of
    // package path -> contents, embedded into the spore module at compile time.
    const stdlib_json = embedDirJSON(b, "src/spore/stdlib") catch |err| {
        std.debug.print("failed to generate the spore standard library: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    const stdlib_wf = b.addWriteFiles();
    const stdlib_mod = stdlib_wf.add("spore_stdlib.zig", std.fmt.allocPrint(
        b.allocator,
        "pub const json = \\\\{s}\n;\n",
        .{stdlib_json},
    ) catch @panic("OOM"));
    const spore_stdlib_mod = b.addModule("spore_stdlib", .{
        .root_source_file = stdlib_mod,
        .target = target,
    });
    const spore_mod = b.addModule("spore", .{
        .root_source_file = b.path("src/spore/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "mvm", .module = mvm_mod },
            .{ .name = "spore_stdlib", .module = spore_stdlib_mod },
            .{ .name = "myccanon", .module = myccanon_mod },
        },
    });

    // Generate a Zig source for the *want* build standard library (top-level
    // stdlib/), independent of the spore stdlib: a JSON object of package
    // path -> contents embedded into the `want` module (not spore_stdlib) so
    // `run` can pass it to a spore Builder alongside the worktree source and
    // the spore stdlib.
    const want_stdlib_json = embedDirJSON(b, "stdlib") catch |err| {
        std.debug.print("failed to generate the want standard library: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    const want_stdlib_wf = b.addWriteFiles();
    const want_stdlib_file = want_stdlib_wf.add("want_stdlib.zig", std.fmt.allocPrint(
        b.allocator,
        "pub const json = \\\\{s}\n;\n",
        .{want_stdlib_json},
    ) catch @panic("OOM"));
    const want_stdlib_mod = b.addModule("stdlib", .{
        .root_source_file = want_stdlib_file,
        .target = target,
    });

    // `sys` is the core system module. It must NOT depend on the UI (raylib);
    // only the `want_ui` entry point pulls in the UI.
    const sys_mod = b.addModule("sys", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .link_libc = true,
        .link_libcpp = false,
        .imports = &.{
            .{ .name = "ordered", .module = ordered_module },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "myccanon", .module = myccanon_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "mvm", .module = mvm_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "wantignore", .module = wantignore_mod },
            .{ .name = "spore", .module = spore_mod },
            .{ .name = "zwasm", .module = zwasm_module },
            .{ .name = "lmdb", .module = lmdb_module },
        },
        .error_tracing = true,
    });

    // `want` is the build-system module: it plans and runs builds from a source
    // snapshot, owns PathSet, and provides the want-init task builder. It depends
    // on `sys` (for the System and wasm executor) but not on `pipeline`: the
    // dependency runs the other way, so `pipeline` can build on `want`.
    const want_mod = b.addModule("want", .{
        .root_source_file = b.path("src/want/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "myccanon", .module = myccanon_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "spore", .module = spore_mod },
            .{ .name = "stdlib", .module = want_stdlib_mod },
        },
    });

    // `pipeline` is the continuous-build module. A WorkTree watches a directory
    // and publishes snapshots of its contents; a Pipeline turns snapshot
    // generations into build jobs. It depends on `want` for the PathSet query
    // and the TaskBuilder interface.
    const pipeline_mod = b.addModule("pipeline", .{
        .root_source_file = b.path("src/pipeline/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "wantignore", .module = wantignore_mod },
            .{ .name = "ordered", .module = ordered_module },
            .{ .name = "lmdb", .module = lmdb_module },
            .{ .name = "want", .module = want_mod },
        },
    });

    // `git` is the git worktree discovery helper used by `cmd`, `ui`, and
    // `wantfs`.
    const git_mod = b.addModule("git", .{
        .root_source_file = b.path("src/git/git.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
        },
    });
    // wantfs's git importer consumes the git module; wire the import after the
    // fact since wantfs is declared above.
    wantfs_mod.addImport("git", git_mod);
    // `sys` builds a git.Repo for System.gitImporter; wire it after the fact too.
    sys_mod.addImport("git", git_mod);

    // `ui` is the interactive UI library. It depends on `sys`, `want`,
    // `pipeline`, `git`, and raylib. It must not be referenced by `cmd`, so the
    // CLI never links raylib; only the `want_ui` entry point below pulls it in.
    const ui_mod = b.addModule("ui", .{
        .root_source_file = b.path("src/ui/ui.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "want", .module = want_mod },
            .{ .name = "pipeline", .module = pipeline_mod },
            .{ .name = "git", .module = git_mod },
            .{ .name = "raylib", .module = raylib_module },
            .{ .name = "ordered", .module = ordered_module },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
        },
    });

    // `cmd` is the CLI entry point. It references `sys` and the build modules,
    // but never the UI, so the `want` executable does not link raylib.
    const cmd_mod = b.addModule("cmd", .{
        .root_source_file = b.path("src/cmd/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "git", .module = git_mod },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "spore", .module = spore_mod },
            .{ .name = "want", .module = want_mod },
            .{ .name = "pipeline", .module = pipeline_mod },
        },
        .error_tracing = true,
    });

    // `want_ui` is the interactive-UI entry point. It is the only module that
    // pulls in `ui` and, transitively, raylib.
    const want_ui_mod = b.addModule("want_ui", .{
        .root_source_file = b.path("src/ui/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "git", .module = git_mod },
            .{ .name = "ui", .module = ui_mod },
        },
        .error_tracing = true,
    });

    // linuxTarget is used for builds which should always be for linux.
    // e.g. container shims, and container test payloads
    const linuxTarget = b.resolveTargetQuery(.{ .os_tag = .linux });

    const shim_exe = b.addExecutable(.{
        .name = "want-shim",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/exec/linux/shim.zig"),
            .target = linuxTarget,
            .optimize = .ReleaseSmall,
            .link_libc = false,
            .link_libcpp = false,
            .pic = true,
            .error_tracing = true,
        }),
    });

    const payload_test_exe = b.addExecutable(.{
        .name = "want-payload-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/exec/linux/payload_test_main.zig"),
            .target = linuxTarget,
            .optimize = optimize,
        }),
    });

    // `harness_mod` is the standalone WASM syscall bridge
    // (src/exec/wasm/harness.zig). It is libc-free and pulls in nothing beyond
    // std, stores, mycelium, and zigcelium, so a wasm payload importing only it
    // can build without libc (which would otherwise force crt1's `_start` and
    // preclude `export fn _start`). `link_libc = false` is explicit so any future
    // import that touches `std.c.*` (e.g. zwasm's std.c.getenv) fails to compile
    // rather than silently re-introducing the libc dependency.
    const harness_mod = b.addModule("harness", .{
        .root_source_file = b.path("src/exec/wasm/harness.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = .wasi,
        }),
        .link_libc = false,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "wantfs", .module = wantfs_wasm_mod },
        },
    });

    const wasm_payload_test_exe = b.addExecutable(.{
        .name = "want-wasm-payload-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/exec/wasm/payload_test_main.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .wasi,
            }),
            .optimize = optimize,
            .link_libc = false,
            .imports = &.{
                .{ .name = "harness", .module = harness_mod },
            },
        }),
    });

    // `want-init` is the WASI entrypoint for the `want` build system, rooted
    // at src/want/init.zig. It imports only `harness`, keeping the dep graph
    // free of `sys`/`zwasm`/libc so the wasi-libc crt1 is not linked and the
    // module's own `export fn _start` is the WASI entry symbol (matching the
    // payload_test_main.zig pattern). `link_libc = false` guards against
    // regressions: adding a libc-dependent import will fail the build.
    const want_init_exe = b.addExecutable(.{
        .name = "want-init",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/want/init.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .wasi,
            }),
            .optimize = optimize,
            .link_libc = false,
            .imports = &.{
                .{ .name = "harness", .module = harness_mod },
            },
        }),
    });

    const embedded_bins = b.addUpdateSourceFiles();
    embedded_bins.addCopyFileToSource(shim_exe.getEmittedBin(), "src/embedded/want-shim");
    embedded_bins.addCopyFileToSource(payload_test_exe.getEmittedBin(), "src/embedded/want-payload-test");
    embedded_bins.addCopyFileToSource(wasm_payload_test_exe.getEmittedBin(), "src/embedded/want-wasm-payload-test.wasm");
    embedded_bins.addCopyFileToSource(want_init_exe.getEmittedBin(), "src/want/embedded/want-init.wasm");

    const exe = b.addExecutable(.{
        .name = "want",
        .root_module = cmd_mod,
        .use_lld = false,
        .use_llvm = false,
    });
    exe.step.dependOn(&embedded_bins.step);

    const ui_exe = b.addExecutable(.{
        .name = "want-ui",
        .root_module = want_ui_mod,
        .use_lld = false,
        .use_llvm = false,
    });
    ui_exe.root_module.linkLibrary(raylib_artifact);
    ui_exe.step.dependOn(&embedded_bins.step);

    // This declares intent for the executable to be installed into the
    // install prefix when running `zig build` (i.e. when executing the default
    // step). By default the install prefix is `zig-out/` but can be overridden
    // by passing `--prefix` or `-p`.
    b.installArtifact(exe);
    b.installArtifact(ui_exe);
    b.installArtifact(want_init_exe);

    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    run_cmd.addPassthruArgs();

    // `run-ui` builds and launches the interactive UI (`zig build run-ui`).
    const run_ui_step = b.step("run-ui", "Run the interactive UI");
    const run_ui_cmd = b.addRunArtifact(ui_exe);
    run_ui_cmd.step.dependOn(b.getInstallStep());
    run_ui_cmd.addPassthruArgs();
    run_ui_step.dependOn(&run_ui_cmd.step);

    // One test artifact per root module. A test executable only covers a single
    // module, so each module gets its own. Building/running one of these only
    // pulls in that module's dependency closure, so `zig build <module>` can be
    // used to test a module in isolation even if the rest of the project is
    // broken. Note: `want` (the library `mod`) and the `exe` (src/main.zig) both
    // embed the shim/payload binaries at comptime, so they depend on
    // `embedded_bins.step` first.
    const stores_tests = b.addTest(.{
        .root_module = stores_mod,
    });
    const mycelium_tests = b.addTest(.{
        .root_module = mycelium_mod,
    });
    const mvm_tests = b.addTest(.{
        .root_module = mvm_mod,
    });
    const spore_tests = b.addTest(.{
        .root_module = spore_mod,
    });
    const zigcelium_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zigcelium/zigcelium_test.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "stores", .module = stores_mod },
                .{ .name = "mycelium", .module = mycelium_mod },
                .{ .name = "zigcelium", .module = zigcelium_mod },
                .{ .name = "myccanon", .module = myccanon_mod },
                .{ .name = "wantfs", .module = wantfs_mod },
            },
        }),
    });
    const wantfs_tests = b.addTest(.{
        .root_module = wantfs_mod,
    });
    const wantignore_tests = b.addTest(.{
        .root_module = wantignore_mod,
    });
    const mod_tests = b.addTest(.{
        .root_module = sys_mod,
    });
    mod_tests.step.dependOn(&embedded_bins.step);

    // `want_tests` covers src/want/test.zig, which runs the embedded
    // `want-init.wasm` through the host wasm executor. The test's
    // `@embedFile("embedded/want-init.wasm")` resolves to
    // `src/want/embedded/want-init.wasm`. It depends on `embedded_bins` for
    // that @embedFile.
    const want_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/want/test.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "sys", .module = sys_mod },
                .{ .name = "stores", .module = stores_mod },
                .{ .name = "mycelium", .module = mycelium_mod },
                .{ .name = "zigcelium", .module = zigcelium_mod },
                .{ .name = "wantfs", .module = wantfs_mod },
                .{ .name = "spore", .module = spore_mod },
                .{ .name = "myccanon", .module = myccanon_mod },
                .{ .name = "stdlib", .module = want_stdlib_mod },
                .{ .name = "want", .module = want_mod },
                .{ .name = "mvm", .module = mvm_mod },
                .{ .name = "zwasm", .module = zwasm_module },
            },
        }),
    });
    want_tests.step.dependOn(&embedded_bins.step);

    // `pipeline_tests` runs the tests defined inside the `pipeline` library
    // module itself (notably src/pipeline/worktree.zig). A test artifact only
    // covers its own root module, so importing `pipeline` from `want_tests`
    // would not run them. It depends on `embedded_bins` because its `sys`
    // dependency embeds generated payload binaries.
    const pipeline_tests = b.addTest(.{
        .root_module = pipeline_mod,
    });
    pipeline_tests.step.dependOn(&embedded_bins.step);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    exe_tests.step.dependOn(&embedded_bins.step);

    // One top-level step per module: `zig build <name>` builds and runs that
    // module's tests in isolation, independent of breakage anywhere else.
    // Modules are listed leaf-first so a step only builds what it names; the
    // aggregate `test` step below depends on every one of these, so `zig build
    // test` still runs the whole suite.
    const stores_step = b.step("stores", "Build and test the stores module");
    stores_step.dependOn(&b.addRunArtifact(stores_tests).step);

    const mycelium_step = b.step("mycelium", "Build and test the mycelium module");
    mycelium_step.dependOn(&b.addRunArtifact(mycelium_tests).step);

    const mvm_step = b.step("mvm", "Build and test the mvm module");
    mvm_step.dependOn(&b.addRunArtifact(mvm_tests).step);

    const spore_step = b.step("spore", "Build and test the spore module");
    spore_step.dependOn(&b.addRunArtifact(spore_tests).step);

    const zigcelium_step = b.step("zigcelium", "Build and test the zigcelium module");
    zigcelium_step.dependOn(&b.addRunArtifact(zigcelium_tests).step);

    const wantfs_step = b.step("wantfs", "Build and test the wantfs module");
    wantfs_step.dependOn(&b.addRunArtifact(wantfs_tests).step);

    const wantignore_step = b.step("wantignore", "Build and test the wantignore module");
    wantignore_step.dependOn(&b.addRunArtifact(wantignore_tests).step);

    const pipeline_step = b.step("pipeline", "Build and test the pipeline module");
    pipeline_step.dependOn(&b.addRunArtifact(pipeline_tests).step);

    // `want` covers both the `sys` library module (src/root.zig), the `want`
    // module test (src/want/test.zig runs want-init.wasm on the wasm executor),
    // and the application's `cmd` root module (src/cmd/main.zig), since a test
    // executable only covers one module at a time. The pipeline module has its
    // own `pipeline` step.
    const want_step = b.step("want", "Build and test the sys, want, and cmd modules");
    want_step.dependOn(&b.addRunArtifact(mod_tests).step);
    want_step.dependOn(&b.addRunArtifact(want_tests).step);
    want_step.dependOn(&b.addRunArtifact(exe_tests).step);

    // Aggregate `test` step: runs every module's tests (and installs the
    // `want` executable). Each per-module step is independent, so they can run
    // in parallel just like before.
    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(b.getInstallStep());
    test_step.dependOn(stores_step);
    test_step.dependOn(mycelium_step);
    test_step.dependOn(mvm_step);
    test_step.dependOn(spore_step);
    test_step.dependOn(zigcelium_step);
    test_step.dependOn(wantfs_step);
    test_step.dependOn(wantignore_step);
    test_step.dependOn(pipeline_step);
    test_step.dependOn(want_step);

    // `check` is the step ZLS's build-on-save runs (`zig build check`). It
    // compiles every first-party module and executable but never installs
    // anything: each artifact below duplicates an installed or tested one and
    // is deliberately kept out of `b.installArtifact`, so the compiler stops
    // after semantic analysis instead of emitting a binary. This mirrors the
    // ZLS build-on-save guide and keeps the step fast.
    const check_step = b.step("check", "Check that the project compiles");

    // `cmd` is the installed entry point; check only that it compiles.
    const exe_check = b.addExecutable(.{
        .name = "want",
        .root_module = cmd_mod,
    });
    exe_check.step.dependOn(&embedded_bins.step);
    check_step.dependOn(&exe_check.step);

    // `want_ui` is the installed UI entry point; check that it compiles too.
    const ui_exe_check = b.addExecutable(.{
        .name = "want-ui",
        .root_module = want_ui_mod,
    });
    ui_exe_check.step.dependOn(&embedded_bins.step);
    check_step.dependOn(&ui_exe_check.step);

    // The executables do not compile `test` blocks, so duplicate every test
    // artifact to type-check those too. `addTest` with no matching
    // `addRunArtifact` only compiles; it never runs the tests.
    const check_tests = [_]*std.Build.Step.Compile{
        b.addTest(.{ .root_module = stores_tests.root_module }),
        b.addTest(.{ .root_module = mycelium_tests.root_module }),
        b.addTest(.{ .root_module = mvm_tests.root_module }),
        b.addTest(.{ .root_module = spore_tests.root_module }),
        b.addTest(.{ .root_module = zigcelium_tests.root_module }),
        b.addTest(.{ .root_module = wantfs_tests.root_module }),
        b.addTest(.{ .root_module = wantignore_tests.root_module }),
        b.addTest(.{ .root_module = pipeline_tests.root_module }),
        b.addTest(.{ .root_module = mod_tests.root_module }),
        b.addTest(.{ .root_module = want_tests.root_module }),
        b.addTest(.{ .root_module = exe_tests.root_module }),
    };
    for (check_tests) |check_test| {
        // Several tests `@embedFile` the generated shim/payload/want-init
        // binaries, so make sure `embedded_bins` has produced them first.
        check_test.step.dependOn(&embedded_bins.step);
        check_step.dependOn(&check_test.step);
    }

    // `binaries` builds the release `want` executable for linux amd64 (static
    // musl) and installs it as `want_amd64-linux`. The graph is rebuilt because
    // the C dependencies (raylib, lmdb, zwasm) and the modules that import them
    // are target-scoped and the whole build must use the release optimization;
    // error return tracing is off and the output is stripped, keeping the
    // release artifact small.
    const binaries_step = b.step("binaries", "Build the release want binary for linux amd64");
    const bin_exe = addLinuxWant(
        b,
        b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl }),
        .ReleaseFast,
        &embedded_bins.step,
        stdlib_json,
        want_stdlib_json,
    );
    const install_bin = b.addInstallFile(bin_exe.getEmittedBin(), "want_amd64-linux");
    binaries_step.dependOn(&install_bin.step);
}

/// addLinuxWant builds the `want` executable for `target` and returns it. It
/// mirrors the native module graph in `build`, but every module is
/// target-scoped and built with `optimize`, with error return tracing off (the
/// self-hosted backend cannot emit it for non-native architectures) and the
/// binary stripped. Only the modules reachable from `cmd` are created; the
/// wasm payloads/embedded binaries are shared with the native build via
/// `embedded_bins`.
fn addLinuxWant(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    embedded_bins: *std.Build.Step,
    stdlib_json: []const u8,
    want_stdlib_json: []const u8,
) *std.Build.Step.Compile {
    // Memory-platform raylib has no display/GL system dependencies, which is
    // what lets it cross-compile; it is the same config the container build
    // uses.
    const raylib_dep = b.dependency("raylib_zig", .{
        .target = target,
        .optimize = optimize,
        .platform = .memory,
        .config = "-std=c11 -I.",
    });
    const raylib_module = raylib_dep.module("raylib");
    const raylib_artifact = raylib_dep.artifact("raylib");
    const ordered_dep = b.dependency("ordered", .{});
    const ordered_module = ordered_dep.module("ordered");
    const zwasm_dep = b.dependency("zwasm", .{
        .target = target,
        .optimize = optimize,
    });
    const zwasm_module = zwasm_dep.module("zwasm");
    const lmdb_dep = b.dependency("lmdb", .{
        .target = target,
        .optimize = optimize,
    });
    const lmdb_module = lmdb_dep.module("lmdb");

    const stores_mod = b.createModule(.{
        .root_source_file = b.path("src/stores/stores.zig"),
        .target = target,
    });
    const mycelium_mod = b.createModule(.{
        .root_source_file = b.path("src/mycelium/mycelium.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
        },
    });
    const zigcelium_mod = b.createModule(.{
        .root_source_file = b.path("src/zigcelium/zigcelium.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
        },
    });
    const myccanon_mod = b.createModule(.{
        .root_source_file = b.path("src/myccanon/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
        },
    });
    zigcelium_mod.addImport("myccanon", myccanon_mod);
    const mvm_mod = b.createModule(.{
        .root_source_file = b.path("src/mvm/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
        },
    });
    const wantfs_mod = b.createModule(.{
        .root_source_file = b.path("src/wantfs/wantfs.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "ordered", .module = ordered_module },
            .{ .name = "lmdb", .module = lmdb_module },
        },
    });
    const wantignore_mod = b.createModule(.{
        .root_source_file = b.path("src/wantignore/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "wantfs", .module = wantfs_mod },
        },
    });
    const spore_stdlib_wf = b.addWriteFiles();
    const spore_stdlib_mod = b.createModule(.{
        .root_source_file = spore_stdlib_wf.add("spore_stdlib.zig", std.fmt.allocPrint(
            b.allocator,
            "pub const json = \\\\{s}\n;\n",
            .{stdlib_json},
        ) catch @panic("OOM")),
        .target = target,
    });
    const spore_mod = b.createModule(.{
        .root_source_file = b.path("src/spore/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "mvm", .module = mvm_mod },
            .{ .name = "spore_stdlib", .module = spore_stdlib_mod },
            .{ .name = "myccanon", .module = myccanon_mod },
        },
    });
    const want_stdlib_wf = b.addWriteFiles();
    const want_stdlib_mod = b.createModule(.{
        .root_source_file = want_stdlib_wf.add("want_stdlib.zig", std.fmt.allocPrint(
            b.allocator,
            "pub const json = \\\\{s}\n;\n",
            .{want_stdlib_json},
        ) catch @panic("OOM")),
        .target = target,
    });
    const git_mod = b.createModule(.{
        .root_source_file = b.path("src/git/git.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
        },
    });
    const sys_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .link_libc = true,
        .link_libcpp = false,
        .imports = &.{
            .{ .name = "ordered", .module = ordered_module },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "myccanon", .module = myccanon_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "mvm", .module = mvm_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "wantignore", .module = wantignore_mod },
            .{ .name = "spore", .module = spore_mod },
            .{ .name = "zwasm", .module = zwasm_module },
            .{ .name = "lmdb", .module = lmdb_module },
        },
        .error_tracing = false,
    });
    wantfs_mod.addImport("git", git_mod);
    sys_mod.addImport("git", git_mod);
    const want_mod = b.createModule(.{
        .root_source_file = b.path("src/want/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "myccanon", .module = myccanon_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "wantignore", .module = wantignore_mod },
            .{ .name = "spore", .module = spore_mod },
            .{ .name = "stdlib", .module = want_stdlib_mod },
        },
    });
    const pipeline_mod = b.createModule(.{
        .root_source_file = b.path("src/pipeline/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "wantignore", .module = wantignore_mod },
            .{ .name = "ordered", .module = ordered_module },
            .{ .name = "lmdb", .module = lmdb_module },
            .{ .name = "want", .module = want_mod },
        },
    });
    const ui_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/ui.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "want", .module = want_mod },
            .{ .name = "git", .module = git_mod },
            .{ .name = "raylib", .module = raylib_module },
            .{ .name = "ordered", .module = ordered_module },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "pipeline", .module = pipeline_mod },
        },
    });
    const cmd_mod = b.createModule(.{
        .root_source_file = b.path("src/cmd/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "ui", .module = ui_mod },
            .{ .name = "git", .module = git_mod },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "spore", .module = spore_mod },
            .{ .name = "want", .module = want_mod },
            .{ .name = "pipeline", .module = pipeline_mod },
        },
        .error_tracing = false,
        .strip = true,
    });
    const exe = b.addExecutable(.{
        .name = "want",
        .root_module = cmd_mod,
        .use_lld = false,
        .use_llvm = false,
    });
    exe.root_module.linkLibrary(raylib_artifact);
    exe.step.dependOn(embedded_bins);
    return exe;
}

const FileEntry = struct {
    path: []const u8,
    data: []const u8,
};

fn ltFileEntry(_: void, a: FileEntry, b: FileEntry) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn embedDirJSON(b: *std.Build, dirpath: []const u8) ![]const u8 {
    const ents = try embedDir(b, dirpath);
    var out = std.Io.Writer.Allocating.init(b.allocator);
    defer out.deinit();
    var w = &out.writer;
    try w.writeAll("{");
    for (ents, 0..) |entry, i| {
        if (i != 0) try w.writeByte(',');
        try std.json.Stringify.value(entry.path, .{}, w);
        try w.writeByte(':');
        try std.json.Stringify.value(entry.data, .{}, w);
    }
    try w.writeAll("}");
    return out.toOwnedSlice();
}

fn embedDir(b: *std.Build, dirpath: []const u8) ![]const FileEntry {
    const io = b.graph.io;
    const alloc = b.allocator;
    const dir = try b.root.openDir(io, dirpath, .{ .iterate = true });

    var list: std.ArrayList(FileEntry) = .empty;
    errdefer list.deinit(alloc);
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".sp")) continue;
        // The embedded JSON depends on these files' contents; register them so
        // the configure phase re-runs (and the embedded stdlib regenerates)
        // when a .sp file changes, without a manual cache wipe.
        b.dependOnFileContents(b.path(b.pathJoin(&.{ dirpath, entry.path })));
        const data = try dir.readFileAlloc(io, entry.path, b.allocator, .unlimited);
        const path = try b.allocator.dupe(u8, entry.path);
        try list.append(b.allocator, .{ .path = path, .data = data });
    }
    std.mem.sort(FileEntry, list.items, {}, ltFileEntry);
    return list.items;
}
