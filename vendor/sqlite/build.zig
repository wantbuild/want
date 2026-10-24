const std = @import("std");

/// Vendored zig-sqlite: https://github.com/vrischmann/zig-sqlite (MIT).
///
/// This build.zig is a wholesale rewrite for the Zig 0.17 Build API and the
/// session extension. It fetches the SQLite amalgamation from sqlite.org (the
/// hash is pinned in build.zig.zon) and compiles it with SQLITE_ENABLE_SESSION
/// and SQLITE_ENABLE_PREUPDATE_HOOK, which the session extension requires. The
/// `c` module comes from translate-c over c/zig-sqlite.h, which defines those
/// two macros before including sqlite3.h, so the whole session/changeset API is
/// visible to Zig.
///
/// The exported `sqlite` module re-exports the session bindings at
/// `sqlite.session`. Any session function not wrapped there is still reachable
/// through `sqlite.c.sqlite3session_*`.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const sqlite_dep = b.dependency("sqlite", .{
        .target = target,
        .optimize = optimize,
    });

    const c_flags = &.{
        "-std=c99",
        "-DSQLITE_ENABLE_SESSION",
        "-DSQLITE_ENABLE_PREUPDATE_HOOK",
    };

    const translate_c = b.addTranslateC(.{
        .root_source_file = b.path("c/zig-sqlite.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    translate_c.addIncludePath(b.path("c"));
    translate_c.addIncludePath(sqlite_dep.path("."));
    const c_mod = translate_c.createModule();
    c_mod.addIncludePath(b.path("c"));
    c_mod.addIncludePath(sqlite_dep.path("."));

    const build_options = b.addOptions();
    build_options.addOption(bool, "in_memory", true);
    build_options.addOption(?[]const u8, "dbfile", null);

    const sqlite_mod = b.addModule("sqlite", .{
        .root_source_file = b.path("sqlite.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_mod },
            .{ .name = "build_options", .module = build_options.createModule() },
        },
    });
    sqlite_mod.addIncludePath(b.path("c"));
    sqlite_mod.addIncludePath(sqlite_dep.path("."));
    sqlite_mod.addCSourceFile(.{
        .file = sqlite_dep.path("sqlite3.c"),
        .flags = c_flags,
    });
    sqlite_mod.addCSourceFile(.{
        .file = b.path("c/workaround.c"),
        .flags = c_flags,
    });

    const tests = b.addTest(.{ .root_module = sqlite_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run the vendored sqlite tests");
    test_step.dependOn(&run_tests.step);
}
