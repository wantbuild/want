//! Filesystem syscall corpus for linuxemu: open/create/read/write/preadv/
//! pwritev/seeking/truncation/stat/rename/link/symlink/directory operations,
//! copy_file_range, and file-backed mmap.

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
fn err(r: usize, e: linux.E) bool {
    return @as(isize, @bitCast(r)) == -@as(isize, @intCast(@intFromEnum(e)));
}

const AT_FDCWD: usize = @bitCast(@as(isize, -100));
const SYS = linux.SYS;

const O_RDONLY: usize = 0;
const O_WRONLY: usize = 1;
const O_RDWR: usize = 2;
const O_CREAT: usize = 0o100;
const O_TRUNC: usize = 0o1000;
const O_DIRECTORY: usize = 0o200000;
const AT_REMOVEDIR: usize = 0x200;
const AT_EMPTY_PATH: usize = 0x1000;

const IoVec = extern struct { base: usize, len: usize };

fn writeAll(fd: i64, s: []const u8) bool {
    var off: usize = 0;
    while (off < s.len) {
        const n = linux.syscall3(.write, @intCast(fd), @intFromPtr(s.ptr + off), s.len - off);
        if (!ok(n) or n == 0) return false;
        off += n;
    }
    return true;
}

fn readAt(fd: i64, off: u64, buf: []u8) usize {
    return linux.syscall4(.pread64, @intCast(fd), @intFromPtr(buf.ptr), buf.len, off);
}

