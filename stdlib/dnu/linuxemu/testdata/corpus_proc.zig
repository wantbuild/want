//! Process/descriptor corpus: pipe inheritance, fork, wait4, exit status, and
//! dup/dup3 descriptor plumbing.

const std = @import("std");
const linux = std.os.linux;
const AT_FDCWD: usize = @bitCast(@as(isize, -100));
const O_RDONLY: usize = 0;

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

pub fn main(init: std.process.Init.Minimal) void {
    // execve target: after replacing the image, report success through the
    // descriptor inherited across exec.
    {
        var it = init.args.iterate();
        _ = it.next();
        if (it.next()) |arg| {
            if (std.mem.eql(u8, arg, "execchild")) {
                const msg = "execok";
                const n = linux.syscall3(.write, 9, @intFromPtr(msg.ptr), msg.len);
                if (n != msg.len) _ = linux.syscall1(.exit_group, 98);
                _ = linux.syscall1(.exit_group, 77);
                while (true) {}
            }
        }
    }

    var pfd: [2]i32 = .{ 0, 0 };
    check(ok(linux.syscall2(.pipe2, @intFromPtr(&pfd), 0)), 1);
    const dupfd = linux.syscall1(.dup, @intCast(pfd[1]));
    check(ok(dupfd), 2);
    check(ok(linux.syscall3(.dup3, @intCast(pfd[1]), 21, 0)), 3);
    check(ok(linux.syscall1(.close, dupfd)), 4);

    const pid = linux.syscall0(.fork);
    check(ok(pid), 5);
    if (pid == 0) {
        // Child: close read end and duplicated write end, write to pipe, exit 42.
        _ = linux.syscall1(.close, @intCast(pfd[0]));
        _ = linux.syscall1(.close, 21);
        const msg = "child";
        _ = linux.syscall3(.write, @intCast(pfd[1]), @intFromPtr(msg.ptr), msg.len);
        _ = linux.syscall1(.exit_group, 42);
        while (true) {}
    }
    _ = linux.syscall1(.close, @intCast(pfd[1]));
    _ = linux.syscall1(.close, 21);
    var buf: [16]u8 = @splat(0);
    const n = linux.syscall3(.read, @intCast(pfd[0]), @intFromPtr(&buf), buf.len);
    check(n == 5 and std.mem.eql(u8, buf[0..5], "child"), 6);
    check(ok(linux.syscall1(.close, @intCast(pfd[0]))), 7);

    var status: i32 = 0;
    var rusage: [144]u8 = @splat(0xaa);
    const waited = linux.syscall4(.wait4, pid, @intFromPtr(&status), 0, @intFromPtr(&rusage));
    check(waited == pid, 8);
    check(((status >> 8) & 0xff) == 42, 9);
    // wait4 fills the rusage buffer; getMaxRss reads maxrss at offset 32.
    check(std.mem.readInt(u64, rusage[0..8], .little) == 0, 120);
    check(std.mem.readInt(u64, rusage[32..40], .little) <= 1 << 40, 121);

    // Fork COW: lazy mmap chunks and eager pages are private to each side.
    {
        const hint: usize = 0x6200_0000_0000;
        const mp = linux.syscall6(.mmap, hint, 0x50000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(mp), 20);
        const p: [*]u8 = @ptrFromInt(mp);
        var i: usize = 0;
        while (i < 0x50000) : (i += 0x1000) p[i] = @truncate(0x20 + (i >> 12));
        // A second mapping stays partly untouched (no materialized chunk).
        const mp2 = linux.syscall6(.mmap, hint + 0x100000, 0x3000, 3, 0x22, @bitCast(@as(isize, -1)), 0);
        check(ok(mp2), 21);
        const p2: [*]u8 = @ptrFromInt(mp2);
        p2[0] = 0x77;

        var go: [2]i32 = .{ 0, 0 };
        var done: [2]i32 = .{ 0, 0 };
        check(ok(linux.syscall2(.pipe2, @intFromPtr(&go), 0)), 22);
        check(ok(linux.syscall2(.pipe2, @intFromPtr(&done), 0)), 23);
        const pid2 = linux.syscall0(.fork);
        check(ok(pid2), 24);
        if (pid2 == 0) {
            _ = linux.syscall1(.close, @intCast(go[1]));
            _ = linux.syscall1(.close, @intCast(done[0]));
            var ch: [1]u8 = @splat(0);
            _ = linux.syscall3(.read, @intCast(go[0]), @intFromPtr(&ch), 1);
            // Child sees parent's pattern, then overwrites it.
            var k: usize = 0;
            while (k < 0x50000) : (k += 0x1000) {
                if (p[k] != @as(u8, @truncate(0x20 + (k >> 12)))) _ = linux.syscall1(.exit_group, 25);
                p[k] = @truncate(0x80 + (k >> 12));
            }
            if (p2[0] != 0x77) _ = linux.syscall1(.exit_group, 26);
            p2[0] = 0x88;
            const okb: [1]u8 = .{1};
            _ = linux.syscall3(.write, @intCast(done[1]), @intFromPtr(&okb), 1);
            _ = linux.syscall1(.exit_group, 0);
            while (true) {}
        }
        _ = linux.syscall1(.close, @intCast(go[0]));
        _ = linux.syscall1(.close, @intCast(done[1]));
        // Parent modifies one page before releasing the child.
        p[0] = 0x66;
        const gob: [1]u8 = .{1};
        check(linux.syscall3(.write, @intCast(go[1]), @intFromPtr(&gob), 1) == 1, 27);
        var db: [1]u8 = @splat(0);
        check(linux.syscall3(.read, @intCast(done[0]), @intFromPtr(&db), 1) == 1 and db[0] == 1, 28);
        _ = linux.syscall1(.close, @intCast(go[1]));
        _ = linux.syscall1(.close, @intCast(done[0]));
        var st: i32 = 0;
        check(linux.syscall4(.wait4, pid2, @intFromPtr(&st), 0, 0) == pid2, 29);
        check(((st >> 8) & 0xff) == 0, 30);
        // Parent's pages keep the parent's values.
        check(p[0] == 0x66, 31);
        i = 0x1000;
        while (i < 0x50000) : (i += 0x1000) check(p[i] == @as(u8, @truncate(0x20 + (i >> 12))), 32);
        check(p2[0] == 0x77, 33);
        check(ok(linux.syscall2(.munmap, mp, 0x50000)), 34);
        check(ok(linux.syscall2(.munmap, mp2, 0x3000)), 35);
    }

    // Sequential pipes are recycled after both ends close.
    {
        for (0..100) |_| {
            var pp: [2]i32 = .{ 0, 0 };
            check(ok(linux.syscall2(.pipe2, @intFromPtr(&pp), 0)), 96);
            check(ok(linux.syscall1(.close, @intCast(pp[0]))), 97);
            check(ok(linux.syscall1(.close, @intCast(pp[1]))), 98);
        }
    }

    // A forked child closing an inherited file descriptor must not close the
    // parent's descriptor sharing the same underlying file handle.
    {
        const app_path = "/app\x00";
        const fd = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(app_path), O_RDONLY, 0);
        check(ok(fd), 90);
        var b1: [1]u8 = @splat(0);
        check(linux.syscall3(.read, @as(u32, @intCast(fd)), @intFromPtr(&b1), 1) == 1, 91);
        const kp = linux.syscall0(.fork);
        check(ok(kp), 92);
        if (kp == 0) {
            _ = linux.syscall1(.close, @as(u32, @intCast(fd)));
            _ = linux.syscall1(.exit_group, 0);
            while (true) {}
        }
        var st0: i32 = 0;
        check(linux.syscall4(.wait4, kp, @intFromPtr(&st0), 0, 0) == kp, 93);
        var b2: [1]u8 = @splat(0);
        check(linux.syscall3(.read, @as(u32, @intCast(fd)), @intFromPtr(&b2), 1) == 1, 94);
        check(ok(linux.syscall1(.close, @as(u32, @intCast(fd)))), 95);
    }

    // Several children live at once and exit with distinct statuses.
    {
        var fan_pipe: [2]i32 = .{ 0, 0 };
        check(ok(linux.syscall2(.pipe2, @intFromPtr(&fan_pipe), 0)), 60);
        var kids: [4]usize = @splat(0);
        for (0..4) |i| {
            const kpid = linux.syscall0(.fork);
            check(ok(kpid), 61);
            if (kpid == 0) {
                _ = linux.syscall1(.close, @intCast(fan_pipe[0]));
                const b: [1]u8 = .{@intCast('a' + i)};
                _ = linux.syscall3(.write, @intCast(fan_pipe[1]), @intFromPtr(&b), 1);
                _ = linux.syscall1(.exit_group, 10 + i);
                while (true) {}
            }
            kids[i] = kpid;
        }
        _ = linux.syscall1(.close, @intCast(fan_pipe[1]));
        var fb: [4]u8 = @splat(0);
        var got: usize = 0;
        while (got < 4) {
            const fan_n = linux.syscall3(.read, @intCast(fan_pipe[0]), @intFromPtr(&fb[got]), 4 - got);
            check(ok(fan_n) and fan_n > 0, 62);
            got += fan_n;
        }
        _ = linux.syscall1(.close, @intCast(fan_pipe[0]));
        var seen: u8 = 0;
        for (fb) |b| {
            check(b >= 'a' and b < 'e', 63);
            seen |= @as(u8, 1) << @intCast(b - 'a');
        }
        check(seen == 0xf, 64);
        for (kids, 0..) |kpid, i| {
            var kst: i32 = 0;
            check(linux.syscall4(.wait4, kpid, @intFromPtr(&kst), 0, 0) == kpid, 65);
            check(((kst >> 8) & 0xff) == 10 + @as(i32, @intCast(i)), 66);
        }
    }

    // Non-thread vfork-style clone: stack == 0, parent parked until child exits.
    {
        var vp: [2]i32 = .{ 0, 0 };
        check(ok(linux.syscall2(.pipe2, @intFromPtr(&vp), 0)), 40);
        const cflags: usize = 0x100 | 0x4000 | 0x11; // CLONE_VM|CLONE_VFORK|SIGCHLD
        const r = linux.syscall5(.clone, cflags, 0, 0, 0, 0);
        if (r == 0) {
            const data = "vf";
            _ = linux.syscall3(.write, @intCast(vp[1]), @intFromPtr(data.ptr), data.len);
            _ = linux.syscall1(.exit_group, 42);
            while (true) {}
        }
        check(ok(r), 41);
        _ = linux.syscall1(.close, @intCast(vp[1]));
        var vb: [2]u8 = @splat(0);
        check(linux.syscall3(.read, @intCast(vp[0]), @intFromPtr(&vb), 2) == 2, 42);
        check(vb[0] == 'v' and vb[1] == 'f', 43);
        _ = linux.syscall1(.close, @intCast(vp[0]));
        var vst: i32 = 0;
        check(linux.syscall4(.wait4, r, @intFromPtr(&vst), 0, 0) == r, 44);
        check(((vst >> 8) & 0xff) == 42, 45);
    }

    // vfork-style clone followed by execve: parent resumes when the child
    // execs, the child's new image inherits fds and argv, and wait4 sees its
    // exit status.
    {
        var ep: [2]i32 = .{ 0, 0 };
        check(ok(linux.syscall2(.pipe2, @intFromPtr(&ep), 0)), 50);
        check(ok(linux.syscall2(.dup2, @intCast(ep[1]), 9)), 51);
        _ = linux.syscall1(.close, @intCast(ep[1]));
        // A separate descriptor marked FD_CLOEXEC must disappear across exec.
        var cpipe: [2]i32 = .{ 0, 0 };
        check(ok(linux.syscall2(.pipe2, @intFromPtr(&cpipe), 0)), 67);
        check(ok(linux.syscall2(.dup2, @intCast(cpipe[1]), 8)), 68);
        _ = linux.syscall1(.close, @intCast(cpipe[1]));
        check(ok(linux.syscall3(.fcntl, 8, 2, 1)), 69); // F_SETFD, FD_CLOEXEC
        const cflags: usize = 0x100 | 0x4000 | 0x11;
        const r = linux.syscall5(.clone, cflags, 0, 0, 0, 0);
        if (r == 0) {
            _ = linux.syscall1(.close, @intCast(ep[0]));
            var args: [41]?[*:0]const u8 = @splat(null);
            args[0] = "/app";
            args[1] = "execchild";
            var ai: usize = 2;
            while (ai < 40) : (ai += 1) args[ai] = "pad";
            var env = [_:null]?[*:0]const u8{"EXEC_TEST=1"};
            _ = linux.syscall3(.execve, @intFromPtr("/app\x00"), @intFromPtr(&args), @intFromPtr(&env));
            _ = linux.syscall1(.exit_group, 99);
            while (true) {}
        }
        check(ok(r), 52);
        _ = linux.syscall1(.close, 9);
        _ = linux.syscall1(.close, 8);
        // The child's cloexec end closed at exec, so this pipe reaches EOF even
        // before the child exits.
        var eof_buf: [1]u8 = @splat(0);
        check(linux.syscall3(.read, @intCast(cpipe[0]), @intFromPtr(&eof_buf), 1) == 0, 70);
        _ = linux.syscall1(.close, @intCast(cpipe[0]));
        var eb: [8]u8 = @splat(0);
        check(linux.syscall3(.read, @intCast(ep[0]), @intFromPtr(&eb), 6) == 6, 53);
        check(std.mem.eql(u8, eb[0..6], "execok"), 54);
        _ = linux.syscall1(.close, @intCast(ep[0]));
        var est: i32 = 0;
        check(linux.syscall4(.wait4, r, @intFromPtr(&est), 0, 0) == r, 55);
        check(((est >> 8) & 0xff) == 77, 56);
    }

    // A blocking pipe write must sleep rather than fail with EAGAIN once the
    // pipe buffer fills. The child writes more than 64 KiB before the parent
    // starts reading.
    {
        var bp: [2]i32 = .{ 0, 0 };
        check(ok(linux.syscall2(.pipe2, @intFromPtr(&bp), 0)), 122);
        const bpid = linux.syscall0(.fork);
        check(ok(bpid), 123);
        if (bpid == 0) {
            _ = linux.syscall1(.close, @intCast(bp[0]));
            var chunk: [4096]u8 = @splat('B');
            var sent: usize = 0;
            while (sent < 20 * 4096) {
                const wr = linux.syscall3(.write, @intCast(bp[1]), @intFromPtr(&chunk), chunk.len);
                if (wr != chunk.len) _ = linux.syscall1(.exit_group, 124);
                sent += wr;
            }
            _ = linux.syscall1(.close, @intCast(bp[1]));
            _ = linux.syscall1(.exit_group, 0);
            while (true) {}
        }
        _ = linux.syscall1(.close, @intCast(bp[1]));
        const ts = [2]i64{ 0, 50_000_000 };
        _ = linux.syscall2(.nanosleep, @intFromPtr(&ts), 0);
        var got: usize = 0;
        var rchunk: [4096]u8 = @splat(0);
        while (true) {
            const rd = linux.syscall3(.read, @intCast(bp[0]), @intFromPtr(&rchunk), rchunk.len);
            if (rd == 0) break;
            if (!ok(rd)) _ = linux.syscall1(.exit_group, 125);
            for (rchunk[0..rd]) |b| {
                if (b != 'B') _ = linux.syscall1(.exit_group, 126);
            }
            got += rd;
        }
        check(got == 20 * 4096, 127);
        _ = linux.syscall1(.close, @intCast(bp[0]));
        var bst: i32 = 0;
        check(linux.syscall4(.wait4, bpid, @intFromPtr(&bst), 0, 0) == bpid, 128);
        check(((bst >> 8) & 0xff) == 0, 129);
    }

    // Forked children must diverge from the parent's random stream so
    // concurrent processes do not choose the same temporary file names.
    {
        var rp: [2]i32 = .{ 0, 0 };
        check(ok(linux.syscall2(.pipe2, @intFromPtr(&rp), 0)), 130);
        var pseed: [8]u8 = @splat(0);
        check(linux.syscall3(.getrandom, @intFromPtr(&pseed), pseed.len, 0) == pseed.len, 131);
        const pid3 = linux.syscall0(.fork);
        check(ok(pid3), 132);
        if (pid3 == 0) {
            _ = linux.syscall1(.close, @intCast(rp[0]));
            var seed: [8]u8 = @splat(0);
            if (linux.syscall3(.getrandom, @intFromPtr(&seed), seed.len, 0) != seed.len) {
                _ = linux.syscall1(.exit_group, 133);
                while (true) {}
            }
            _ = linux.syscall3(.write, @intCast(rp[1]), @intFromPtr(&seed), seed.len);
            _ = linux.syscall1(.exit_group, 0);
            while (true) {}
        }
        _ = linux.syscall1(.close, @intCast(rp[1]));
        var cseed: [8]u8 = @splat(0);
        var got: usize = 0;
        while (got < cseed.len) {
            const rr = linux.syscall3(.read, @intCast(rp[0]), @intFromPtr(&cseed) + got, cseed.len - got);
            if (rr == 0 or !ok(rr)) break;
            got += rr;
        }
        check(got == cseed.len, 134);
        var pnext: [8]u8 = @splat(0);
        check(linux.syscall3(.getrandom, @intFromPtr(&pnext), pnext.len, 0) == pnext.len, 135);
        check(!std.mem.eql(u8, &cseed, &pnext), 136);
        _ = linux.syscall1(.close, @intCast(rp[0]));
        var rst: i32 = 0;
        check(linux.syscall4(.wait4, pid3, @intFromPtr(&rst), 0, 0) == pid3, 137);
    }

    const msg = "corpus proc ok\n";
    _ = linux.syscall3(.write, 1, @intFromPtr(msg.ptr), msg.len);
    _ = linux.syscall1(.exit_group, 0);
    unreachable;
}
