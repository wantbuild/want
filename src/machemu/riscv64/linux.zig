//! linux is the Linux riscv64 usermode ABI on top of the bare hart: syscall
//! numbers, a small syscall-table dispatcher, and the initial process stack.
//!
//! The hart (`vm.zig`) knows nothing about Linux. It only raises an
//! environment call and hands the number (a7) and arguments (a0..a5) to a
//! callback; this file is the optional glue that turns that callback into a
//! Linux syscall table. It exists for the test suite and for embedding
//! examples, not for the interpreter itself.
//!
//! A handler runs with the hart stopped mid-`ecall` and has full access to
//! `vm.memory` and `vm.state`, so it can copy strings in and out of the guest.

const std = @import("std");
const root = @import("root.zig");

const VM = root.VM;
const Space = root.Space;
const EcallResult = root.EcallResult;

/// Handler implements one syscall. It returns the value to place in a0. The
/// `number` is the raw syscall number, useful for dispatchers that share a
/// handler across related calls.
pub const Handler = *const fn (ctx: ?*anyopaque, space: *Space, number: u64, args: [6]u64) i64;

/// Dispatcher is a syscall table. Register handlers with `on`, then install
/// the result of `ecall` on the VM.
pub const Dispatcher = struct {
    /// ctx is passed to every handler; the dispatcher itself is passed as the
    /// callback context.
    ctx: ?*anyopaque = null,
    /// missing is the result for an unregistered syscall; -ENOSYS by default.
    missing: i64 = -38,
    allocator: std.mem.Allocator,
    handlers: std.AutoHashMapUnmanaged(u64, Handler) = .empty,

    pub fn init(a: std.mem.Allocator) Dispatcher {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *Dispatcher) void {
        self.handlers.deinit(self.allocator);
    }

    /// on registers `h` for syscall number `nr`, replacing any previous entry.
    pub fn on(self: *Dispatcher, nr: u64, h: Handler) !void {
        try self.handlers.put(self.allocator, nr, h);
    }

    /// ecall returns the root handler that dispatches into this table. The
    /// dispatcher must outlive the VM.
    pub fn ecall(self: *Dispatcher) root.ECallee {
        return .{ .ctx = self, .handler = trampoline };
    }

    fn trampoline(ctx: ?*anyopaque, space: *Space, number: u64, args: [6]u64) EcallResult {
        const self: *Dispatcher = @ptrCast(@alignCast(ctx.?));
        const h = self.handlers.get(number) orelse return .{ .ret = self.missing };
        return .{ .ret = h(self.ctx, space, number, args) };
    }
};

/// readCString copies the NUL-terminated string at `addr` out of the guest,
/// up to `max` bytes. It returns `error.TooLong` if the string does not end
/// within `max` bytes, and propagates memory faults.
pub fn readCString(alloc: std.mem.Allocator, space: *Space, addr: u64, max: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < max) : (i += 1) {
        const b = try space.loadB(addr + i);
        if (b == 0) return try out.toOwnedSlice(alloc);
        try out.append(alloc, b);
    }
    return error.TooLong;
}

