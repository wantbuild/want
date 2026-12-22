//! prog21 is the ping-pong workload for the scheduler benchmark. Role 0 sends
//! a ping on one shared-memory queue and waits for a pong on the other; role 1
//! receives each ping and sends back the matching pong. The two identities
//! alternate for a fixed number of round trips, then exit so PID 1 can wait
//! for both and finish the run.

const std = @import("std");
const builtin = @import("builtin");
const user = @import("dnu/user");
const shared = @import("test_shared.zig").shared;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// rounds is the number of ping/pong exchanges. The guest times from its first
/// send to its last receive; on native KVM this is about five seconds.
const rounds: u32 = 1_500_000;

const ping_msg: u64 = 0x5049_4e47;
const pong_msg: u64 = 0x504f_4e47;
const fail_role: u8 = 0x21;
const fail_ping: u8 = 0x22;
const fail_pong: u8 = 0x23;

/// Channel is a one-slot SPSC queue with a monotonically increasing sequence
/// in `head`. The turn-taking protocol guarantees the sender never overwrites
/// an unconsumed message.
const Channel = extern struct {
    head: u32 align(4) = 0,
    _pad: u32 = 0,
    data: u64 align(8) = 0,
};

/// Queues lives at the shared page mapped into every environment. Each
/// direction gets its own cache line so the two ends do not bounce each
/// other's sequence word.
const Queues = extern struct {
    to_one: Channel align(64) = .{},
    to_zero: Channel align(64) = .{},
};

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
        else => @compileError("prog21: no clock for this architecture"),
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
        try w.print("pingpong_1core start={d} end={d} elapsed={d}\n", .{ start, end, end - start });
        try w.flush();
    }
}

fn main(init: user.Init) !void {
    const queues: *Queues = @ptrFromInt(shared);
    const role = init.regs[10];
    if (role == 0) {
        var i: u32 = 0;
        var start: u64 = 0;
        var end: u64 = 0;
        while (i < rounds) : (i += 1) {
            if (i == 0) start = clock();
            send(init.io, &queues.to_one, i, ping_msg ^ i);
            const got = recv(init.io, &queues.to_zero, i);
            if (got != (pong_msg ^ i)) user.exit(fail_pong);
            if (i + 1 == rounds) end = clock();
        }
        try report(init, start, end);
        user.exit(0);
    } else if (role == 1) {
        var i: u32 = 0;
        while (i < rounds) : (i += 1) {
            const got = recv(init.io, &queues.to_one, i);
            if (got != (ping_msg ^ i)) user.exit(fail_ping);
            send(init.io, &queues.to_zero, i, pong_msg ^ i);
        }
        user.exit(0);
    } else {
        user.exit(fail_role);
    }
}

comptime {
    user.entrypoint(&main);
}
