//! linux is the Linux/RISC-V ABI: the syscall numbers, the ABI constants a
//! Linux program's ecalls carry, and the host interface a Linux emulator
//! drives. It depends on nothing but `std`, so both a guest-side helper and
//! the emulator can share one definition of the numbers.
//!
//! The numbers are the RISC-V (`asm-generic`) table, which is also the table
//! aarch64 uses; x86_64 has its own. The emulator switches on these, so they
//! live here rather than in the emulator, and `linuxemu` reads them by name.

const std = @import("std");
const builtin = @import("builtin");

/// SYS is the Linux syscall table for the guest architecture. The guest makes
/// its native trap (`ecall` on riscv64, `syscall` on x86_64), so the numbers
/// must be the ones that architecture's Linux uses. The emulator answers the
/// subset a statically linked program needs and reports `ENOSYS` for the rest.
/// Table entries are enum members, so comparisons use `@intFromEnum`.
pub const SYS = switch (builtin.cpu.arch) {
    .riscv64 => std.os.linux.syscalls.RiscV64,
    .x86_64 => std.os.linux.syscalls.X64,
    else => @compileError("linux: no syscall table for " ++ @tagName(builtin.cpu.arch)),
};

/// Errno is the subset of Linux error numbers the emulator returns. Linux
/// reports an error as `-errno`.
pub const Errno = struct {
    pub const PERM: i64 = 1;
    pub const NOENT: i64 = 2;
    pub const SRCH: i64 = 3;
    pub const INTR: i64 = 4;
    pub const IO: i64 = 5;
    pub const NXIO: i64 = 6;
    pub const NOEXEC: i64 = 8;
    pub const CHILD: i64 = 10;
    pub const BADF: i64 = 9;
    pub const AGAIN: i64 = 11;
    pub const NOMEM: i64 = 12;
    pub const ACCES: i64 = 13;
    pub const FAULT: i64 = 14;
    pub const BUSY: i64 = 16;
    pub const EXIST: i64 = 17;
    pub const EXDEV: i64 = 18;
    pub const NODEV: i64 = 19;
    pub const NOTDIR: i64 = 20;
    pub const ISDIR: i64 = 21;
    pub const INVAL: i64 = 22;
    pub const NOTTY: i64 = 25;
    pub const NOSPC: i64 = 28;
    pub const SPIPE: i64 = 29;
    pub const ROFS: i64 = 30;
    pub const PIPE: i64 = 32;
    pub const RANGE: i64 = 34;
    pub const NOSYS: i64 = 38;
    pub const NOTEMPTY: i64 = 39;
    pub const OPNOTSUPP: i64 = 95;
    pub const TIMEDOUT: i64 = 110;
};

/// PROT is `mmap`/`mprotect` protection.
pub const PROT = struct {
    pub const NONE: u64 = 0;
    pub const READ: u64 = 1;
    pub const WRITE: u64 = 2;
    pub const EXEC: u64 = 4;
};

/// MAP is `mmap` flags.
pub const MAP = struct {
    pub const SHARED: u64 = 0x01;
    pub const PRIVATE: u64 = 0x02;
    pub const FIXED: u64 = 0x10;
    pub const ANONYMOUS: u64 = 0x20;
    pub const NORESERVE: u64 = 0x4000;
    pub const FIXED_NOREPLACE: u64 = 0x100000;
};

/// FUTEX is the futex operation, with `PRIVATE` as a flag bit.
pub const FUTEX = struct {
    pub const WAIT: u64 = 0;
    pub const WAKE: u64 = 1;
    pub const FD: u64 = 2;
    pub const REQUEUE: u64 = 3;
    pub const WAIT_BITSET: u64 = 9;
    pub const WAKE_BITSET: u64 = 10;
    pub const PRIVATE: u64 = 128;
    pub const CMD_MASK: u64 = 0x7f;
};

