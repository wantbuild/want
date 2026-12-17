//! Small Linux guest exercising the non-filesystem kernel surface the Zig
//! compiler relies on: descriptors and pipes, anonymous mmap/mremap/mprotect,
//! the PageAllocator slab pattern, clone/futex, rseq, and miscellaneous query
//! syscalls. Exits with a distinct non-zero code on the first failed check.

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

fn rawFutexWait(addr: *u32, expected: u32) usize {
    const op: linux.FUTEX_OP = .{ .cmd = .WAIT, .private = true };
    return linux.futex_4arg(addr, op, expected, null);
}

fn rawFutexWake(addr: *u32, count: u32) usize {
    const op: linux.FUTEX_OP = .{ .cmd = .WAKE, .private = true };
    return linux.futex_3arg(addr, op, count);
}

var start_word: u32 = 0;
var done_word: u32 = 0;

fn worker(arg: usize) callconv(.c) u8 {
    while (@atomicLoad(u32, &start_word, .acquire) == 0) {
        _ = rawFutexWait(&start_word, 0);
    }
    @atomicStore(u32, &done_word, @intCast(arg), .release);
    return 0;
}

const IoVec = extern struct {
    base: usize,
    len: usize,
};

pub fn main(init: std.process.Init.Minimal) void {
    // The launcher must not truncate long argument lists (Zig module flags
    // can easily exceed 64 entries). runCorpus passes 80 extra arguments.
    check(init.args.vector.len == 81, 200);

    // hello through writev, and a pipe round trip through writev/readv.
    {
        const hello = "corpus core\n";
        const iov = [_]IoVec{.{ .base = @intFromPtr(hello.ptr), .len = hello.len }};
        check(ok(linux.syscall3(.writev, 1, @intFromPtr(&iov), iov.len)), 1);
    }
    var pfd: [2]i32 = .{ 0, 0 };
    check(ok(linux.syscall2(.pipe2, @intFromPtr(&pfd), 0)), 2);
    {
        const a = "hel";
        const b = "lo!";
        const iov = [_]IoVec{
            .{ .base = @intFromPtr(a.ptr), .len = a.len },
            .{ .base = @intFromPtr(b.ptr), .len = b.len },
        };
        check(ok(linux.syscall3(.writev, @intCast(pfd[1]), @intFromPtr(&iov), iov.len)), 3);
        var out: [6]u8 = @splat(0);
        const riov = [_]IoVec{.{ .base = @intFromPtr(&out), .len = out.len }};
        check(linux.syscall3(.readv, @intCast(pfd[0]), @intFromPtr(&riov), 1) == out.len, 4);
        check(std.mem.eql(u8, &out, "hello!"), 5);
    }
    {
        const dupfd = linux.syscall1(.dup, @intCast(pfd[0]));
        check(ok(dupfd), 6);
        check(ok(linux.syscall1(.close, dupfd)), 7);
        const d3 = linux.syscall3(.dup3, @intCast(pfd[0]), 20, 0);
        check(ok(d3), 8);
        check(ok(linux.syscall1(.close, d3)), 9);
    }
    // poll/ppoll readiness, poll timeout zero, and ESPIPE from positional I/O
    // on a pipe (the Zig File.Writer fallback path).
    {
        var pp: [2]i32 = .{ 0, 0 };
        check(ok(linux.syscall2(.pipe2, @intFromPtr(&pp), 0)), 160);
        const msg = "x";
        check(linux.syscall3(.write, @intCast(pp[1]), @intFromPtr(msg.ptr), msg.len) == 1, 161);
        var pfds = [_]linux.pollfd{.{ .fd = pp[0], .events = linux.POLL.IN, .revents = 0 }};
        check(linux.syscall3(.poll, @intFromPtr(&pfds), 1, 0) == 1, 162);
        check((pfds[0].revents & linux.POLL.IN) != 0, 163);
        var ch: [1]u8 = @splat(0);
        check(linux.syscall3(.read, @intCast(pp[0]), @intFromPtr(&ch), 1) == 1, 164);
        pfds[0].revents = 0;
        check(linux.syscall3(.poll, @intFromPtr(&pfds), 1, 0) == 0, 165);
        var zero_ts = [_]i64{ 0, 0 };
        check(linux.syscall5(.ppoll, @intFromPtr(&pfds), 1, @intFromPtr(&zero_ts), 0, 0) == 0, 166);
        const iov = [_]IoVec{.{ .base = @intFromPtr(msg.ptr), .len = msg.len }};
        check(isErr(linux.syscall4(.pwritev, @intCast(pp[1]), @intFromPtr(&iov), 1, 0), linux.E.SPIPE), 167);
        check(ok(linux.syscall1(.close, @intCast(pp[0]))), 168);
        check(ok(linux.syscall1(.close, @intCast(pp[1]))), 169);
    }
    check(ok(linux.syscall2(.flock, @intCast(pfd[0]), 1)), 10);
    check(ok(linux.syscall2(.flock, @intCast(pfd[0]), 2)), 11);
    check(ok(linux.syscall1(.close, @intCast(pfd[0]))), 12);
    check(ok(linux.syscall1(.close, @intCast(pfd[1]))), 13);

    // brk(0) reports the image break and growing/shrinking it works.
    const brk0 = linux.syscall1(.brk, 0);
    check(brk0 != 0, 20);
    const grown = linux.syscall1(.brk, brk0 + 0x2000);
    check(grown >= brk0 + 0x2000, 21);
    const bp: *u8 = @ptrFromInt(brk0 + 0x1000);
    bp.* = 0x5a;
    check(bp.* == 0x5a, 22);
    check(linux.syscall1(.brk, brk0) == brk0, 23);

    // Anonymous mappings, the PageAllocator slab allocation pattern, and
    // mprotect/mremap/madvise/mlock/msync.
    {
        const hint: usize = 0x5000_0000_0000;
        const r = linux.syscall6(.mmap, hint, 0x1f000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(r) and r % 0x1000 == 0, 30);
        const p: [*]u8 = @ptrFromInt(r);
        p[0] = 0x33;
        p[0x1000] = 0x44;
        check(ok(linux.syscall2(.munmap, r + 0x10000, 0xf000)), 31);
        check(p[0] == 0x33 and p[0x1000] == 0x44, 32);
        check(ok(linux.syscall3(.msync, r, 0x10000, 0)), 33);
        check(ok(linux.syscall2(.mlock, r, 0x10000)), 34);
        check(ok(linux.syscall3(.madvise, r, 0x10000, 0)), 35);
        check(ok(linux.syscall3(.mprotect, r, 0x10000, 1)), 36);
        check(ok(linux.syscall2(.munmap, r, 0x10000)), 37);

        const map = linux.syscall6(.mmap, 0, 0x2000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(map), 38);
        const q: [*]u8 = @ptrFromInt(map);
        q[0] = 0x7a;
        q[0x1000] = 0x7b;
        const mv = linux.syscall5(.mremap, map, 0x2000, 0x4000, 1, 0);
        check(ok(mv), 39);
        const q2: [*]u8 = @ptrFromInt(mv);
        check(q2[0] == 0x7a and q2[0x1000] == 0x7b, 40);
        q2[0x3000] = 0x7c;
        check(ok(linux.syscall2(.munmap, mv, 0x4000)), 41);

        const dv = linux.syscall6(.mmap, 0, 0x2000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(dv), 42);
        const dp: [*]u8 = @ptrFromInt(dv);
        dp[0] = 0x5c;
        dp[0x1800] = 0x6d;
        check(ok(linux.syscall3(.madvise, dv, 0x2000, 4)), 43); // MADV_DONTNEED
        check(dp[0] == 0 and dp[0x1800] == 0, 44);
        check(ok(linux.syscall2(.munmap, dv, 0x2000)), 45);
    }

    // clone(CLONE_VM|...|CLONE_CHILD_CLEARTID), futex wait/wake, and the
    // kernel clearing child_tid on thread exit.
    {
        const stack = linux.syscall6(.mmap, 0, 64 * 1024, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(stack), 50);
        var tid_field: i32 = 0x5a5a5a5a;
        var ptid_field: i32 = 0;
        start_word = 0;
        done_word = 0;
        const flags: u32 = @intCast(linux.CLONE.VM | linux.CLONE.FS | linux.CLONE.FILES |
            linux.CLONE.SIGHAND | linux.CLONE.THREAD | linux.CLONE.SYSVSEM |
            linux.CLONE.SETTLS | linux.CLONE.PARENT_SETTID | linux.CLONE.CHILD_CLEARTID);
        const tid = linux.clone(
            worker,
            stack + 64 * 1024,
            flags,
            0x77,
            @ptrCast(&ptid_field),
            stack + 0x8000,
            @ptrCast(&tid_field),
        );
        check(ok(tid), 51);
        check(ptid_field != 0, 52);
        check(@atomicLoad(i32, &tid_field, .acquire) == 0x5a5a5a5a, 57);
        @atomicStore(u32, &start_word, 1, .release);
        _ = rawFutexWake(&start_word, 1);
        var spins: usize = 0;
        while (@atomicLoad(i32, &tid_field, .acquire) != 0 and spins < 1_000_000) : (spins += 1) {
            const cur: u32 = @intCast(@atomicLoad(i32, &tid_field, .acquire));
            const rc = rawFutexWait(@ptrCast(&tid_field), cur);
            if (rc == 0) break;
            if (!isErr(rc, linux.E.AGAIN)) break;
        }
        check(@atomicLoad(i32, &tid_field, .acquire) == 0, 53);
        check(@atomicLoad(u32, &done_word, .acquire) == 0x77, 54);
        check(ok(linux.syscall2(.munmap, stack, 64 * 1024)), 55);
    }

    // A timed futex wait reports ETIMEDOUT instead of blocking forever.
    {
        var fw: u32 = 0;
        var ts = [_]i64{ 0, 1_000_000 };
        const rc = linux.syscall6(.futex, @intFromPtr(&fw), 0x80, 0, @intFromPtr(&ts), 0, 0);
        check(isErr(rc, linux.E.TIMEDOUT), 56);
    }

    // rseq registration, ioctl ENOTTY, fcntl F_SETFD.
    {
        var rseq_area: [64]u8 = @splat(0);
        check(ok(linux.syscall4(.rseq, @intFromPtr(&rseq_area), 32, 0, 0x53053053)), 60);
        check(isErr(linux.syscall3(.ioctl, 1, 0x5413, 0), linux.E.NOTTY), 61);
        check(ok(linux.syscall3(.fcntl, 1, 2, 1)), 62);
    }

    // Query/identity/clock/entropy/signal syscalls used by the compiler runtime.
    {
        var uts: [390]u8 = @splat(0);
        check(ok(linux.syscall1(.uname, @intFromPtr(&uts))), 70);
        var si: [256]u8 = @splat(0);
        check(ok(linux.syscall1(.sysinfo, @intFromPtr(&si))), 71);
        var rnd: [16]u8 = @splat(0);
        check(linux.syscall3(.getrandom, @intFromPtr(&rnd), rnd.len, 0) == rnd.len, 72);
        check(linux.syscall0(.getpid) != 0, 73);
        check(linux.syscall0(.gettid) != 0, 74);
        _ = linux.syscall0(.getuid);
        _ = linux.syscall0(.geteuid);
        _ = linux.syscall0(.getgid);
        _ = linux.syscall0(.getegid);
        var mask: [128]u8 = @splat(0);
        check(linux.syscall3(.sched_getaffinity, 0, mask.len, @intFromPtr(&mask)) == 8, 75);
        check(ok(linux.syscall3(.sched_setaffinity, 0, mask.len, @intFromPtr(&mask))), 76);
        var rlim: [2]u64 = .{ 0, 0 };
        check(ok(linux.syscall4(.prlimit64, 0, 3, 0, @intFromPtr(&rlim))), 77);
        check(rlim[0] != 0, 78);
        var rlim_nofile: [2]u64 = .{ 0, 0 };
        check(ok(linux.syscall4(.prlimit64, 0, 7, 0, @intFromPtr(&rlim_nofile))), 170);
        check(rlim_nofile[0] != 0 and rlim_nofile[0] <= 1 << 20 and rlim_nofile[0] <= rlim_nofile[1], 171);
        var ts: [2]i64 = .{ 0, 0 };
        check(ok(linux.syscall2(.clock_gettime, 0, @intFromPtr(&ts))), 79);
        check(ok(linux.syscall2(.clock_getres, 0, @intFromPtr(&ts))), 80);
        var req: [2]i64 = .{ 0, 1 };
        check(ok(linux.syscall2(.nanosleep, @intFromPtr(&req), 0)), 81);
        check(ok(linux.syscall4(.clock_nanosleep, 0, 0, @intFromPtr(&req), 0)), 82);
        var sigmem: [64]u64 = @splat(0);
        check(ok(linux.syscall4(.rt_sigaction, 13, @intFromPtr(&sigmem), 0, 8)), 83);
        check(ok(linux.syscall4(.rt_sigprocmask, 0, @intFromPtr(&sigmem), 0, 8)), 84);
        check(ok(linux.syscall2(.sigaltstack, @intFromPtr(&sigmem), 0)), 85);
        check(ok(linux.syscall2(.set_robust_list, 0, 24)), 86);
        var clear_tid: u32 = 0;
        check(linux.syscall1(.set_tid_address, @intFromPtr(&clear_tid)) != 0, 87);
        var fs_base: usize = 0;
        check(ok(linux.syscall2(.arch_prctl, 0x1003, @intFromPtr(&fs_base))), 88);
        check(ok(linux.syscall2(.arch_prctl, 0x1002, fs_base)), 89);
        _ = linux.syscall0(.setsid);
        _ = linux.syscall1(.getsid, 0);
        _ = linux.syscall2(.setpgid, 0, 0);
        _ = linux.syscall1(.getpgid, 0);
    }

    // Virtual devices: /dev/zero and /dev/urandom.
    {
        const AT_FDCWD: usize = @bitCast(@as(isize, -100));
        const zero_path = "/dev/zero\x00";
        const zfd = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(zero_path), 0, 0);
        check(ok(zfd), 90);
        var zeros: [8]u8 = @splat(0xaa);
        check(linux.syscall3(.read, zfd, @intFromPtr(&zeros), zeros.len) == zeros.len, 91);
        for (zeros) |b| check(b == 0, 92);
        check(ok(linux.syscall1(.close, zfd)), 93);

        const rand_path = "/dev/urandom\x00";
        const rfd = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(rand_path), 0, 0);
        check(ok(rfd), 94);
        var rnd2: [8]u8 = @splat(0);
        check(linux.syscall3(.read, rfd, @intFromPtr(&rnd2), rnd2.len) == rnd2.len, 95);
        var nonzero = false;
        for (rnd2) |b| {
            if (b != 0) nonzero = true;
        }
        check(nonzero, 96);
        check(ok(linux.syscall1(.close, rfd)), 97);
    }

    // Lazy mmap materialization, forced mremap relocation, partial munmap,
    // and address reuse all preserve the guest's bytes.
    {
        const hint: usize = 0x6100_0000_0000;
        const mp = linux.syscall6(.mmap, hint, 0x30000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(mp), 100);
        const a: [*]u8 = @ptrFromInt(mp);
        var pi: usize = 0;
        while (pi < 0x30000) : (pi += 0x1000) a[pi] = @truncate(pi >> 12);
        // Fix a guard right after the mapping so mremap has to relocate.
        const guard = linux.syscall6(.mmap, hint + 0x30000, 0x10000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(guard), 101);
        const moved = linux.syscall5(.mremap, mp, 0x30000, 0x50000, 1, 0);
        check(ok(moved) and moved != mp, 102);
        const b: [*]u8 = @ptrFromInt(moved);
        pi = 0;
        while (pi < 0x30000) : (pi += 0x1000) check(b[pi] == @as(u8, @truncate(pi >> 12)), 103);
        // New tail pages start zeroed and become writable after faulting in.
        pi = 0x30000;
        while (pi < 0x50000) : (pi += 0x1000) check(b[pi] == 0, 104);
        b[0x40000] = 0x99;
        check(b[0x40000] == 0x99, 105);
        // Trim the prefix, preserve the rest, then trim the suffix and middle.
        check(ok(linux.syscall2(.munmap, moved, 0x10000)), 106);
        check(b[0x10000] == 0x10, 108);
        check(b[0x20000] == 0x20, 114);
        check(b[0x2f000] == 0x2f, 115);
        check(b[0x3f000] == 0, 117);
        check(b[0x40000] == 0x99, 116);
        check(ok(linux.syscall2(.munmap, moved + 0x40000, 0x10000)), 107);
        check(ok(linux.syscall2(.munmap, moved + 0x10000, 0x30000)), 109);
        check(ok(linux.syscall2(.munmap, guard, 0x10000)), 110);

        // Reuse the same hint repeatedly, forcing materialize/unmap cycles.
        var iter: usize = 0;
        while (iter < 16) : (iter += 1) {
            const r = linux.syscall6(.mmap, hint + 0x100000, 0xa000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
            check(r == hint + 0x100000, 111);
            const q: [*]u8 = @ptrFromInt(r);
            q[0] = @truncate(iter);
            q[0x9000] = @truncate(iter + 1);
            check(q[0] == @as(u8, @truncate(iter)) and q[0x9000] == @as(u8, @truncate(iter + 1)), 112);
            check(ok(linux.syscall2(.munmap, r, 0xa000)), 113);
        }
    }

    // Thread-style stack reservation: mmap PROT_NONE, then mprotect the
    // usable pages RW while leaving the guard page inaccessible.
    {
        const hint: usize = 0x6300_0000_0000;
        const r = linux.syscall6(.mmap, hint, 0x10000, 0, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(r), 120);
        const body = linux.syscall3(.mprotect, r + 0x1000, 0xf000, 3);
        check(ok(body), 121);
        const p: [*]u8 = @ptrFromInt(r + 0x1000);
        p[0] = 0x5c;
        p[0xe000] = 0x5e;
        check(p[0] == 0x5c and p[0xe000] == 0x5e, 122);
        check(ok(linux.syscall2(.munmap, r, 0x10000)), 123);
    }

    // Stale-PTE probe: after unmapping/moving a mapping, a later lazy mmap
    // must fault and take a fresh private run, not write through an old PTE
    // into a run that Pool has since reused for another mapping.
    {
        const h: usize = 0x6400_0000_0000;
        const a = linux.syscall6(.mmap, h, 0x4000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(a == h, 130);
        const ap2x: [*]u8 = @ptrFromInt(a);
        ap2x[0] = 0x11;
        check(ok(linux.syscall2(.munmap, a, 0x4000)), 131);
        // Reuse the freed run for B.
        const b = linux.syscall6(.mmap, h + 0x10000, 0x4000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(b), 132);
        const bp2: [*]u8 = @ptrFromInt(b);
        bp2[0] = 0x22;
        const a2 = linux.syscall6(.mmap, h, 0x4000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(a2 == h, 133);
        const ap2: [*]u8 = @ptrFromInt(a2);
        ap2[0] = 0x33;
        check(bp2[0] == 0x22, 134);
        check(ap2[0] == 0x33, 135);
        check(ok(linux.syscall2(.munmap, a2, 0x4000)), 136);
        check(ok(linux.syscall2(.munmap, b, 0x4000)), 137);

        // Same probe after a forced mremap relocation.
        const c = linux.syscall6(.mmap, h + 0x20000, 0x8000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(c), 138);
        const cp2x: [*]u8 = @ptrFromInt(c);
        cp2x[0] = 0x44;
        const g = linux.syscall6(.mmap, c + 0x8000, 0x4000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(g), 139);
        const mv2 = linux.syscall5(.mremap, c, 0x8000, 0x10000, 1, 0);
        check(ok(mv2) and mv2 != c, 140);
        const d = linux.syscall6(.mmap, h + 0x40000, 0x8000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(d), 141);
        const dp2: [*]u8 = @ptrFromInt(d);
        dp2[0] = 0x55;
        const c2 = linux.syscall6(.mmap, h + 0x20000, 0x8000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(c2 == h + 0x20000, 142);
        const cp2b: [*]u8 = @ptrFromInt(c2);
        cp2b[0] = 0x66;
        check(dp2[0] == 0x55, 143);
        check(cp2b[0] == 0x66, 144);
        check(ok(linux.syscall2(.munmap, c2, 0x8000)), 145);
        check(ok(linux.syscall2(.munmap, d, 0x8000)), 146);
        check(ok(linux.syscall2(.munmap, mv2, 0x10000)), 147);
        check(ok(linux.syscall2(.munmap, g, 0x4000)), 148);
    }

    _ = linux.syscall1(.exit_group, 0);
    unreachable;
}
