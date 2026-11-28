//! prog6 moves a buffer through the socket service. The buffer comes from the
//! program's own heap, so its pages are real memory; it is granted with a
//! capability and only the token crosses the pipe.
//!
//! The host controls the role by setting a0:
//!   0 - send four bytes and exit with how many went out;
//!   1 - receive four bytes and exit with the first one;
//!   2 - send to a handle that was never opened, and exit with a marker for
//!       the refusal.

const std = @import("std");
const user = @import("user");
const svc = @import("svc");
const shared = @import("test_shared.zig");
const socket_pipe = shared.socket_pipe;
const caps_pipe = shared.cap_pipe;
const mem_pipe = shared.mem_pipe;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

fn main(init: user.Init) !void {
    const role = init.regs[10];
    const client = init.socket orelse user.exit(0xbad);
    // The harness opens this connection before the guest starts.
    const handle: u64 = 1;

    const buf = try init.alloc.alloc(u8, user.page_size);
    switch (role) {
        0 => {
            @memcpy(buf[0..4], "ping");
            const sent = client.send(init.io, handle, buf[0..4]) catch |err| switch (err) {
                error.CapRejected => user.exit(0xc1),
                error.NoHandle => user.exit(0xc2),
                error.TooLarge => user.exit(0xc3),
                error.OutOfBounds => user.exit(0xc4),
                error.UnknownOp => user.exit(0xc5),
                error.SendFailed => user.exit(0xc6),
                else => user.exit(0xcf),
            };
            user.exit(sent);
        },
        1 => {
            const got = client.recv(init.io, handle, buf[0..4]) catch |err| switch (err) {
                error.CapRejected => user.exit(0xd1),
                error.NoHandle => user.exit(0xd2),
                else => user.exit(0xdf),
            };
            if (got != 4) user.exit(0xee);
            user.exit(buf[0]);
        },
        2 => {
            @memcpy(buf[0..4], "ping");
            _ = client.send(init.io, 99, buf[0..4]) catch |err| switch (err) {
                error.NoHandle => user.exit(0x99),
                else => user.exit(0x98),
            };
            user.exit(0xee);
        },
        else => user.exit(0xef),
    }
}

comptime {
    // The heap needs the two capability/DynMem queues; the socket client needs
    // the same capability client to grant buffers through.
    user.entrypoint(&main, .{
        .caps_queue = @as([*]const u8, @ptrFromInt(caps_pipe))[0..svc.caps.Client.pipe_config.size()],
        .mem_queue = @as([*]const u8, @ptrFromInt(mem_pipe))[0..svc.mem.Client.pipe_config.size()],
        .socket_queue = @as([*]const u8, @ptrFromInt(socket_pipe))[0..svc.socket.Client.pipe_config.size()],
        .alloc_base = 0x4_0000_0000,
    });
}