/// Linux riscv64 syscall numbers. The list is the part of the generic ABI a
/// static musl/glibc program actually uses; it is not exhaustive.
pub const NR = struct {
    pub const io_setup = 0;
    pub const io_destroy = 1;
    pub const io_submit = 2;
    pub const io_cancel = 3;
    pub const setxattr = 5;
    pub const lsetxattr = 6;
    pub const fsetxattr = 7;
    pub const getxattr = 8;
    pub const lgetxattr = 9;
    pub const fgetxattr = 10;
    pub const listxattr = 11;
    pub const llistxattr = 12;
    pub const flistxattr = 13;
    pub const removexattr = 14;
    pub const lremovexattr = 15;
    pub const fremovexattr = 16;
    pub const getcwd = 17;
    pub const lookup_dcookie = 18;
    pub const eventfd2 = 19;
    pub const epoll_create1 = 20;
    pub const epoll_ctl = 21;
    pub const epoll_pwait = 22;
    pub const dup = 23;
    pub const dup3 = 24;
    pub const fcntl = 25;
    pub const inotify_init1 = 26;
    pub const inotify_add_watch = 27;
    pub const inotify_rm_watch = 28;
    pub const ioctl = 29;
    pub const ioprio_set = 30;
    pub const ioprio_get = 31;
    pub const flock = 32;
    pub const mknodat = 33;
    pub const mkdirat = 34;
    pub const unlinkat = 35;
    pub const symlinkat = 36;
    pub const linkat = 37;
    pub const renameat = 38;
    pub const umount2 = 39;
    pub const mount = 40;
    pub const pivot_root = 41;
    pub const nfsservctl = 42;
    pub const statfs = 43;
    pub const fstatfs = 44;
    pub const truncate = 45;
    pub const ftruncate = 46;
    pub const fallocate = 47;
    pub const faccessat = 48;
    pub const chdir = 49;
    pub const fchdir = 50;
    pub const chroot = 51;
    pub const fchmod = 52;
    pub const fchmodat = 53;
    pub const fchownat = 54;
    pub const fchown = 55;
    pub const openat = 56;
    pub const close = 57;
    pub const vhangup = 58;
    pub const pipe2 = 59;
    pub const quotactl = 60;
    pub const getdents64 = 61;
    pub const lseek = 62;
    pub const read = 63;
    pub const write = 64;
    pub const readv = 65;
    pub const writev = 66;
    pub const pread64 = 67;
    pub const pwrite64 = 68;
    pub const preadv = 69;
    pub const pwritev = 70;
    pub const sendfile = 71;
    pub const pselect6 = 72;
    pub const ppoll = 73;
    pub const signalfd4 = 74;
    pub const vmsplice = 75;
    pub const splice = 76;
    pub const tee = 77;
    pub const readlinkat = 78;
    pub const newfstatat = 79;
    pub const fstat = 80;
    pub const sync = 81;
    pub const fsync = 82;
    pub const fdatasync = 83;
    pub const sync_file_range = 84;
    pub const timerfd_create = 85;
    pub const timerfd_settime = 86;
    pub const timerfd_gettime = 87;
    pub const utimensat = 88;
    pub const acct = 89;
    pub const capget = 90;
    pub const capset = 91;
    pub const personality = 92;
    pub const exit = 93;
    pub const exit_group = 94;
    pub const waitid = 95;
    pub const set_tid_address = 96;
    pub const unshare = 97;
    pub const futex = 98;
    pub const set_robust_list = 99;
    pub const get_robust_list = 100;
    pub const nanosleep = 101;
    pub const getitimer = 102;
    pub const setitimer = 103;
    pub const kexec_load = 104;
    pub const init_module = 105;
    pub const delete_module = 106;
    pub const timer_create = 107;
    pub const timer_gettime = 108;
    pub const timer_getoverrun = 109;
    pub const timer_settime = 110;
    pub const timer_delete = 111;
    pub const clock_settime = 112;
    pub const clock_gettime = 113;
    pub const clock_getres = 114;
    pub const clock_nanosleep = 115;
    pub const syslog = 116;
    pub const ptrace = 117;
    pub const sched_setparam = 118;
    pub const sched_setscheduler = 119;
    pub const sched_getscheduler = 120;
    pub const sched_getparam = 121;
    pub const sched_setaffinity = 122;
    pub const sched_getaffinity = 123;
    pub const sched_yield = 124;
    pub const sched_get_priority_max = 125;
    pub const sched_get_priority_min = 126;
    pub const sched_rr_get_interval = 127;
    pub const restart_syscall = 128;
    pub const kill = 129;
    pub const tkill = 130;
    pub const tgkill = 131;
    pub const sigaltstack = 132;
    pub const rt_sigsuspend = 133;
    pub const rt_sigaction = 134;
    pub const rt_sigprocmask = 135;
    pub const rt_sigpending = 136;
    pub const rt_sigtimedwait = 137;
    pub const rt_sigqueueinfo = 138;
    pub const rt_sigreturn = 139;
    pub const setpriority = 140;
    pub const getpriority = 141;
    pub const reboot = 142;
    pub const setregid = 143;
    pub const setgid = 144;
    pub const setreuid = 145;
    pub const setuid = 146;
    pub const setresuid = 147;
    pub const getresuid = 148;
    pub const setresgid = 149;
    pub const getresgid = 150;
    pub const setfsuid = 151;
    pub const setfsgid = 152;
    pub const times = 153;
    pub const setpgid = 154;
    pub const getpgid = 155;
    pub const getsid = 156;
    pub const setsid = 157;
    pub const getgroups = 158;
    pub const setgroups = 159;
    pub const uname = 160;
    pub const sethostname = 161;
    pub const setdomainname = 162;
    pub const getrlimit = 163;
    pub const setrlimit = 164;
    pub const getrusage = 165;
    pub const umask = 166;
    pub const prctl = 167;
    pub const getcpu = 168;
    pub const gettimeofday = 169;
    pub const settimeofday = 170;
    pub const adjtimex = 171;
    pub const getpid = 172;
    pub const getppid = 173;
    pub const getuid = 174;
    pub const geteuid = 175;
    pub const getgid = 176;
    pub const getegid = 177;
    pub const gettid = 178;
    pub const sysinfo = 179;
    pub const mq_open = 180;
    pub const mq_unlink = 181;
    pub const mq_timedsend = 182;
    pub const mq_timedreceive = 183;
    pub const mq_notify = 184;
    pub const mq_getsetattr = 185;
    pub const msgget = 186;
    pub const msgctl = 187;
    pub const msgrcv = 188;
    pub const msgsnd = 189;
    pub const semget = 190;
    pub const semctl = 191;
    pub const semtimedop = 192;
    pub const semop = 193;
    pub const shmget = 194;
    pub const shmctl = 195;
    pub const shmat = 196;
    pub const shmdt = 197;
    pub const socket = 198;
    pub const socketpair = 199;
    pub const bind = 200;
    pub const listen = 201;
    pub const accept = 202;
    pub const connect = 203;
    pub const getsockname = 204;
    pub const getpeername = 205;
    pub const sendto = 206;
    pub const recvfrom = 207;
    pub const setsockopt = 208;
    pub const getsockopt = 209;
    pub const shutdown = 210;
    pub const sendmsg = 211;
    pub const recvmsg = 212;
    pub const readahead = 213;
    pub const brk = 214;
    pub const munmap = 215;
    pub const mremap = 216;
    pub const add_key = 217;
    pub const request_key = 218;
    pub const keyctl = 219;
    pub const clone = 220;
    pub const execve = 221;
    pub const mmap = 222;
    pub const fadvise64 = 223;
    pub const swapon = 224;
    pub const swapoff = 225;
    pub const mprotect = 226;
    pub const msync = 227;
    pub const mlock = 228;
    pub const munlock = 229;
    pub const mlockall = 230;
    pub const munlockall = 231;
    pub const mincore = 232;
    pub const madvise = 233;
    pub const riscv_flush_icache = 259;
    pub const riscv_hwprobe = 258;
};

