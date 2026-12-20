//! pipeguest is the guest half of the direct-KVM host<->userspace Pipe test.
//! It treats the mounted device exactly like any other `dev.Pipe`: no IRQ
//! capability, no host flag, only produce/consume over `init.io`.

const std = @import("std");
const user = @import("dnu/user");
const launch = @import("dnu/launch");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

const rounds: u32 = 6;
const xor_key: u64 = 0xa5a5_5a5a_1234_0000;

fn main(init: user.Init) !void {
    const boot = init.boot orelse user.exit(0x10);
    if (launch.findTag(boot, launch.TAG_CAP_IRQ) != null) user.exit(0x11);
    const pm = launch.findSource(boot, .dev_pipe) orelse user.exit(0x12);
    const region = (@as([*]u8, @ptrFromInt(pm.dst)))[0..@as(usize, pm.len) * 4096];
    const pipe = user.dev.Pipe.init(region, pm.source.dev_pipe.lanes.slice()) catch user.exit(0x13);
    if (pipe.lanes.len != 2) user.exit(0x14);
    const send = pipe.lane(0);
    const recv = pipe.lane(1);

    var i: u32 = 0;
    while (i < rounds) : (i += 1) {
        const req: u64 = 0x1000 + i;
        send.produce(init.io, std.mem.asBytes(&req)) catch user.exit(0x20);
        var reply: [8]u8 = undefined;
        const n = recv.consume(init.io, &reply) catch user.exit(0x21);
        if (n != 8) user.exit(0x22);
        const got = std.mem.readInt(u64, reply[0..8], .little);
        if (got != (req ^ xor_key)) user.exit(0x23);
    }
}

comptime {
    user.entrypointBoot(&main);
}
