//! prog16 checks that `std.Io`'s random methods reach the entropy service the
//! first process seeded from the boot handoff. It draws once through
//! `randomSecure` and once through `random`, and exits with 0x99 when both
//! draws are non-zero and differ, so a wired-up service is distinguishable from
//! the failing fallback (zeros) and from a stuck one.

const std = @import("std");
const user = @import("dnu/user");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn main(init: user.Init) !void {
    var a: [64]u8 = undefined;
    std.Io.randomSecure(init.io, &a) catch user.exit(0x51);

    var b: [64]u8 = undefined;
    std.Io.random(init.io, &b);

    if (allZero(&a) or allZero(&b)) user.exit(0x52);
    if (std.mem.eql(u8, &a, &b)) user.exit(0x53);
    user.exit(0x99);
}

/// allZero reports whether every byte is zero, the fallback `std.Io.failing`
/// fills with.
fn allZero(buf: []const u8) bool {
    for (buf) |b| if (b != 0) return false;
    return true;
}

comptime {
    user.entrypoint(&main);
}
