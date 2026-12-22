//! stdlib/os/linux is the Linux ABI package: the syscall numbers and ABI
//! constants a Linux program's ecalls carry (`linux.zig`), plus the Spore
//! bindings (`linux.sp`). The emulator that hosts a Linux program as a dnu
//! userspace program lives in the dnu package (`stdlib/os/dnu/linuxemu`); build it
//! from there or from the root build.

const std = @import("std");

pub fn build(b: *std.Build) void {
    _ = b.addModule("linux", .{
        .root_source_file = b.path("linux.zig"),
    });
}
