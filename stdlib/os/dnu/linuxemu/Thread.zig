//! Thread is one task in an emulated Linux process.
//!
//! A Linux process is a shared address space plus one or more tasks. This
//! emulator runs each task as its own dnu environment, so a thread owns the
//! environment (`id`/`cap`), the forwarded-ecall queue the kernel writes its
//! ecalls to, and the Linux thread id the guest sees. The address space and
//! everything process-wide live in `Process`, which every thread points at.
//!
//! Every syscall goes through the thread's `linux.Service`: the table maps a
//! syscall number to a handler whose signature is that syscall's, so the
//! handler reads real arguments. The trivial syscalls share `ok`/`noent`/
//! `enosys`/`einval`/`arg0`; the rest call a `Process` method that owns the
//! address space. The ecall transport (`transport`) is separate: it decodes
//! the kernel's forwarded register window and hands it to `dispatch`.

const std = @import("std");
const builtin = @import("builtin");
const svc = @import("dnu/svc");
const dev = @import("dnu/dev");
const user = @import("dnu/user");
const linux = @import("linux");
const Process = @import("Process.zig");

const caps = svc.cap;
const ecall = svc.ecall;
const E = linux.Errno;
const errno = linux.errno;

pub const Thread = @This();

/// process is the address space and process this thread runs in.
process: *Process,
/// id and cap name this thread's dnu environment.
id: caps.Identity = 0,
cap: caps.Cap.Token = @splat(0),
/// tid is the Linux thread id the guest sees.
tid: u64 = 0,
/// lanes is the queue layout; the pipe holds a slice of it, so it must outlive
/// the pipe and be address-stable.
lanes: [2]dev.Pipe.LaneSpec = undefined,
/// server is this thread's view of its forwarded-ecall queue.
server: ecall.Server = undefined,
/// queue is the host mapping of the queue memory.
queue: []u8 = &.{},
/// exited is set once the task has left, so the loop stops draining it.
exited: bool = false,
/// exit_status is the value it left in a0.
exit_status: u64 = 0,
/// req is the ecall being handled, and blocked_req is the request a parked
/// syscall will answer later (0 when none is pending).
req: u64 = 0,
blocked_req: u64 = 0,
/// wait_id is an outstanding capability waitFor watching this task for a
/// synchronous fault while it runs in user mode.
wait_id: ?u64 = null,
/// clear_child_tid is the guest address set by `set_tid_address` or
/// `clone(CLONE_CHILD_CLEARTID)`: on thread exit the kernel stores zero there
/// and wakes a futex waiter.
clear_child_tid: u64 = 0,
/// last syscall and arguments, for deadlock diagnostics.
last_op: u64 = 0,
last_args: [6]u64 = @splat(0),
/// compute_slot indexes the slice of Linuxemu's compute round assigned to
/// this thread's environment; null until scheduled.
compute_slot: ?usize = null,
/// slot is this thread's index in the owning Process's thread table, so an
/// exiting thread can return its slot for reuse.
slot: usize = 0,

/// init builds the thread over `process` and its queue memory.
pub fn init(self: *Thread, process: *Process, queue: []u8) void {
    self.* = .{ .process = process, .queue = queue };
    const cfg = process.linux.config;
    self.lanes = ecall.serverLanes(cfg.req_queue_len, cfg.resp_queue_len);
    const pipe = dev.Pipe.init(queue, &self.lanes) catch unreachable;
    self.server = ecall.Server.initOn(pipe, self.transport());
}

/// service is the thread's Linux syscall table.
pub fn service(self: *Thread) linux.Service {
    return .init(self, &vtable);
}

/// transport is the ecall `Service` the kernel forwards this thread's ecalls
/// to: it decodes the register window and hands it to `dispatch`.
fn transport(self: *Thread) ecall.Service {
    return .init(self, &ecall_vtable);
}

const ecall_vtable = ecall.Service.VTable{
    .ecall0 = call0,
    .ecall1 = call1,
    .ecall2 = call2,
    .ecall3 = call3,
    .ecall4 = call4,
    .ecall5 = call5,
    .ecall6 = call6,
};

