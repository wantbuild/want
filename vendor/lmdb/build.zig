const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{});

    const lmdb = b.addModule("lmdb", .{
        .root_source_file = b.path("src/lib.zig"),
        .link_libc = true,
    });

    // The C sources are vendored under `c/` rather than fetched from the
    // upstream GitHub tag archive: GitHub regenerates `archive/refs/tags/...`
    // tarballs, so both their content hash and their extracted layout can
    // change under us (the regenerated archive kept the `lmdb-LMDB_1.0.1/`
    // top-level directory, which broke `lmdb_dep.path("libraries/liblmdb")`).
    const c_dir = b.path("c");

    lmdb.addIncludePath(c_dir);
    lmdb.addCSourceFiles(.{
        .root = c_dir,
        .flags = &.{},
        .files = &.{ "mdb.c", "midl.c" },
    });

    const lmdb_c = b.addTranslateC(.{
        .root_source_file = b.path("c/lmdb.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    lmdb.addImport("c", lmdb_c.createModule());
}
