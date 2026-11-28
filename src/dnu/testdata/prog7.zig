//! prog7 writes to its stderr. The host controls the role by setting a0:
//!   0 - print a formatted line through `Init.stderr`;
//!   1 - log through `io.lockStderr`, the path std's logging uses;
//!   2 - take the stderr lock twice, as a panic logging from inside a log
//!       would, since the lock is recursive.

const std = @import("std");
const user = @import("user");
const console_pipe = @import("test_shared.zig").console_pipe;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn main(init: user.Init) !void {
    const role = init.regs[10];
    switch (role) {
        0 => {
            var stderr = init.stderr orelse user.exit(0xee);
            try stderr.print("hello {d}\n", .{7});
            try stderr.flush();
            user.exit(0);
        },
        1 => {
            // The same lock std's logging takes before it formats a line.
            var buf: [256]u8 = undefined;
            var locked = try init.io.lockStderr(&buf, .no_color);
            const w = locked.terminal().writer;
            try w.print("locked {s}\n", .{"line"});
            std.Io.unlockStderr(init.io);
            user.exit(0);
        },
        else => {
            // The lock is recursive, so whoever holds it can log again: that is
            // what lets a panic handler write while the interrupted code is
            // mid-line.
            var buf: [64]u8 = undefined;
            var outer = try init.io.lockStderr(&buf, .no_color);
            _ = &outer;
            var inner = try init.io.lockStderr(&buf, .no_color);
            try inner.terminal().writer.print("nested\n", .{});
            std.Io.unlockStderr(init.io);
            std.Io.unlockStderr(init.io);
            user.exit(0);
        },
    }
}

comptime {
    user.entrypoint(&main, .{
        .console_queue = @as([*]const u8, @ptrFromInt(console_pipe))[0..@import("svc").bytestream.pipe_config.size()],
    });
}
