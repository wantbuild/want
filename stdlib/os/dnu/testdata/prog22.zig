//! prog22 is the ring ping-pong workload for the multicore scheduler
//! benchmark. Each of the N identities owns one outgoing one-slot queue to its
//! successor in the ring; a message travels from role 0 around through every
//! role and back for a fixed number of laps. The scenario places role i on
//! core i, so every hop crosses cores.

const std = @import("std");
const builtin = @import("builtin");
const user = @import("dnu/user");
const shared = @import("test_shared.zig").shared;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// ring_size must match the number of environments the benchmark creates and
/// its boot core count.
const ring_size: u32 = 8;

/// laps is how many times the message travels all the way around the ring. The
/// guest times only the ring traffic; on native KVM eight cores this is about
/// five seconds.
const laps: u32 = 65_000;

const msg_tag: u64 = 0x5049_4e47;
const fail_role: u8 = 0x31;
const fail_recv: u8 = 0x32;

/// Channel is a one-slot SPSC queue padded to its own cache line. The ring
/// turn-taking guarantees the sender never overwrites an unconsumed message.
const Channel = extern struct {
    head: u32 align(4) = 0,
    _pad0: u32 = 0,
    data: u64 align(8) = 0,
    _pad1: [48]u8 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(Channel) == 64);
    std.debug.assert(@sizeOf(RingQueues) <= 4096);
}

const RingQueues = extern struct {
    ch: [ring_size]Channel = @splat(.{}),
};

fn payload(sender: u32, lap: u32) u64 {
    return msg_tag ^ (@as(u64, sender) << 32) ^ lap;
}

fn clock() u64 {
    return switch (builtin.cpu.arch) {
        .riscv64 => asm volatile ("rdtime %[v]"
            : [v] "=r" (-> u64),
        ),
        .x86_64 => asm volatile (
            \\ rdtsc
            \\ shlq $32, %%rdx
            \\ orq %%rdx, %%rax
            : [v] "={rax}" (-> u64),
            :
            : .{ .rdx = true }),
        .aarch64 => asm volatile ("mrs %[v], cntvct_el0"
            : [v] "=r" (-> u64),
        ),
        else => @compileError("prog22: no clock for this architecture"),
    };
}

fn send(io: std.Io, ch: *Channel, seq: u32, msg: u64) void {
    const head = @atomicLoad(u32, &ch.head, .acquire);
    std.debug.assert(head == seq);
    @atomicStore(u64, &ch.data, msg, .monotonic);
    @atomicStore(u32, &ch.head, head +% 1, .release);
    std.Io.futexWake(io, u32, &ch.head, 1);
}

fn recv(io: std.Io, ch: *Channel, seq: u32) u64 {
    while (true) {
        const head = @atomicLoad(u32, &ch.head, .acquire);
        if (head != seq) {
            return @atomicLoad(u64, &ch.data, .monotonic);
        }
        std.Io.futexWaitUncancelable(io, u32, &ch.head, head);
    }
}

fn report(init: user.Init, start: u64, end: u64) !void {
    if (init.stderr) |stderr| {
        var w = stderr;
        try w.print("pingpong_ncore start={d} end={d} elapsed={d}\n", .{ start, end, end - start });
        try w.flush();
    }
}

fn main(init: user.Init) !void {
    const queues: *RingQueues = @ptrFromInt(shared);
    const role: u32 = @intCast(init.regs[10]);
    if (role >= ring_size) user.exit(fail_role);

    const prev: u32 = (role + ring_size - 1) % ring_size;
    const outgoing: *Channel = &queues.ch[role];
    const incoming: *Channel = &queues.ch[prev];

    var lap: u32 = 0;
    var start: u64 = 0;
    var end: u64 = 0;
    while (lap < laps) : (lap += 1) {
        if (role == 0) {
            if (lap == 0) start = clock();
            send(init.io, outgoing, lap, payload(role, lap));
            const got = recv(init.io, incoming, lap);
            if (got != payload(prev, lap)) user.exit(fail_recv);
            if (lap + 1 == laps) end = clock();
        } else {
            const got = recv(init.io, incoming, lap);
            if (got != payload(prev, lap)) user.exit(fail_recv);
            send(init.io, outgoing, lap, payload(role, lap));
        }
    }
    if (role == 0) try report(init, start, end);
    user.exit(0);
}

comptime {
    user.entrypoint(&main);
}