pub fn main() void {
    const mkdir_path = "/work\x00";
    check(ok(linux.syscall3(.mkdirat, AT_FDCWD, @intFromPtr(mkdir_path), 0o755)), 1);

    // openat + pwritev/write + preadv/read + lseek + fstat + ftruncate.
    const f_path = "/work/f.txt\x00";
    const fd_f = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(f_path), O_RDWR | O_CREAT | O_TRUNC, 0o644);
    check(ok(fd_f), 2);
    {
        const a = "abc";
        const b = "def";
        const iov = [_]IoVec{
            .{ .base = @intFromPtr(a.ptr), .len = a.len },
            .{ .base = @intFromPtr(b.ptr), .len = b.len },
        };
        check(linux.syscall4(.pwritev, fd_f, @intFromPtr(&iov), iov.len, 0) == 6, 3);
        check(ok(linux.syscall3(.lseek, fd_f, 0, 0)), 4);
        var out: [6]u8 = @splat(0);
        const riov = [_]IoVec{.{ .base = @intFromPtr(&out), .len = out.len }};
        check(linux.syscall4(.preadv, fd_f, @intFromPtr(&riov), 1, 0) == 6, 5);
        check(std.mem.eql(u8, &out, "abcdef"), 6);
        check(readAt(@intCast(fd_f), 2, out[0..4]) == 4, 7);
        check(std.mem.eql(u8, out[0..4], "cdef"), 8);
        check(ok(linux.syscall1(.fsync, fd_f)), 9);
        check(ok(linux.syscall1(.fdatasync, fd_f)), 10);
    }
    var st: [256]u8 = @splat(0);
    check(ok(linux.syscall2(.fstat, fd_f, @intFromPtr(&st))), 11);
    check(std.mem.readInt(u64, st[48..56], .little) == 6, 12);
    check(ok(linux.syscall4(.newfstatat, AT_FDCWD, @intFromPtr(f_path), @intFromPtr(&st), 0)), 13);
    check(ok(linux.syscall4(.newfstatat, fd_f, @intFromPtr("\x00"), @intFromPtr(&st), AT_EMPTY_PATH)), 14);
    var sx: [256]u8 = @splat(0);
    check(ok(linux.syscall5(.statx, fd_f, @intFromPtr("\x00"), AT_EMPTY_PATH, 0x7ff, @intFromPtr(&sx))), 15);
    check(ok(linux.syscall2(.fchmod, fd_f, 0o600)), 16);
    check(ok(linux.syscall2(.ftruncate, fd_f, 3)), 17);
    check(ok(linux.syscall2(.fstat, fd_f, @intFromPtr(&st))), 18);
    check(std.mem.readInt(u64, st[48..56], .little) == 3, 19);

    // copy_file_range with explicit offsets.
    const g_path = "/work/g.txt\x00";
    const fd_g = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(g_path), O_RDWR | O_CREAT | O_TRUNC, 0o644);
    check(ok(fd_g), 20);
    {
        var in_off: u64 = 0;
        var out_off: u64 = 0;
        const copied = linux.syscall6(.copy_file_range, fd_f, @intFromPtr(&in_off), fd_g, @intFromPtr(&out_off), 3, 0);
        check(copied == 3, 21);
        check(in_off == 3 and out_off == 3, 22);
        var buf: [8]u8 = @splat(0);
        check(readAt(@intCast(fd_g), 0, buf[0..3]) == 3, 23);
        check(std.mem.eql(u8, buf[0..3], "abc"), 24);
    }
    check(ok(linux.syscall1(.close, fd_g)), 25);
    check(ok(linux.syscall1(.close, fd_f)), 26);

    // O_APPEND writes to the end across separate opens of the same file.
    {
        const a_path = "/work/append.txt\x00";
        const fd0 = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(a_path), O_WRONLY | O_CREAT | O_TRUNC, 0o644);
        check(ok(fd0), 90);
        check(writeAll(@intCast(fd0), "aa"), 91);
        check(ok(linux.syscall1(.close, fd0)), 92);
        const fd1 = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(a_path), O_WRONLY | 0o2000, 0);
        check(ok(fd1), 93);
        check(writeAll(@intCast(fd1), "bb"), 94);
        check(ok(linux.syscall1(.close, fd1)), 95);
        const fd2 = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(a_path), O_WRONLY | 0o2000, 0);
        check(ok(fd2), 96);
        check(writeAll(@intCast(fd2), "cc"), 97);
        check(ok(linux.syscall1(.close, fd2)), 98);
        const fd3 = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(a_path), O_RDONLY, 0);
        check(ok(fd3), 99);
        var abuf: [8]u8 = @splat(0);
        const rn = linux.syscall3(.read, @intCast(fd3), @intFromPtr(&abuf), abuf.len);
        check(rn == 6, 100);
        check(std.mem.eql(u8, abuf[0..6], "aabbcc"), 101);
        check(ok(linux.syscall1(.close, fd3)), 102);
    }

    // Rename an open file and keep using its descriptor: ftruncate must
    // follow the inode, not the old path.
    {
        const old_path = "/work/renopen.txt\x00";
        const new_path = "/work/renmoved.txt\x00";
        const fd = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(old_path), O_RDWR | O_CREAT | O_TRUNC, 0o644);
        check(ok(fd), 111);
        check(writeAll(@intCast(fd), "abcdef"), 112);
        check(ok(linux.syscall2(.rename, @intFromPtr(old_path), @intFromPtr(new_path))), 113);
        check(ok(linux.syscall2(.ftruncate, fd, 2)), 114);
        check(ok(linux.syscall1(.close, fd)), 115);
        const fd2 = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(new_path), O_RDONLY, 0);
        check(ok(fd2), 116);
        var rb: [4]u8 = @splat(0);
        const rn = linux.syscall3(.read, @intCast(fd2), @intFromPtr(&rb), rb.len);
        check(rn == 2 and std.mem.eql(u8, rb[0..2], "ab"), 117);
        check(ok(linux.syscall1(.close, fd2)), 118);
        check(ok(linux.syscall3(.unlinkat, AT_FDCWD, @intFromPtr(new_path), 0)), 119);
    }

    // File-backed mmap (the Zig File.MemoryMap/private mapping pattern).
    {
        const fd = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(f_path), O_RDONLY, 0);
        check(ok(fd), 30);
        const raw_len: usize = 4096;
        const r = linux.syscall6(.mmap, 0, raw_len, 1, 0x2 | 0x4000, fd, 0);
        check(ok(r), 31);
        const p: [*]const u8 = @ptrFromInt(r);
        check(std.mem.eql(u8, p[0..3], "abc"), 32);
        check(ok(linux.syscall1(.close, fd)), 33);
        check(std.mem.eql(u8, p[0..3], "abc"), 34);
        check(ok(linux.syscall2(.munmap, r, raw_len)), 35);
    }

    // Path operations: rename/renameat/renameat2, linkat, symlinkat/readlinkat,
    // access/faccessat, getdents64, getcwd/chdir, unlinkat/rmdir.
    const r_path = "/work/r.txt\x00";
    const r2_path = "/work/r2.txt\x00";
    const r3_path = "/work/r3.txt\x00";
    const fd_r = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(r_path), O_RDWR | O_CREAT | O_TRUNC, 0o644);
    check(ok(fd_r), 40);
    check(writeAll(@intCast(fd_r), "rename"), 41);
    check(ok(linux.syscall1(.close, fd_r)), 42);
    check(ok(linux.syscall2(.rename, @intFromPtr(r_path), @intFromPtr(r2_path))), 43);
    check(ok(linux.syscall4(.renameat, AT_FDCWD, @intFromPtr(r2_path), AT_FDCWD, @intFromPtr(r3_path))), 44);
    check(ok(linux.syscall5(.renameat2, AT_FDCWD, @intFromPtr(r3_path), AT_FDCWD, @intFromPtr(r2_path), 0)), 45);
    const link_path = "/work/link.txt\x00";
    check(ok(linux.syscall5(.linkat, AT_FDCWD, @intFromPtr(r2_path), AT_FDCWD, @intFromPtr(link_path), 0)), 46);
    const sym_path = "/work/sym.txt\x00";
    const sym_target = "r2.txt\x00";
    check(ok(linux.syscall3(.symlinkat, @intFromPtr(sym_target), AT_FDCWD, @intFromPtr(sym_path))), 47);
    var link_buf: [64]u8 = @splat(0);
    const ln = linux.syscall4(.readlinkat, AT_FDCWD, @intFromPtr(sym_path), @intFromPtr(&link_buf), link_buf.len);
    check(ln == sym_target.len - 1 and std.mem.eql(u8, link_buf[0..ln], sym_target[0 .. sym_target.len - 1]), 48);
    // readlink on a regular file or directory must fail with EINVAL rather
    // than returning its contents (which breaks path canonicalization).
    check(err(linux.syscall4(.readlinkat, AT_FDCWD, @intFromPtr(r2_path), @intFromPtr(&link_buf), link_buf.len), linux.E.INVAL), 120);
    check(err(linux.syscall4(.readlinkat, AT_FDCWD, @intFromPtr("/work\x00"), @intFromPtr(&link_buf), link_buf.len), linux.E.INVAL), 121);
    check(err(linux.syscall4(.readlinkat, AT_FDCWD, @intFromPtr("/work/missing-link\x00"), @intFromPtr(&link_buf), link_buf.len), linux.E.NOENT), 122);
    check(ok(linux.syscall2(.access, @intFromPtr(r2_path), 0)), 49);
    check(ok(linux.syscall4(.faccessat, AT_FDCWD, @intFromPtr(r2_path), 0, 0)), 50);
    check(ok(linux.syscall4(.fchmodat, AT_FDCWD, @intFromPtr(r2_path), 0o640, 0)), 51);
    check(ok(linux.syscall2(.truncate, @intFromPtr(r2_path), 2)), 52);
    check(ok(linux.syscall4(.utimensat, AT_FDCWD, @intFromPtr(r2_path), 0, 0)), 53);
    const fd_ok = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(r2_path), O_RDWR, 0);
    check(ok(fd_ok), 54);
    check(ok(linux.syscall4(.fallocate, fd_ok, 0, 0, 128)), 55);
    check(ok(linux.syscall3(.fchown, fd_ok, 0, 0)), 56);
    check(ok(linux.syscall5(.fchownat, AT_FDCWD, @intFromPtr(r2_path), 0, 0, 0)), 57);
    check(ok(linux.syscall2(.flock, fd_ok, 1)), 58);
    check(ok(linux.syscall2(.flock, fd_ok, 2)), 59);
    check(ok(linux.syscall3(.fcntl, fd_ok, 2, 1)), 60);
    check(err(linux.syscall3(.ioctl, fd_ok, 0x5413, 0), linux.E.NOTTY), 61);
    check(ok(linux.syscall1(.close, fd_ok)), 62);

    // Directory listing and working-directory syscalls.
    const sub_path = "/work/sub\x00";
    check(ok(linux.syscall3(.mkdirat, AT_FDCWD, @intFromPtr(sub_path), 0o755)), 70);
    const dirfd = linux.syscall4(.openat, AT_FDCWD, @intFromPtr("/work\x00"), O_RDONLY | O_DIRECTORY, 0);
    check(ok(dirfd), 71);
    var dent_buf: [1024]u8 = @splat(0);
    const dn = linux.syscall3(.getdents64, dirfd, @intFromPtr(&dent_buf), dent_buf.len);
    check(ok(dn) and dn > 0, 72);
    check(std.mem.indexOf(u8, dent_buf[0..dn], "f.txt") != null, 73);
    check(ok(linux.syscall1(.close, dirfd)), 74);

    check(ok(linux.syscall1(.chdir, @intFromPtr("/work\x00"))), 75);
    // A 32-bit AT_FDCWD value is zero-extended in guest registers; relative
    // paths must still resolve against the process cwd.
    {
        const AT_FDCWD32: usize = @as(u32, @bitCast(@as(i32, -100)));
        const rel_path = "reltest.txt\x00";
        const fd = linux.syscall4(.openat, AT_FDCWD32, @intFromPtr(rel_path), O_RDWR | O_CREAT | O_TRUNC, 0o644);
        check(ok(fd), 103);
        check(writeAll(@intCast(fd), "relok"), 104);
        check(ok(linux.syscall1(.close, fd)), 105);
        const fd2 = linux.syscall4(.openat, AT_FDCWD32, @intFromPtr(rel_path), O_RDONLY, 0);
        check(ok(fd2), 106);
        var rbuf: [5]u8 = @splat(0);
        check(linux.syscall3(.read, @intCast(fd2), @intFromPtr(&rbuf), rbuf.len) == rbuf.len, 107);
        check(std.mem.eql(u8, &rbuf, "relok"), 108);
        check(ok(linux.syscall1(.close, fd2)), 109);
        check(ok(linux.syscall3(.unlinkat, AT_FDCWD32, @intFromPtr(rel_path), 0)), 110);
    }
    var cwd_buf: [128]u8 = @splat(0);
    const cwd_n = linux.syscall2(.getcwd, @intFromPtr(&cwd_buf), cwd_buf.len);
    check(cwd_n > 0 and std.mem.startsWith(u8, std.mem.sliceTo(&cwd_buf, 0), "/work"), 76);
    check(cwd_n == std.mem.sliceTo(&cwd_buf, 0).len + 1, 77);
    check(ok(linux.syscall1(.chdir, @intFromPtr("/\x00"))), 78);

    // Legacy open syscall and unlink/rmdir cleanup.
    const legacy_path = "/work/legacy.txt\x00";
    const fd_leg = linux.syscall3(.open, @intFromPtr(legacy_path), O_RDWR | O_CREAT | O_TRUNC, 0o644);
    check(ok(fd_leg), 80);
    check(writeAll(@intCast(fd_leg), "legacy"), 81);
    check(ok(linux.syscall1(.close, fd_leg)), 82);
    check(ok(linux.syscall1(.unlink, @intFromPtr(legacy_path))), 83);
    check(ok(linux.syscall3(.unlinkat, AT_FDCWD, @intFromPtr(r2_path), 0)), 84);
    check(ok(linux.syscall3(.unlinkat, AT_FDCWD, @intFromPtr(link_path), 0)), 85);
    check(ok(linux.syscall3(.unlinkat, AT_FDCWD, @intFromPtr(sym_path), 0)), 86);
    check(ok(linux.syscall3(.unlinkat, AT_FDCWD, @intFromPtr(sub_path), AT_REMOVEDIR)), 87);
    check(ok(linux.syscall1(.rmdir, @intFromPtr(sub_path))) or err(linux.syscall1(.rmdir, @intFromPtr(sub_path)), linux.E.NOENT), 88);

    // Reading and mapping a multi-page lower file must not truncate it.
    {
        const fd = linux.syscall4(.openat, AT_FDCWD, @intFromPtr("/big\x00"), O_RDONLY, 0);
        check(ok(fd), 140);
        var bst: [256]u8 = @splat(0);
        check(ok(linux.syscall2(.fstat, fd, @intFromPtr(&bst))), 141);
        check(std.mem.readInt(u64, bst[48..56], .little) == 88301, 142);
        var chunk: [4096]u8 = @splat(0);
        const n = readAt(@intCast(fd), 5000, &chunk);
        check(n == 4096, 143);
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const pos = 5000 + k;
            const want: u8 = @truncate((pos *% 31) +% (pos >> 8));
            if (chunk[k] != want) fail(144);
        }
        // Sequential read of the whole file in one syscall, and in small chunks.
        {
            var whole: [88301]u8 = @splat(0);
            const rn = linux.syscall3(.read, fd, @intFromPtr(&whole), whole.len);
            check(rn == whole.len, 149);
            k = 0;
            while (k < whole.len) : (k += 1) {
                const want: u8 = @truncate((k *% 31) +% (k >> 8));
                if (whole[k] != want) fail(150);
            }
            check(ok(linux.syscall3(.lseek, fd, 0, 0)), 151);
            var pos: usize = 0;
            while (pos < whole.len) {
                var part: [4093]u8 = undefined;
                const want_n = @min(part.len, whole.len - pos);
                const got = linux.syscall3(.read, fd, @intFromPtr(&part), want_n);
                check(got == want_n, 152);
                var j: usize = 0;
                while (j < want_n) : (j += 1) {
                    const idx = pos + j;
                    const want: u8 = @truncate((idx *% 31) +% (idx >> 8));
                    if (part[j] != want) fail(153);
                }
                pos += want_n;
            }
        }
        const mr = linux.syscall6(.mmap, 0, 88301, 1, 0x2 | 0x4000, fd, 0);
        check(ok(mr), 145);
        const mp: [*]const u8 = @ptrFromInt(mr);
        k = 0;
        while (k < 88301) : (k += 4096) {
            const want: u8 = @truncate((k *% 31) +% (k >> 8));
            if (mp[k] != want) fail(146);
        }
        check(ok(linux.syscall2(.munmap, mr, 88301)), 147);
        check(ok(linux.syscall1(.close, fd)), 148);
    }

    // Read-ahead cache invalidation across writes and descriptors.
    {
        const c_path = "/work/cache.txt\x00";
        const fd1 = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(c_path), O_RDWR | O_CREAT | O_TRUNC, 0o644);
        check(ok(fd1), 154);
        check(writeAll(@intCast(fd1), "AAAA"), 155);
        check(ok(linux.syscall3(.lseek, fd1, 0, 0)), 156);
        var buf: [4]u8 = @splat(0);
        check(linux.syscall3(.read, fd1, @intFromPtr(&buf), 4) == 4, 157);
        check(std.mem.eql(u8, &buf, "AAAA"), 158);
        check(ok(linux.syscall3(.lseek, fd1, 0, 0)), 159);
        check(writeAll(@intCast(fd1), "BBBB"), 160);
        check(ok(linux.syscall3(.lseek, fd1, 0, 0)), 161);
        check(linux.syscall3(.read, fd1, @intFromPtr(&buf), 4) == 4, 162);
        check(std.mem.eql(u8, &buf, "BBBB"), 163);
        const fd2 = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(c_path), O_RDONLY, 0);
        check(ok(fd2), 164);
        check(linux.syscall3(.read, fd2, @intFromPtr(&buf), 4) == 4, 165);
        check(std.mem.eql(u8, &buf, "BBBB"), 166);
        const fd3 = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(c_path), O_WRONLY | O_TRUNC, 0);
        check(ok(fd3), 169);
        check(writeAll(@intCast(fd3), "CCCC"), 170);
        check(ok(linux.syscall1(.close, fd3)), 171);
        check(readAt(@intCast(fd2), 0, &buf) == 4, 172);
        check(std.mem.eql(u8, &buf, "CCCC"), 173);
        check(ok(linux.syscall1(.close, fd2)), 167);
        check(ok(linux.syscall1(.close, fd1)), 168);
    }

    const msg = "corpus fs ok\n";
    _ = linux.syscall3(.write, 1, @intFromPtr(msg.ptr), msg.len);
    _ = linux.syscall1(.exit_group, 0);
    unreachable;
}