/// The kernel always forwards the widest register window, so `call6` is the
/// one that runs; every arity shares the same decoder.
fn call0(ud: ?*anyopaque, io: std.Io, id: u64, op: u64) ?ecall.RespBody {
    return call6(ud, io, id, op, 0, 0, 0, 0, 0, 0);
}
fn call1(ud: ?*anyopaque, io: std.Io, id: u64, op: u64, a0: u64) ?ecall.RespBody {
    return call6(ud, io, id, op, a0, 0, 0, 0, 0, 0);
}
fn call2(ud: ?*anyopaque, io: std.Io, id: u64, op: u64, a0: u64, a1: u64) ?ecall.RespBody {
    return call6(ud, io, id, op, a0, a1, 0, 0, 0, 0);
}
fn call3(ud: ?*anyopaque, io: std.Io, id: u64, op: u64, a0: u64, a1: u64, a2: u64) ?ecall.RespBody {
    return call6(ud, io, id, op, a0, a1, a2, 0, 0, 0);
}
fn call4(ud: ?*anyopaque, io: std.Io, id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64) ?ecall.RespBody {
    return call6(ud, io, id, op, a0, a1, a2, a3, 0, 0);
}
fn call5(ud: ?*anyopaque, io: std.Io, id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) ?ecall.RespBody {
    return call6(ud, io, id, op, a0, a1, a2, a3, a4, 0);
}
fn call6(userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) ?ecall.RespBody {
    _ = io;
    const self = threadOf(userdata);
    const args = [6]u64{ a0, a1, a2, a3, a4, a5 };
    self.req = req_id;
    self.last_op = op;
    self.last_args = args;
    const result = self.service().call(op, args);
    return switch (result) {
        .value => |v| ecall.RespBody.init(&.{v}),
        .parked => null,
    };
}

fn mkdirat(ctx: ?*anyopaque, dirfd: u64, path: u64, mode: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysMkdirat(dirfd, path, mode));
}

fn unlinkat(ctx: ?*anyopaque, dirfd: u64, path: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysUnlinkat(dirfd, path, flags));
}

fn fork(ctx: ?*anyopaque) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFork(t));
}

fn vfork(ctx: ?*anyopaque) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFork(t));
}

fn wait4(ctx: ?*anyopaque, pid: u64, status: u64, options: u64, rusage: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysWait4(t, @bitCast(pid), status, options, rusage));
}

fn dup2(ctx: ?*anyopaque, oldfd: u64, newfd: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysDup2(oldfd, newfd));
}

fn dup(ctx: ?*anyopaque, oldfd: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysDup(oldfd));
}

fn dup3(ctx: ?*anyopaque, oldfd: u64, newfd: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysDup3(oldfd, newfd, flags));
}

fn fcntl(ctx: ?*anyopaque, fd: u64, cmd: u64, arg: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFcntl(fd, cmd, arg));
}

fn pipe2(ctx: ?*anyopaque, fds: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysPipe2(fds, flags));
}

fn poll(ctx: ?*anyopaque, fds: u64, nfds: u64, timeout: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysPoll(t, fds, nfds, timeout));
}

fn ppoll(ctx: ?*anyopaque, fds: u64, nfds: u64, tmo: u64, sigmask: u64, sigsetsize: u64) linux.Result {
    const t = threadOf(ctx);
    _ = sigmask;
    _ = sigsetsize;
    return Process.result(t.process.sysPpoll(t, fds, nfds, tmo));
}

fn execve(ctx: ?*anyopaque, path: u64, argv: u64, envp: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysExecve(t, path, argv, envp));
}

fn execveat(ctx: ?*anyopaque, dirfd: u64, path: u64, argv: u64, envp: u64, flags: u64) linux.Result {
    _ = dirfd;
    _ = flags;
    const t = threadOf(ctx);
    return Process.result(t.process.sysExecve(t, path, argv, envp));
}

fn mremap(ctx: ?*anyopaque, old_addr: u64, old_size: u64, new_size: u64, flags: u64, new_addr: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysMremap(old_addr, old_size, new_size, flags, new_addr));
}

fn munmap(ctx: ?*anyopaque, addr: u64, len: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysMunmap(addr, len));
}

fn copyFileRange(ctx: ?*anyopaque, fd_in: u64, off_in: u64, fd_out: u64, off_out: u64, len: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysCopyFileRange(fd_in, off_in, fd_out, off_out, len, flags));
}

fn pwritev(ctx: ?*anyopaque, fd: u64, iov: u64, count: u64, offset: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysPwritev(fd, iov, count, offset));
}

