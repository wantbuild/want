//! prog12 is the forwarded-ecall scenario. It makes an ordinary ecall, reads
//! the reply, and exits with a status that shows what it got back.
const std = @import("std");
const user = @import("user");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// rawEcall is a plain ecall: `a7` carries the operation and `a0` the argument.
fn rawEcall(op: u64, a0: u64) u64 {
    return asm volatile ("ecall"
        : [ret] "={x10}" (-> u64),
        : [op] "{x17}" (op),
          [a0] "{x10}" (a0),
        : .{ .memory = true });
}

fn main(init: user.Init) !void {
    _ = init;
    const result = rawEcall(0x10, 0x20);
    user.exit(if (result == 0x30) 0x5a else 0xbad);
}

comptime {
    _ = &user.initIO;
    user.entrypoint(&main);
}
