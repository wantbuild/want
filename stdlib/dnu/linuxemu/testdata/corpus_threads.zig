//! Spawns several Linux threads through clone(CLONE_VM|...|CLONE_CHILD_CLEARTID)
//! and waits for each child_tid pointer to be cleared and woken via futex.
//! This exercises Linuxemu's multi-thread scheduling and thread-exit wake path.

const std = @import("std");
const linux = std.os.linux;

fn fail(code: u8) noreturn {
    _ = linux.syscall1(.exit_group, code);
    while (true) {}
}
fn check(cond: bool, code: u8) void {
    if (!cond) fail(code);
}
fn ok(r: usize) bool {
    return @as(isize, @bitCast(r)) >= 0;
}
fn isErr(r: usize, e: linux.E) bool {
    return @as(isize, @bitCast(r)) == -@as(isize, @intCast(@intFromEnum(e)));
}

const thread_count = 8;
var start_word: u32 = 0;
var done_count: u32 = 0;

const many_spinners = 24;
const many_faulters = 7;
const many_threads = many_spinners + many_faulters;
var many_start: u32 = 0;
var many_done: u32 = 0;
var many_stop: u32 = 0;
var seq_gate: u32 = 0;

const child_tid_sentinel: i32 = 0x5a5a5a5a;

const futex_wait: linux.FUTEX_OP = .{ .cmd = .WAIT, .private = true };
const futex_wake: linux.FUTEX_OP = .{ .cmd = .WAKE, .private = true };

fn waitWord(p: *u32, expected: u32) void {
    _ = linux.futex_4arg(p, futex_wait, expected, null);
}

fn waitZero(p: *i32) void {
    var spins: usize = 0;
    while (@atomicLoad(i32, p, .acquire) != 0 and spins < 2_000_000) : (spins += 1) {
        const cur: u32 = @intCast(@atomicLoad(i32, p, .acquire));
        const rc = linux.futex_4arg(p, futex_wait, cur, null);
        if (rc == 0) break;
        if (!isErr(rc, linux.E.AGAIN)) break;
    }
}

fn manySpinner(_: usize) callconv(.c) u8 {
    while (@atomicLoad(u32, &many_stop, .acquire) == 0) {
        waitWord(&many_stop, 0);
    }
    return 0;
}

fn manyFaulter(arg: usize) callconv(.c) u8 {
    while (@atomicLoad(u32, &many_start, .acquire) == 0) {
        waitWord(&many_start, 0);
    }
    // Touch fresh stack pages after the parent is already waiting, forcing
    // synchronous faults in a crowd of live guest threads.
    var scratch: [16 * 4096]u8 = undefined;
    const bytes: [*]volatile u8 = &scratch;
    var off: usize = 0;
    while (off < scratch.len) : (off += 4096) bytes[off] = @truncate(arg);
    _ = @atomicRmw(u32, &many_done, .Add, 1, .release);
    _ = linux.futex_3arg(&many_done, futex_wake, 1);
    return 0;
}

fn spinner(_: usize) callconv(.c) u8 {
    while (true) {
        _ = linux.syscall0(.sched_yield);
    }
}

fn worker(_: usize) callconv(.c) u8 {
    while (@atomicLoad(u32, &start_word, .acquire) == 0) waitWord(&start_word, 0);
    _ = @atomicRmw(u32, &done_count, .Add, 1, .release);
    return 0;
}

fn gateWorker(tag: usize) callconv(.c) u8 {
    const target: u32 = @intCast(tag + 1);
    while (@atomicLoad(u32, &seq_gate, .acquire) < target) {
        const cur = @atomicLoad(u32, &seq_gate, .acquire);
        waitWord(&seq_gate, cur);
    }
    return 0;
}