fn readv(ctx: ?*anyopaque, fd: u64, iov: u64, count: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysReadv(t, fd, iov, count));
}

fn preadv(ctx: ?*anyopaque, fd: u64, iov: u64, count: u64, offset: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysPreadv(fd, iov, count, offset));
}

fn statx(ctx: ?*anyopaque, dirfd: u64, path: u64, flags: u64, mask: u64, buf: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysStatx(dirfd, path, flags, mask, buf));
}

fn ftruncate(ctx: ?*anyopaque, fd: u64, len: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFtruncate(fd, len));
}

fn truncate(ctx: ?*anyopaque, path: u64, len: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysTruncate(path, len));
}

fn fsync(ctx: ?*anyopaque, fd: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFsync(fd, false));
}

fn fdatasync(ctx: ?*anyopaque, fd: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFsync(fd, true));
}

fn fchmod(ctx: ?*anyopaque, fd: u64, mode: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFchmod(fd, mode));
}

fn fchmodat(ctx: ?*anyopaque, dirfd: u64, path: u64, mode: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFchmodat(dirfd, path, mode, flags));
}

fn fchown(ctx: ?*anyopaque, fd: u64, uid: u64, gid: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFchown(fd, uid, gid));
}

fn fchownat(ctx: ?*anyopaque, dirfd: u64, path: u64, uid: u64, gid: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFchownat(dirfd, path, uid, gid, flags));
}

fn renameat(ctx: ?*anyopaque, olddir: u64, oldpath: u64, newdir: u64, newpath: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysRenameat(olddir, oldpath, newdir, newpath, 0));
}

fn renameat2(ctx: ?*anyopaque, olddir: u64, oldpath: u64, newdir: u64, newpath: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysRenameat(olddir, oldpath, newdir, newpath, flags));
}

fn linkat(ctx: ?*anyopaque, olddir: u64, oldpath: u64, newdir: u64, newpath: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysLinkat(olddir, oldpath, newdir, newpath, flags));
}

fn symlinkat(ctx: ?*anyopaque, target: u64, newdir: u64, path: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysSymlinkat(target, newdir, path));
}

fn utimensat(ctx: ?*anyopaque, dirfd: u64, path: u64, times: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysUtimensat(dirfd, path, times, flags));
}

fn fallocate(ctx: ?*anyopaque, fd: u64, mode: u64, off: u64, len: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFallocate(fd, mode, off, len));
}

fn signalThread(ctx: ?*anyopaque, tid: u64, sig: u64) linux.Result {
    const t = threadOf(ctx);
    if (sig == 0) return .{ .value = 0 };
    // No handlers are delivered, so a terminating signal ends the process.
    const ignored = sig == 17 or sig == 18 or sig == 23 or sig == 28 or sig == 19;
    if (!ignored and (tid == t.tid or tid == t.process.root.tid or tid == 0)) {
        return Process.result(t.process.sysExit(t, true, 128 + sig));
    }
    return .{ .value = 0 };
}

fn kill(ctx: ?*anyopaque, pid: u64, sig: u64) linux.Result {
    return signalThread(ctx, pid, sig);
}

fn tkill(ctx: ?*anyopaque, tid: u64, sig: u64) linux.Result {
    return signalThread(ctx, tid, sig);
}

fn tgkill(ctx: ?*anyopaque, tgid: u64, tid: u64, sig: u64) linux.Result {
    _ = tgid;
    return signalThread(ctx, tid, sig);
}

/// reply answers a syscall this thread deferred.
pub fn reply(self: *Thread, io: std.Io, req_id: u64, value: u64) void {
    self.server.reply(io, req_id, ecall.RespBody.init(&.{value})) catch {};
    self.blocked_req = 0;
    // The waking thread may be parked on another core. Notifying an unmapped
    // address makes the kernel kick every core's idle loop.
    user.notify(Process.wake_all_addr, 1);
}

fn threadOf(ctx: ?*anyopaque) *Thread {
    return @ptrCast(@alignCast(ctx.?));
}

