const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{});

    const lmdb = b.addModule("lmdb", .{
        .root_source_file = b.path("src/lib.zig"),
        .link_libc = true,
    });

    const lmdb_dep = b.dependency("lmdb", .{});

    lmdb.addIncludePath(lmdb_dep.path("libraries/liblmdb"));
    lmdb.addCSourceFiles(.{
        .root = lmdb_dep.path("libraries/liblmdb"),
        .flags = &.{},
        .files = &.{ "mdb.c", "midl.c" },
    });

    const lmdb_c = b.addTranslateC(.{
        .root_source_file = lmdb_dep.path("libraries/liblmdb/lmdb.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    lmdb.addImport("c", lmdb_c.createModule());
}
