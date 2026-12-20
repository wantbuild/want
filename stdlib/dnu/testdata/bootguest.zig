//! bootguest is the minimal pure-dnu usermode root program used by the boot
//! benchmark: it does no syscalls beyond the entry/exit ABI, so its run time
//! is the dnu kernel boot plus the transition into ring 3.

const std = @import("std");
const user = @import("dnu/user");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn main(init: user.Init) !void {
    _ = init;
}

comptime {
    user.entrypointBoot(&main);
}