pub fn main() void {
    var stacks: [thread_count]usize = @splat(0);
    var tids: [thread_count]i32 = @splat(child_tid_sentinel);
    var ptids: [thread_count]i32 = @splat(0);
    start_word = 0;
    done_count = 0;

    const flags: u32 = @intCast(linux.CLONE.VM | linux.CLONE.FS | linux.CLONE.FILES |
        linux.CLONE.SIGHAND | linux.CLONE.THREAD | linux.CLONE.SYSVSEM |
        linux.CLONE.SETTLS | linux.CLONE.PARENT_SETTID | linux.CLONE.CHILD_CLEARTID);
    for (0..thread_count) |i| {
        const stack = linux.syscall6(.mmap, 0, 64 * 1024, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(stack), 10);
        stacks[i] = stack;
        const tid = linux.clone(
            worker,
            stack + 64 * 1024,
            flags,
            i,
            @ptrCast(&ptids[i]),
            stack + 0x8000,
            @ptrCast(&tids[i]),
        );
        check(ok(tid), 11);
        check(ptids[i] != 0, 12);
    }
    // CLONE_CHILD_CLEARTID must not touch child_tid until the child exits.
    for (0..thread_count) |i| {
        check(@atomicLoad(i32, &tids[i], .acquire) == child_tid_sentinel, 13);
    }

    @atomicStore(u32, &start_word, 1, .release);
    const wake: linux.FUTEX_OP = .{ .cmd = .WAKE, .private = true };
    _ = linux.futex_3arg(&start_word, wake, thread_count);

    for (0..thread_count) |i| {
        const wait: linux.FUTEX_OP = .{ .cmd = .WAIT, .private = true };
        var spins: usize = 0;
        while (@atomicLoad(i32, &tids[i], .acquire) != 0 and spins < 1_000_000) : (spins += 1) {
            const cur: u32 = @intCast(@atomicLoad(i32, &tids[i], .acquire));
            const rc = linux.futex_4arg(&tids[i], wait, cur, null);
            if (rc == 0) break;
            if (!isErr(rc, linux.E.AGAIN)) break;
        }
        check(@atomicLoad(i32, &tids[i], .acquire) == 0, 20);
    }
    check(@atomicLoad(u32, &done_count, .acquire) == thread_count, 21);

    for (stacks) |stack| check(ok(linux.syscall2(.munmap, stack, 64 * 1024)), 22);

    // Sequential threads beyond max_threads verify exited thread slots are
    // reused. They also check both child_tid flags: CLEARTID alone leaves the
    // pointer untouched until exit, while CHILD_SETTID writes the child tid.
    {
        const set_flags: u32 = @intCast(linux.CLONE.CHILD_SETTID);
        var iter: usize = 0;
        while (iter < 40) : (iter += 1) {
            var ctid: i32 = child_tid_sentinel;
            var ptid: i32 = 0;
            const stack = linux.syscall6(.mmap, 0, 64 * 1024, 3, 0x22, @bitCast(@as(isize, -1)), 0);
            check(ok(stack), 70);
            const tid = linux.clone(
                gateWorker,
                stack + 64 * 1024,
                flags,
                iter,
                @ptrCast(&ptid),
                stack + 0x8000,
                @ptrCast(&ctid),
            );
            check(ok(tid), 71);
            check(ptid != 0, 72);
            check(@atomicLoad(i32, &ctid, .acquire) == child_tid_sentinel, 73);
            @atomicStore(u32, &seq_gate, @intCast(iter + 1), .release);
            _ = linux.futex_3arg(&seq_gate, futex_wake, 1);
            waitZero(&ctid);
            check(@atomicLoad(i32, &ctid, .acquire) == 0, 74);
            check(ok(linux.syscall2(.munmap, stack, 64 * 1024)), 75);
        }
        var ctid: i32 = child_tid_sentinel;
        var ptid: i32 = 0;
        const stack = linux.syscall6(.mmap, 0, 64 * 1024, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(stack), 76);
        const tid = linux.clone(
            gateWorker,
            stack + 64 * 1024,
            flags | set_flags,
            40,
            @ptrCast(&ptid),
            stack + 0x8000,
            @ptrCast(&ctid),
        );
        check(ok(tid), 77);
        check(@atomicLoad(i32, &ctid, .acquire) == @as(i32, @intCast(tid)), 78);
        @atomicStore(u32, &seq_gate, 41, .release);
        _ = linux.futex_3arg(&seq_gate, futex_wake, 1);
        waitZero(&ctid);
        check(@atomicLoad(i32, &ctid, .acquire) == 0, 79);
        check(ok(linux.syscall2(.munmap, stack, 64 * 1024)), 80);
    }

    // exit_group must terminate sibling threads that are still running and
    // report the caller's status to the parent.
    {
        const pid = linux.syscall0(.fork);
        check(ok(pid), 30);
        if (pid == 0) {
            var cstacks: [3]usize = @splat(0);
            var ctids: [3]i32 = @splat(child_tid_sentinel);
            var cptids: [3]i32 = @splat(0);
            const cflags: u32 = @intCast(linux.CLONE.VM | linux.CLONE.FS | linux.CLONE.FILES |
                linux.CLONE.SIGHAND | linux.CLONE.THREAD | linux.CLONE.SYSVSEM |
                linux.CLONE.SETTLS | linux.CLONE.PARENT_SETTID | linux.CLONE.CHILD_CLEARTID);
            for (0..3) |i| {
                const stack = linux.syscall6(.mmap, 0, 64 * 1024, 3, 0x22, @bitCast(@as(isize, -1)), 0);
                if (!ok(stack)) _ = linux.syscall1(.exit_group, 31);
                cstacks[i] = stack;
                const tid = linux.clone(
                    spinner,
                    stack + 64 * 1024,
                    cflags,
                    i,
                    @ptrCast(&cptids[i]),
                    stack + 0x8000,
                    @ptrCast(&ctids[i]),
                );
                if (!ok(tid)) _ = linux.syscall1(.exit_group, 32);
            }
            var spins: usize = 0;
            while (spins < 100) : (spins += 1) _ = linux.syscall0(.sched_yield);
            _ = linux.syscall1(.exit_group, 63);
            while (true) {}
        }
        var st: i32 = 0;
        check(linux.syscall4(.wait4, pid, @intFromPtr(&st), 0, 0) == pid, 33);
        check(((st >> 8) & 0xff) == 63, 34);
    }

    // More live threads than the emulator's old fixed waitFor window: park
    // parked spinners first, then fault the remaining threads while the
    // emulator sleeps, and verify every fault is serviced.
    {
        const pid = linux.syscall0(.fork);
        check(ok(pid), 40);
        if (pid == 0) {
            many_start = 0;
            many_done = 0;
            many_stop = 0;
            var mstacks: [many_threads]usize = @splat(0);
            var mtids: [many_threads]i32 = @splat(child_tid_sentinel);
            var pmtids: [many_threads]i32 = @splat(0);
            const mflags: u32 = @intCast(linux.CLONE.VM | linux.CLONE.FS | linux.CLONE.FILES |
                linux.CLONE.SIGHAND | linux.CLONE.THREAD | linux.CLONE.SYSVSEM |
                linux.CLONE.SETTLS | linux.CLONE.PARENT_SETTID | linux.CLONE.CHILD_CLEARTID);
            for (0..many_threads) |i| {
                const stack = linux.syscall6(.mmap, 0, 64 * 1024, 3, 0x22, @bitCast(@as(isize, -1)), 0);
                if (!ok(stack)) _ = linux.syscall1(.exit_group, 41);
                mstacks[i] = stack;
                const tid = if (i < many_spinners)
                    linux.clone(manySpinner, stack + 64 * 1024, mflags, i, @ptrCast(&pmtids[i]), stack + 0x8000, @ptrCast(&mtids[i]))
                else
                    linux.clone(manyFaulter, stack + 64 * 1024, mflags, i, @ptrCast(&pmtids[i]), stack + 0x8000, @ptrCast(&mtids[i]));
                if (!ok(tid)) _ = linux.syscall1(.exit_group, 42);
            }
            @atomicStore(u32, &many_start, 1, .release);
            _ = linux.futex_3arg(&many_start, futex_wake, many_faulters);
            var spins: usize = 0;
            while (@atomicLoad(u32, &many_done, .acquire) < many_faulters and spins < 2_000_000) : (spins += 1) {
                const cur = @atomicLoad(u32, &many_done, .acquire);
                const rc = linux.futex_4arg(&many_done, futex_wait, cur, null);
                if (rc != 0 and !isErr(rc, linux.E.AGAIN)) break;
            }
            if (@atomicLoad(u32, &many_done, .acquire) != many_faulters) _ = linux.syscall1(.exit_group, 43);
            @atomicStore(u32, &many_stop, 1, .release);
            _ = linux.futex_3arg(&many_stop, futex_wake, many_spinners);
            for (0..many_threads) |i| waitZero(&mtids[i]);
            for (mstacks) |stack| _ = linux.syscall2(.munmap, stack, 64 * 1024);
            _ = linux.syscall1(.exit_group, 0);
            while (true) {}
        }
        var st: i32 = 0;
        check(linux.syscall4(.wait4, pid, @intFromPtr(&st), 0, 0) == pid, 44);
        check(((st >> 8) & 0xff) == 0, 45);
    }

    const msg = "corpus threads ok\n";
    _ = linux.syscall3(.write, 1, @intFromPtr(msg.ptr), msg.len);
    _ = linux.syscall1(.exit_group, 0);
    unreachable;
}