/// dispatch maps a syscall number to its vtable method. An unknown number is
/// `ENOSYS`.
const vtable = linux.Service.VTable{
    .write = write,
    .writev = writev,
    .read = read,
    .readv = readv,
    .pread = pread,
    .preadv = preadv,
    .pwrite = pwrite,
    .pwritev = pwritev,
    .eventfd2 = syntheticFd2,
    .epoll_create1 = epollCreate1,
    .epoll_ctl = ok4,
    .epoll_pwait = ok6,
    .poll = poll,
    .ppoll = ppoll,
    .close = close,
    .ftruncate = ftruncate,
    .truncate = truncate,
    .fsync = fsync,
    .fdatasync = fdatasync,
    .fchmod = fchmod,
    .fchmodat = fchmodat,
    .fchown = fchown,
    .fchownat = fchownat,
    .renameat = renameat,
    .renameat2 = renameat2,
    .linkat = linkat,
    .symlinkat = symlinkat,
    .utimensat = utimensat,
    .fallocate = fallocate,
    .lseek = lseek,
    .openat = openat,
    .faccessat = faccessat,
    .mkdirat = mkdirat,
    .unlinkat = unlinkat,
    .chdir = chdir,
    .fchdir = noent1,
    .readlinkat = readlinkat,
    .fstatat = newfstatat,
    .fstat = fstat,
    .statx = statx,
    .getdents64 = getdents64,
    .getcwd = getcwd,
    .flock = ok2,
    .fcntl = fcntl,
    .copy_file_range = copyFileRange,
    .ioctl = enotty3,
    .dup = dup,
    .dup3 = dup3,
    .pipe2 = pipe2,
    .mmap = mmap,
    .munmap = munmap,
    .mprotect = mprotect,
    .mremap = mremap,
    .msync = msync,
    .mlock = ok2,
    .madvise = madvise,
    .brk = brk,
    .futex = futex,
    .nanosleep = nanosleep,
    .clock_nanosleep = clock_nanosleep,
    .clock_gettime = clock_gettime,
    .clock_getres = clock_getres,
    .sched_getaffinity = sched_getaffinity,
    .sched_setaffinity = ok3,
    .sched_yield = ok0,
    .getpid = getpid,
    .getppid = ok0,
    .gettid = gettid0,
    .getuid = ok0,
    .geteuid = ok0,
    .getgid = ok0,
    .getegid = ok0,
    .set_tid_address = setTidAddress,
    .arch_prctl = archPrctl,
    .set_robust_list = ok2,
    .get_robust_list = ok3,
    .rt_sigaction = ok4,
    .rt_sigprocmask = ok4,
    .sigaltstack = ok2,
    .rt_sigreturn = ok0,
    .rt_sigsuspend = ok2,
    .kill = kill,
    .tkill = tkill,
    .tgkill = tgkill,
    .prctl = ok5,
    .setpgid = ok2,
    .getpgid = ok1,
    .getsid = ok1,
    .setsid = ok0,
    .prlimit64 = prlimit64,
    .getrandom = getrandom,
    .rseq = rseq,
    .riscv_hwprobe = ok5,
    .uname = uname,
    .sysinfo = sysinfo,
    .clone = clone,
    .fork = fork,
    .vfork = vfork,
    .wait4 = wait4,
    .dup2 = dup2,
    .execve = execve,
    .execveat = execveat,
    .exit = exit,
    .exit_group = exit_group,
};

fn ok0(ctx: ?*anyopaque) linux.Result {
    _ = ctx;
    return .{ .value = 0 };
}

/// archPrctl handles `arch_prctl`, which on x86_64 carries the TLS base the
/// guest sets with `ARCH_SET_FS`. Other commands (and every other machine) are
/// refused.
fn archPrctl(ctx: ?*anyopaque, code: u64, addr: u64) linux.Result {
    if (builtin.cpu.arch == .x86_64) {
        const t: *Thread = @ptrCast(@alignCast(ctx.?));
        // ARCH_SET_FS = 0x1002, ARCH_GET_FS = 0x1003.
        switch (code) {
            0x1002 => {
                var state = t.process.linux.caps.getState(t.process.linux.io, t.cap) catch return .{ .value = errno(E.FAULT) };
                state.fs_base = addr;
                t.process.linux.caps.setState(t.process.linux.io, t.cap, state) catch return .{ .value = errno(E.FAULT) };
                return .{ .value = 0 };
            },
            0x1003 => {
                const state = t.process.linux.caps.getState(t.process.linux.io, t.cap) catch return .{ .value = errno(E.FAULT) };
                t.process.writeInt(u64, addr, state.fs_base) catch return .{ .value = errno(E.FAULT) };
                return .{ .value = 0 };
            },
            else => return .{ .value = errno(E.INVAL) },
        }
    }
    return .{ .value = errno(E.NOSYS) };
}

