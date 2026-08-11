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

    // BEGIN outside dependencies
    const raylib_dep = b.dependency("raylib_zig", .{
        .target = target,
        .optimize = optimize,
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
    // END outside dependencies

    const stores_mod = b.addModule("stores", .{
        .root_source_file = b.path("src/stores.zig"),
    });
    const mycelium_mod = b.addModule("mycelium", .{
        .root_source_file = b.path("src/mycelium/mycelium.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
        },
    });
    const mvm_mod = b.addModule("mvm", .{
        .root_source_file = b.path("src/mvm/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
        },
    });
    const spore_mod = b.addModule("spore", .{
        .root_source_file = b.path("src/spore/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "mvm", .module = mvm_mod },
        },
    });

    const mod = b.addModule("want", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .link_libc = false,
        .link_libcpp = false,
        .imports = &.{
            .{ .name = "ordered", .module = ordered_module },
            .{ .name = "raylib", .module = raylib_module },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "mvm", .module = mvm_mod },
            .{ .name = "spore", .module = spore_mod },
            .{ .name = "zwasm", .module = zwasm_module },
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

    const wasm_payload_test_exe = b.addExecutable(.{
        .name = "want-wasm-payload-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/exec/wasm/payload_test_main.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .wasi,
            }),
            .optimize = optimize,
        }),
    });

    const embedded_bins = b.addUpdateSourceFiles();
    embedded_bins.addCopyFileToSource(shim_exe.getEmittedBin(), "src/embedded/want-shim");
    embedded_bins.addCopyFileToSource(payload_test_exe.getEmittedBin(), "src/embedded/want-payload-test");
    embedded_bins.addCopyFileToSource(wasm_payload_test_exe.getEmittedBin(), "src/embedded/want-wasm-payload-test.wasm");

    const exe = b.addExecutable(.{
        .name = "want",
        .root_module = b.createModule(.{
            // b.createModule defines a new module just like b.addModule but,
            // unlike b.addModule, it does not expose the module to consumers of
            // this package, which is why in this case we don't have to give it a name.
            .root_source_file = b.path("src/main.zig"),
            // Target and optimization levels must be explicitly wired in when
            // defining an executable or library (in the root module), and you
            // can also hardcode a specific target for an executable or library
            // definition if desireable (e.g. firmware for embedded devices).
            .target = target,
            .optimize = optimize,
            // List of modules available for import in source files part of the
            // root module.
            .imports = &.{
                .{ .name = "want", .module = mod },
                .{ .name = "raylib", .module = raylib_module },
                .{ .name = "ordered", .module = ordered_module },
                .{ .name = "stores", .module = stores_mod },
                .{ .name = "mycelium", .module = mycelium_mod },
                .{ .name = "mvm", .module = mvm_mod },
                .{ .name = "zwasm", .module = zwasm_module },
            },
        }),
    });
    exe.root_module.linkLibrary(raylib_artifact);
    exe.step.dependOn(&embedded_bins.step);

    // This declares intent for the executable to be installed into the
    // install prefix when running `zig build` (i.e. when executing the default
    // step). By default the install prefix is `zig-out/` but can be overridden
    // by passing `--prefix` or `-p`.
    b.installArtifact(exe);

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
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Creates an executable that will run `test` blocks from the provided module.
    // Here `mod` needs to define a target, which is why earlier we made sure to
    // set the releative field.
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    mod_tests.step.dependOn(&embedded_bins.step);

    const mycelium_tests = b.addTest(.{
        .root_module = mycelium_mod,
    });

    // A run step that will run the test executable.
    const run_mod_tests = b.addRunArtifact(mod_tests);

    // Creates an executable that will run `test` blocks from the executable's
    // root module. Note that test executables only test one module at a time,
    // hence why we have to create two separate ones.
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    exe_tests.step.dependOn(&embedded_bins.step);

    // A run step that will run the second test executable.
    const run_exe_tests = b.addRunArtifact(exe_tests);

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the two run steps do not depend on one another, this will
    // make the two of them run in parallel.
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(b.getInstallStep());
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&b.addRunArtifact(mycelium_tests).step);
}