/// AT is the `auxv` type. The value follows.
pub const AT = struct {
    pub const NULL: u64 = 0;
    pub const IGNORE: u64 = 1;
    pub const EXECFD: u64 = 2;
    pub const PHDR: u64 = 3;
    pub const PHENT: u64 = 4;
    pub const PHNUM: u64 = 5;
    pub const PAGESZ: u64 = 6;
    pub const BASE: u64 = 7;
    pub const FLAGS: u64 = 8;
    pub const ENTRY: u64 = 9;
    pub const UID: u64 = 11;
    pub const EUID: u64 = 12;
    pub const GID: u64 = 13;
    pub const EGID: u64 = 14;
    pub const HWCAP: u64 = 16;
    pub const SECURE: u64 = 23;
    pub const RANDOM: u64 = 25;
    pub const EXECFN: u64 = 31;
    pub const SYSINFO_EHDR: u64 = 33;
};

/// CLONE is the `clone` flag word. `VM` is what makes a call a thread rather
/// than a process.
pub const CLONE = struct {
    pub const VM: u64 = 0x0000_0100;
    pub const FS: u64 = 0x0000_0200;
    pub const FILES: u64 = 0x0000_0400;
    pub const SIGHAND: u64 = 0x0000_0800;
    pub const VFORK: u64 = 0x0000_4000;
    pub const THREAD: u64 = 0x0001_0000;
    pub const SYSVSEM: u64 = 0x0004_0000;
    pub const SETTLS: u64 = 0x0008_0000;
    pub const PARENT_SETTID: u64 = 0x0010_0000;
    pub const CHILD_CLEARTID: u64 = 0x0020_0000;
    pub const CHILD_SETTID: u64 = 0x0100_0000;
};

/// ElfHeader is the leading ELF64 file header.
pub const ElfHeader = extern struct {
    ident: [16]u8,
    e_type: u16,
    e_machine: u16,
    e_version: u32,
    e_entry: u64,
    e_phoff: u64,
    e_shoff: u64,
    e_flags: u32,
    e_ehsize: u16,
    e_phentsize: u16,
    e_phnum: u16,
    e_shentsize: u16,
    e_shnum: u16,
    e_shstrndx: u16,
};

/// ProgramHeader is one ELF64 program header; `e_phentsize` is its stride.
pub const ProgramHeader = extern struct {
    p_type: u32,
    p_flags: u32,
    p_offset: u64,
    p_vaddr: u64,
    p_paddr: u64,
    p_filesz: u64,
    p_memsz: u64,
    p_align: u64,
};

/// Result is what a syscall handler returns: the value to leave in `a0`, or a
/// promise to answer later. A handler reports an error as `errno(...)`.
pub const Result = union(enum) {
    value: u64,
    /// parked means the handler kept the request and will answer it later (a
    /// `futex(WAIT)` waiting for a wake); the caller posts no reply now.
    parked,
};