fn ok1(ctx: ?*anyopaque, a0: u64) linux.Result {
    _ = ctx;
    _ = a0;
    return .{ .value = 0 };
}

fn ok2(ctx: ?*anyopaque, a0: u64, a1: u64) linux.Result {
    _ = ctx;
    _ = a0;
    _ = a1;
    return .{ .value = 0 };
}

fn ok3(ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) linux.Result {
    _ = ctx;
    _ = a0;
    _ = a1;
    _ = a2;
    return .{ .value = 0 };
}

fn ok4(ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) linux.Result {
    _ = ctx;
    _ = a0;
    _ = a1;
    _ = a2;
    _ = a3;
    return .{ .value = 0 };
}

fn ok5(ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) linux.Result {
    _ = ctx;
    _ = a0;
    _ = a1;
    _ = a2;
    _ = a3;
    _ = a4;
    return .{ .value = 0 };
}

fn noent1(ctx: ?*anyopaque, a0: u64) linux.Result {
    _ = ctx;
    _ = a0;
    return .{ .value = errno(E.NOENT) };
}

fn enotty3(ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) linux.Result {
    _ = ctx;
    _ = a0;
    _ = a1;
    _ = a2;
    return .{ .value = errno(E.NOTTY) };
}

fn einval3(ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) linux.Result {
    _ = ctx;
    _ = a0;
    _ = a1;
    _ = a2;
    return .{ .value = errno(E.INVAL) };
}

fn arg0_1(ctx: ?*anyopaque, a0: u64) linux.Result {
    _ = ctx;
    return .{ .value = a0 };
}

fn arg0_3(ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) linux.Result {
    _ = ctx;
    _ = a1;
    _ = a2;
    return .{ .value = a0 };
}

fn getpid(ctx: ?*anyopaque) linux.Result {
    return .{ .value = threadOf(ctx).process.root.tid };
}

fn gettid0(ctx: ?*anyopaque) linux.Result {
    return .{ .value = threadOf(ctx).tid };
}

fn setTidAddress(ctx: ?*anyopaque, ptr: u64) linux.Result {
    const t = threadOf(ctx);
    t.clear_child_tid = ptr;
    return .{ .value = t.tid };
}

fn write(ctx: ?*anyopaque, fd: u64, buf: u64, len: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysWrite(t, fd, buf, len));
}

fn writev(ctx: ?*anyopaque, fd: u64, iov: u64, cnt: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysWritev(t, fd, iov, cnt));
}

fn syntheticFd2(ctx: ?*anyopaque, a0: u64, a1: u64) linux.Result {
    _ = ctx;
    _ = a0;
    _ = a1;
    // eventfd is only used as the netpoller's wakeup handle; a synthetic
    // descriptor is enough since the emulator never polls.
    return .{ .value = 0x100001 };
}

fn epollCreate1(ctx: ?*anyopaque, flags: u64) linux.Result {
    _ = ctx;
    _ = flags;
    // A synthetic epoll descriptor. The emulator has no real pollable fds, so
    // epoll_wait always reports no events; Go only needs a valid descriptor to
    // initialize its netpoller at startup.
    return .{ .value = 0x100000 };
}

fn ok6(ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) linux.Result {
    _ = ctx;
    _ = a0;
    _ = a1;
    _ = a2;
    _ = a3;
    _ = a4;
    _ = a5;
    return .{ .value = 0 };
}

fn pread(ctx: ?*anyopaque, fd: u64, buf: u64, len: u64, off: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysPread(fd, buf, len, off));
}

fn pwrite(ctx: ?*anyopaque, fd: u64, buf: u64, len: u64, off: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysPwrite(fd, buf, len, off));
}

fn getcwd(ctx: ?*anyopaque, buf: u64, size: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysGetcwd(buf, size));
}

fn read(ctx: ?*anyopaque, fd: u64, buf: u64, len: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysRead(t, fd, buf, len));
}

fn close(ctx: ?*anyopaque, fd: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysClose(fd));
}

fn lseek(ctx: ?*anyopaque, fd: u64, off: u64, whence: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysLseek(fd, off, whence));
}

fn openat(ctx: ?*anyopaque, dirfd: u64, path: u64, flags: u64, mode: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysOpenat(dirfd, path, flags, mode));
}