/// setupStack writes a Linux-shaped initial stack: argc, argv pointers (and
/// the strings), a null envp, and an empty auxv, all 16-byte aligned, and
/// returns the initial sp. `argv` are copied above the pointer block, and the
/// pages behind the stack come from `a`.
pub fn setupStack(memory: *Space, a: std.mem.Allocator, top: u64, argv: []const []const u8) !u64 {
    const strs_start = top - 4096;
    var cursor = strs_start;
    var ptrs: [64]u64 = undefined;
    const n = @min(argv.len, ptrs.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        try root.mapZeroed(a, memory, cursor, argv[i].len + 1);
        for (argv[i], 0..) |b, k| try memory.storeB(cursor + @as(u64, @intCast(k)), b);
        try memory.storeB(cursor + @as(u64, @intCast(argv[i].len)), 0);
        ptrs[i] = cursor;
        cursor += @as(u64, @intCast(argv[i].len)) + 1;
        cursor = std.mem.alignForward(u64, cursor, 8);
    }
    const frame = 8 * (1 + n + 1 + 1 + 2);
    const sp = std.mem.alignBackward(u64, strs_start - @as(u64, @intCast(frame)), 16);
    try root.mapZeroed(a, memory, sp, frame);
    var p = sp;
    try memory.storeW(p, n);
    p += 8;
    i = 0;
    while (i < n) : (i += 1) {
        try memory.storeW(p, ptrs[i]);
        p += 8;
    }
    try memory.storeW(p, 0); // argv terminator
    p += 8;
    try memory.storeW(p, 0); // envp terminator
    p += 8;
    try memory.storeW(p, 0); // auxv AT_NULL
    p += 8;
    try memory.storeW(p, 0);
    return sp;
}