/// Service is the syscall interface a thread answers forwarded ecalls through.
/// It is the same shape as the service layer's other interfaces: an erased
/// context and a table. Each thread has its own `Service` because a syscall's
/// effect depends on the calling thread, but the table is shared. There is one
/// method per Linux syscall, so a handler reads and writes real arguments
/// rather than an opaque register array.
pub const Service = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// `write` (3 args).
        write: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `writev` (3 args).
        writev: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `read` (3 args).
        read: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `readv` (3 args).
        readv: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `preadv` (4 args).
        preadv: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `pread64` (4 args).
        pread: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `pwrite64` (4 args).
        pwrite: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `pwritev` (4 args).
        pwritev: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `copy_file_range` (6 args).
        copy_file_range: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) Result,
        /// `ftruncate` (2 args).
        ftruncate: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `truncate` (2 args).
        truncate: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `fsync` (1 args).
        fsync: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `fdatasync` (1 args).
        fdatasync: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `fchmod` (2 args).
        fchmod: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `fchmodat` / `fchmodat2` (4 args).
        fchmodat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `fchown` (3 args).
        fchown: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `fchownat` (5 args).
        fchownat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) Result,
        /// `renameat` (4 args).
        renameat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `renameat2` (5 args).
        renameat2: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) Result,
        /// `linkat` (5 args).
        linkat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) Result,
        /// `symlinkat` (3 args).
        symlinkat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `utimensat` (4 args).
        utimensat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `fallocate` (4 args).
        fallocate: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `close` (1 args).
        close: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `lseek` (3 args).
        lseek: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `openat` (4 args).
        openat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `faccessat` (4 args).
        faccessat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `mkdirat` (3 args).
        mkdirat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `unlinkat` (3 args).
        unlinkat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `chdir` (1 args).
        chdir: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `fchdir` (1 args).
        fchdir: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `readlinkat` (4 args).
        readlinkat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `fstatat` (4 args).
        fstatat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `fstat` (2 args).
        fstat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `statx` (5 args).
        statx: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) Result,
        /// `getdents64` (3 args).
        getdents64: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `getcwd` (2 args).
        getcwd: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `flock` (2 args).
        flock: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `fcntl` (3 args).
        fcntl: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `ioctl` (3 args).
        ioctl: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `dup` (1 args).
        dup: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `dup3` (3 args).
        dup3: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `pipe2` (2 args).
        pipe2: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `eventfd2` (2 args).
        eventfd2: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `epoll_create1` (1 args).
        epoll_create1: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `epoll_ctl` (4 args).
        epoll_ctl: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `epoll_pwait` (6 args).
        epoll_pwait: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) Result,
        /// `poll` (3 args).
        poll: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `ppoll` (5 args).
        ppoll: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) Result,
        /// `mmap` (6 args).
        mmap: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) Result,
        /// `munmap` (2 args).
        munmap: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `mprotect` (3 args).
        mprotect: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `mremap` (5 args).
        mremap: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) Result,
        /// `msync` (3 args).
        msync: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `mlock` (2 args).
        mlock: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `madvise` (3 args).
        madvise: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `brk` (1 args).
        brk: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `futex` (6 args).
        futex: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) Result,
        /// `nanosleep` (2 args).
        nanosleep: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `clock_nanosleep` (4 args).
        clock_nanosleep: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `clock_gettime` (2 args).
        clock_gettime: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `clock_getres` (2 args).
        clock_getres: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `sched_getaffinity` (3 args).
        sched_getaffinity: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `sched_setaffinity` (3 args).
        sched_setaffinity: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `sched_yield` (0 args).
        sched_yield: *const fn (ctx: ?*anyopaque) Result,
        /// `getpid` (0 args).
        getpid: *const fn (ctx: ?*anyopaque) Result,
        /// `getppid` (0 args).
        getppid: *const fn (ctx: ?*anyopaque) Result,
        /// `gettid` (0 args).
        gettid: *const fn (ctx: ?*anyopaque) Result,
        /// `getuid` (0 args).
        getuid: *const fn (ctx: ?*anyopaque) Result,
        /// `geteuid` (0 args).
        geteuid: *const fn (ctx: ?*anyopaque) Result,
        /// `getgid` (0 args).
        getgid: *const fn (ctx: ?*anyopaque) Result,
        /// `getegid` (0 args).
        getegid: *const fn (ctx: ?*anyopaque) Result,
        /// `set_tid_address` (1 args).
        set_tid_address: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `arch_prctl` (2 args), x86_64 only.
        arch_prctl: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `set_robust_list` (2 args).
        set_robust_list: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `get_robust_list` (3 args).
        get_robust_list: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `rt_sigaction` (4 args).
        rt_sigaction: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `rt_sigprocmask` (4 args).
        rt_sigprocmask: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `sigaltstack` (2 args).
        sigaltstack: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `rt_sigreturn` (0 args).
        rt_sigreturn: *const fn (ctx: ?*anyopaque) Result,
        /// `rt_sigsuspend` (2 args).
        rt_sigsuspend: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `kill` (2 args).
        kill: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `tkill` (2 args).
        tkill: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `tgkill` (3 args).
        tgkill: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `prctl` (5 args).
        prctl: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) Result,
        /// `setpgid` (2 args).
        setpgid: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `getpgid` (1 args).
        getpgid: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `getsid` (1 args).
        getsid: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `setsid` (0 args).
        setsid: *const fn (ctx: ?*anyopaque) Result,
        /// `prlimit64` (4 args).
        prlimit64: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `getrandom` (3 args).
        getrandom: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `rseq` (4 args).
        rseq: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,

        /// `riscv_hwprobe` (5 args).
        riscv_hwprobe: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) Result,
        /// `uname` (1 args).
        uname: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `sysinfo` (1 args).
        sysinfo: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `clone` (5 args).
        clone: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) Result,
        /// `fork` (0 args).
        fork: *const fn (ctx: ?*anyopaque) Result,
        /// `vfork` (0 args).
        vfork: *const fn (ctx: ?*anyopaque) Result,
        /// `wait4` (4 args).
        wait4: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64) Result,
        /// `dup2` (2 args).
        dup2: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64) Result,
        /// `execve` (3 args).
        execve: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64) Result,
        /// `execveat` (5 args).
        execveat: *const fn (ctx: ?*anyopaque, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) Result,
        /// `exit` (1 args).
        exit: *const fn (ctx: ?*anyopaque, a0: u64) Result,
        /// `exit_group` (1 args).
        exit_group: *const fn (ctx: ?*anyopaque, a0: u64) Result,
    };

    /// init erases a concrete thread and its syscall table.
    pub fn init(userdata: ?*anyopaque, vtable: *const VTable) Service {
        return .{ .userdata = userdata, .vtable = vtable };
    }

    /// call runs the vtable method for `op` against this service's thread. An
    /// unknown number is `ENOSYS`. The table is named per syscall, so this is
    /// just the mapping from a number to its method.
    pub fn call(self: Service, op: u64, args: [6]u64) Result {
        // `riscv_hwprobe` exists only in the riscv64 table; on x86_64 it falls
        // through to the generic switch and reports ENOSYS.
        if (builtin.cpu.arch == .riscv64 and op == @backingInt(SYS.riscv_hwprobe)) {
            return self.vtable.riscv_hwprobe(self.userdata, args[0], args[1], args[2], args[3], args[4]);
        }
        if (builtin.cpu.arch == .x86_64 and op == @backingInt(SYS.arch_prctl)) {
            return self.vtable.arch_prctl(self.userdata, args[0], args[1]);
        }
        // riscv64 has no `fork`/`vfork`; a libc forks with `clone` instead.
        if (builtin.cpu.arch == .x86_64 and op == @backingInt(SYS.fork)) return self.vtable.fork(self.userdata);
        if (builtin.cpu.arch == .x86_64 and op == @backingInt(SYS.vfork)) return self.vtable.vfork(self.userdata);
        if (builtin.cpu.arch == .x86_64 and op == @backingInt(SYS.dup2)) return self.vtable.dup2(self.userdata, args[0], args[1]);
        if (builtin.cpu.arch == .x86_64 and op == @backingInt(SYS.renameat)) return self.vtable.renameat(self.userdata, args[0], args[1], args[2], args[3]);
        // x86_64 still has the legacy non-at filesystem syscalls; translate
        // them onto the *at handlers, which every other architecture uses too.
        if (builtin.cpu.arch == .x86_64) {
            const fdcwd: u64 = @bitCast(@as(i64, -100));
            if (op == @backingInt(SYS.open)) return self.vtable.openat(self.userdata, fdcwd, args[0], args[1], args[2]);
            if (op == @backingInt(SYS.creat)) return self.vtable.openat(self.userdata, fdcwd, args[0], 0o241, args[1]);
            if (op == @backingInt(SYS.access)) return self.vtable.faccessat(self.userdata, fdcwd, args[0], args[1], 0);
            if (op == @backingInt(SYS.stat)) return self.vtable.fstatat(self.userdata, fdcwd, args[0], args[1], 0);
            if (op == @backingInt(SYS.lstat)) return self.vtable.fstatat(self.userdata, fdcwd, args[0], args[1], 0x100);
            if (op == @backingInt(SYS.mkdir)) return self.vtable.mkdirat(self.userdata, fdcwd, args[0], args[1]);
            if (op == @backingInt(SYS.rmdir)) return self.vtable.unlinkat(self.userdata, fdcwd, args[0], 0x200);
            if (op == @backingInt(SYS.unlink)) return self.vtable.unlinkat(self.userdata, fdcwd, args[0], 0);
            if (op == @backingInt(SYS.rename)) return self.vtable.renameat(self.userdata, fdcwd, args[0], fdcwd, args[1]);
            if (op == @backingInt(SYS.link)) return self.vtable.linkat(self.userdata, fdcwd, args[0], fdcwd, args[1], 0);
            if (op == @backingInt(SYS.symlink)) return self.vtable.symlinkat(self.userdata, args[0], fdcwd, args[1]);
            if (op == @backingInt(SYS.readlink)) return self.vtable.readlinkat(self.userdata, fdcwd, args[0], args[1], args[2]);
            if (op == @backingInt(SYS.chmod)) return self.vtable.fchmodat(self.userdata, fdcwd, args[0], args[1], 0);
            if (op == @backingInt(SYS.chown)) return self.vtable.fchownat(self.userdata, fdcwd, args[0], args[1], args[2], 0);
            if (op == @backingInt(SYS.lchown)) return self.vtable.fchownat(self.userdata, fdcwd, args[0], args[1], args[2], 0x100);
            if (op == @backingInt(SYS.umask)) return self.vtable.prctl(self.userdata, 0, 0, 0, 0, 0);
        }
        if (comptime @hasField(SYS, "poll")) {
            if (op == @intFromEnum(@field(SYS, "poll"))) return self.vtable.poll(self.userdata, args[0], args[1], args[2]);
        }
        if (comptime @hasField(SYS, "ppoll")) {
            if (op == @intFromEnum(@field(SYS, "ppoll"))) return self.vtable.ppoll(self.userdata, args[0], args[1], args[2], args[3], args[4]);
        }
        return switch (op) {
            @backingInt(SYS.write) => self.vtable.write(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.writev) => self.vtable.writev(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.read) => self.vtable.read(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.readv) => self.vtable.readv(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.preadv) => self.vtable.preadv(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.eventfd2) => self.vtable.eventfd2(self.userdata, args[0], args[1]),
            @backingInt(SYS.epoll_create1) => self.vtable.epoll_create1(self.userdata, args[0]),
            @backingInt(SYS.epoll_ctl) => self.vtable.epoll_ctl(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.epoll_pwait) => self.vtable.epoll_pwait(self.userdata, args[0], args[1], args[2], args[3], args[4], args[5]),
            @backingInt(SYS.pread64) => self.vtable.pread(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.pwrite64) => self.vtable.pwrite(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.pwritev) => self.vtable.pwritev(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.copy_file_range) => self.vtable.copy_file_range(self.userdata, args[0], args[1], args[2], args[3], args[4], args[5]),
            @backingInt(SYS.ftruncate) => self.vtable.ftruncate(self.userdata, args[0], args[1]),
            @backingInt(SYS.truncate) => self.vtable.truncate(self.userdata, args[0], args[1]),
            @backingInt(SYS.fsync) => self.vtable.fsync(self.userdata, args[0]),
            @backingInt(SYS.fdatasync) => self.vtable.fdatasync(self.userdata, args[0]),
            @backingInt(SYS.fchmod) => self.vtable.fchmod(self.userdata, args[0], args[1]),
            @backingInt(SYS.fchmodat) => self.vtable.fchmodat(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.fchmodat2) => self.vtable.fchmodat(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.fchown) => self.vtable.fchown(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.fchownat) => self.vtable.fchownat(self.userdata, args[0], args[1], args[2], args[3], args[4]),
            @backingInt(SYS.renameat2) => self.vtable.renameat2(self.userdata, args[0], args[1], args[2], args[3], args[4]),
            @backingInt(SYS.linkat) => self.vtable.linkat(self.userdata, args[0], args[1], args[2], args[3], args[4]),
            @backingInt(SYS.symlinkat) => self.vtable.symlinkat(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.utimensat) => self.vtable.utimensat(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.fallocate) => self.vtable.fallocate(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.close) => self.vtable.close(self.userdata, args[0]),
            @backingInt(SYS.lseek) => self.vtable.lseek(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.openat) => self.vtable.openat(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.faccessat) => self.vtable.faccessat(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.mkdirat) => self.vtable.mkdirat(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.unlinkat) => self.vtable.unlinkat(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.chdir) => self.vtable.chdir(self.userdata, args[0]),
            @backingInt(SYS.fchdir) => self.vtable.fchdir(self.userdata, args[0]),
            @backingInt(SYS.readlinkat) => self.vtable.readlinkat(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.newfstatat) => self.vtable.fstatat(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.fstat) => self.vtable.fstat(self.userdata, args[0], args[1]),
            @backingInt(SYS.statx) => self.vtable.statx(self.userdata, args[0], args[1], args[2], args[3], args[4]),
            @backingInt(SYS.getdents64) => self.vtable.getdents64(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.getcwd) => self.vtable.getcwd(self.userdata, args[0], args[1]),
            @backingInt(SYS.flock) => self.vtable.flock(self.userdata, args[0], args[1]),
            @backingInt(SYS.fcntl) => self.vtable.fcntl(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.ioctl) => self.vtable.ioctl(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.dup) => self.vtable.dup(self.userdata, args[0]),
            @backingInt(SYS.dup3) => self.vtable.dup3(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.pipe2) => self.vtable.pipe2(self.userdata, args[0], args[1]),
            @backingInt(SYS.mmap) => self.vtable.mmap(self.userdata, args[0], args[1], args[2], args[3], args[4], args[5]),
            @backingInt(SYS.munmap) => self.vtable.munmap(self.userdata, args[0], args[1]),
            @backingInt(SYS.mprotect) => self.vtable.mprotect(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.mremap) => self.vtable.mremap(self.userdata, args[0], args[1], args[2], args[3], args[4]),
            @backingInt(SYS.msync) => self.vtable.msync(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.mlock) => self.vtable.mlock(self.userdata, args[0], args[1]),
            @backingInt(SYS.madvise) => self.vtable.madvise(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.brk) => self.vtable.brk(self.userdata, args[0]),
            @backingInt(SYS.futex) => self.vtable.futex(self.userdata, args[0], args[1], args[2], args[3], args[4], args[5]),
            @backingInt(SYS.nanosleep) => self.vtable.nanosleep(self.userdata, args[0], args[1]),
            @backingInt(SYS.clock_nanosleep) => self.vtable.clock_nanosleep(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.clock_gettime) => self.vtable.clock_gettime(self.userdata, args[0], args[1]),
            @backingInt(SYS.clock_getres) => self.vtable.clock_getres(self.userdata, args[0], args[1]),
            @backingInt(SYS.sched_getaffinity) => self.vtable.sched_getaffinity(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.sched_setaffinity) => self.vtable.sched_setaffinity(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.sched_yield) => self.vtable.sched_yield(self.userdata),
            @backingInt(SYS.getpid) => self.vtable.getpid(self.userdata),
            @backingInt(SYS.getppid) => self.vtable.getppid(self.userdata),
            @backingInt(SYS.gettid) => self.vtable.gettid(self.userdata),
            @backingInt(SYS.getuid) => self.vtable.getuid(self.userdata),
            @backingInt(SYS.geteuid) => self.vtable.geteuid(self.userdata),
            @backingInt(SYS.getgid) => self.vtable.getgid(self.userdata),
            @backingInt(SYS.getegid) => self.vtable.getegid(self.userdata),
            @backingInt(SYS.set_tid_address) => self.vtable.set_tid_address(self.userdata, args[0]),
            @backingInt(SYS.set_robust_list) => self.vtable.set_robust_list(self.userdata, args[0], args[1]),
            @backingInt(SYS.get_robust_list) => self.vtable.get_robust_list(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.rt_sigaction) => self.vtable.rt_sigaction(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.rt_sigprocmask) => self.vtable.rt_sigprocmask(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.sigaltstack) => self.vtable.sigaltstack(self.userdata, args[0], args[1]),
            @backingInt(SYS.rt_sigreturn) => self.vtable.rt_sigreturn(self.userdata),
            @backingInt(SYS.rt_sigsuspend) => self.vtable.rt_sigsuspend(self.userdata, args[0], args[1]),
            @backingInt(SYS.kill) => self.vtable.kill(self.userdata, args[0], args[1]),
            @backingInt(SYS.tkill) => self.vtable.tkill(self.userdata, args[0], args[1]),
            @backingInt(SYS.tgkill) => self.vtable.tgkill(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.prctl) => self.vtable.prctl(self.userdata, args[0], args[1], args[2], args[3], args[4]),
            @backingInt(SYS.setpgid) => self.vtable.setpgid(self.userdata, args[0], args[1]),
            @backingInt(SYS.getpgid) => self.vtable.getpgid(self.userdata, args[0]),
            @backingInt(SYS.getsid) => self.vtable.getsid(self.userdata, args[0]),
            @backingInt(SYS.setsid) => self.vtable.setsid(self.userdata),
            @backingInt(SYS.prlimit64) => self.vtable.prlimit64(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.getrandom) => self.vtable.getrandom(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.rseq) => self.vtable.rseq(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.uname) => self.vtable.uname(self.userdata, args[0]),
            @backingInt(SYS.sysinfo) => self.vtable.sysinfo(self.userdata, args[0]),
            @backingInt(SYS.clone) => self.vtable.clone(self.userdata, args[0], args[1], args[2], args[3], args[4]),
            @backingInt(SYS.wait4) => self.vtable.wait4(self.userdata, args[0], args[1], args[2], args[3]),
            @backingInt(SYS.execve) => self.vtable.execve(self.userdata, args[0], args[1], args[2]),
            @backingInt(SYS.execveat) => self.vtable.execveat(self.userdata, args[0], args[1], args[2], args[3], args[4]),
            @backingInt(SYS.exit) => self.vtable.exit(self.userdata, args[0]),
            @backingInt(SYS.exit_group) => self.vtable.exit_group(self.userdata, args[0]),
            else => .{ .value = errno(Errno.NOSYS) },
        };
    }
};