fn faccessat(ctx: ?*anyopaque, dirfd: u64, path: u64, mode: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFaccessat(dirfd, path, mode, flags));
}

fn chdir(ctx: ?*anyopaque, path: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysChdir(path));
}

fn readlinkat(ctx: ?*anyopaque, dirfd: u64, path: u64, buf: u64, len: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysReadlinkat(dirfd, path, buf, len));
}

fn newfstatat(ctx: ?*anyopaque, dirfd: u64, path: u64, stat: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysNewfstatat(dirfd, path, stat, flags));
}

fn fstat(ctx: ?*anyopaque, fd: u64, stat: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFstat(fd, stat));
}

fn getdents64(ctx: ?*anyopaque, fd: u64, buf: u64, len: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysGetdents64(fd, buf, len));
}

fn madvise(ctx: ?*anyopaque, addr: u64, len: u64, advice: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysMadvise(addr, len, advice));
}

fn mmap(ctx: ?*anyopaque, addr: u64, len: u64, prot: u64, flags: u64, fd: u64, off: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysMmap(addr, len, prot, flags, fd, off));
}

fn mprotect(ctx: ?*anyopaque, addr: u64, len: u64, prot: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysMprotect(addr, len, prot));
}

fn brk(ctx: ?*anyopaque, addr: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysBrk(addr));
}

fn futex(ctx: ?*anyopaque, addr: u64, op: u64, val: u64, timeout: u64, addr2: u64, val3: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysFutex(t, addr, op, val, timeout, addr2, val3));
}

fn nanosleep(ctx: ?*anyopaque, req: u64, rem: u64) linux.Result {
    const t = threadOf(ctx);
    _ = rem;
    return Process.result(t.process.sysNanosleep(t, req));
}

fn msync(ctx: ?*anyopaque, addr: u64, len: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysMsync(addr, len, flags));
}

fn clock_nanosleep(ctx: ?*anyopaque, clockid: u64, flags: u64, req: u64, rem: u64) linux.Result {
    const t = threadOf(ctx);
    _ = clockid;
    _ = flags;
    _ = rem;
    return Process.result(t.process.sysNanosleep(t, req));
}

fn clock_gettime(ctx: ?*anyopaque, clockid: u64, tp: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysClockGettime(clockid, tp));
}

fn clock_getres(ctx: ?*anyopaque, clockid: u64, tp: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysClockGetres(clockid, tp));
}

fn sched_getaffinity(ctx: ?*anyopaque, pid: u64, size: u64, mask: u64) linux.Result {
    const t = threadOf(ctx);
    _ = pid;
    return Process.result(t.process.sysSchedGetaffinity(size, mask));
}

fn prlimit64(ctx: ?*anyopaque, pid: u64, resource: u64, new: u64, old: u64) linux.Result {
    const t = threadOf(ctx);
    _ = pid;
    return Process.result(t.process.sysPrlimit64(resource, new, old));
}

fn rseq(ctx: ?*anyopaque, ptr: u64, len: u64, flags: u64, sig: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysRseq(ptr, len, flags, sig));
}

fn getrandom(ctx: ?*anyopaque, buf: u64, len: u64, flags: u64) linux.Result {
    const t = threadOf(ctx);
    _ = flags;
    return Process.result(t.process.sysGetrandom(buf, len));
}

fn uname(ctx: ?*anyopaque, buf: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysUname(buf));
}

fn sysinfo(ctx: ?*anyopaque, buf: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysSysinfo(buf));
}

fn clone(ctx: ?*anyopaque, flags: u64, stack: u64, ptid: u64, a3: u64, a4: u64) linux.Result {
    const t = threadOf(ctx);
    // x86_64 clone passes (ptid, ctid, tls); riscv64 uses the generic Linux
    // order (ptid, tls, ctid).
    const ctid = if (builtin.cpu.arch == .x86_64) a3 else a4;
    const tls = if (builtin.cpu.arch == .x86_64) a4 else a3;
    return Process.result(t.process.sysClone(t, flags, stack, ptid, ctid, tls));
}

fn exit(ctx: ?*anyopaque, status: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysExit(t, false, status));
}

fn exit_group(ctx: ?*anyopaque, status: u64) linux.Result {
    const t = threadOf(ctx);
    return Process.result(t.process.sysExit(t, true, status));
}