/// errno encodes a Linux return value: the negative of an `Errno`.
pub fn errno(e: i64) u64 {
    return @bitCast(-e);
}

test "an unknown syscall reports ENOSYS" {
    // The dispatch switch ignores the vtable for a syscall it does not know;
    // an undefined vtable is therefore enough to check the fallback.
    var vtable: Service.VTable = undefined;
    const service = Service.init(null, &vtable);
    const r = service.call(0xffff_fffe, .{ 0, 0, 0, 0, 0, 0 });
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -Errno.NOSYS))), r.value);
}

test "the syscall table has the target's numbering" {
    switch (builtin.cpu.arch) {
        .riscv64 => {
            // A few anchors from `asm-generic/unistd.h`.
            try std.testing.expectEqual(@as(usize, 63), @backingInt(SYS.read));
            try std.testing.expectEqual(@as(usize, 64), @backingInt(SYS.write));
            try std.testing.expectEqual(@as(usize, 98), @backingInt(SYS.futex));
            try std.testing.expectEqual(@as(usize, 113), @backingInt(SYS.clock_gettime));
            try std.testing.expectEqual(@as(usize, 220), @backingInt(SYS.clone));
            try std.testing.expectEqual(@as(usize, 222), @backingInt(SYS.mmap));
            try std.testing.expectEqual(@as(usize, 258), @backingInt(SYS.riscv_hwprobe));
        },
        .x86_64 => {
            try std.testing.expectEqual(@as(usize, 0), @backingInt(SYS.read));
            try std.testing.expectEqual(@as(usize, 1), @backingInt(SYS.write));
            try std.testing.expectEqual(@as(usize, 202), @backingInt(SYS.futex));
            try std.testing.expectEqual(@as(usize, 228), @backingInt(SYS.clock_gettime));
            try std.testing.expectEqual(@as(usize, 56), @backingInt(SYS.clone));
            try std.testing.expectEqual(@as(usize, 9), @backingInt(SYS.mmap));
        },
        else => {},
    }
}
