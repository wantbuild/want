//! A user-mode sandbox.
//!
//! `Sandbox` runs a guest program as a child process and traces it with
//! `ptrace(2)`. Every syscall the guest makes is delivered to a `Handler`
//! before the kernel executes it. The handler can read and rewrite the guest's
//! memory, let the syscall proceed unchanged, or emulate it by returning a
//! result (the kernel syscall is skipped and the guest receives that value).
//!
//! A guest runs in one of two modes:
//!
//!   * exec mode (`options.argv`): the child `execve`s a host program.
//!   * image mode (`options.umi`): the child maps a `Umi`'s memory regions
//!     itself and the tracer points its pc/sp at the image entry and stack.
//!     There is no `execve`, because `execve` replaces the address space and
//!     would discard the image.
//!
//! Before the guest starts, the child unshares every namespace it can
//! (`user`, `mount`, `net`, `ipc`, `uts`, `cgroup`, `pid`), maps itself to root
//! inside the new user namespace, makes the mount tree private, and gives
//! itself a fresh `/proc`. The guest therefore has no network, no SysV IPC,
//! cannot see or signal host processes, and its only channel out is the
//! syscalls the tracer services.
//!
//! This is a proof of concept, not a full Linux API emulation. A syscall the
//! handler does not care about runs normally against the guest's (now isolated)
//! kernel view. The register set and hooks live in `amd64.zig`, `arm64.zig`,
//! and `riscv.zig`; only x86_64 has been exercised. A UMI's initial stack is
//! mapped but not populated (`argc`/`argv`/auxv), and image-mode regions are
//! real mappings rather than handler-backed memory.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const linux = std.os.linux;

/// arch selects the register set and hooks for the host. The sandbox can only
/// run guests for the architecture it was built for.
const arch = switch (builtin.cpu.arch) {
    .x86_64 => @import("amd64.zig"),
    .aarch64, .aarch64_be => @import("arm64.zig"),
    .riscv64 => @import("riscv.zig"),
    else => @compileError("sandbox: unsupported architecture"),
};

/// Regs is the tracee register set for the host architecture.
pub const Regs = arch.Regs;

/// Umi is the user-mode image a guest can be started from.
pub const UMI = arch.UMI;

/// Page size assumed for rounding region lengths. It is 4 KiB on x86_64,
/// aarch64, and riscv64.
const page_size = 4096;

/// The kernel's `struct ptrace_syscall_info` (Linux 5.3+), returned by
/// `PTRACE_GET_SYSCALL_INFO`. It tells us whether a syscall-stop is the entry
/// or the exit of a syscall, which `ptrace` otherwise leaves ambiguous.
const SyscallInfo = extern struct {
    op: u8,
    pad: [3]u8,
    arch: u32,
    instruction_pointer: u64,
    stack_pointer: u64,
    data: extern union {
        entry: extern struct {
            nr: u64,
            args: [6]u64,
        },
        exit: extern struct {
            rval: i64,
            is_error: u8,
            pad: [7]u8,
        },
        seccomp: extern struct {
            nr: u64,
            args: [6]u64,
            ret_data: u32,
        },
    },

    const NONE: u8 = 0;
    const ENTRY: u8 = 1;
    const EXIT: u8 = 2;
    const SECCOMP: u8 = 3;
};

/// Sandbox owns a traced guest process.
pub const Sandbox = struct {
    pid: posix.pid_t,
    handler: Handler,
    /// The guest's exit status once `run` has returned.
    term: ?std.process.Child.Term = null,
    /// Set by `run`; makes `teardown` a no-op after an orderly exit.
    reaped: bool = false,
    /// An emulated syscall's result, applied at the syscall-exit stop.
    pending_result: ?usize = null,

    /// Options describe the guest to run and how its stdio is wired. Exactly
    /// one of `argv` (exec mode) or `umi` (image mode) must be set.
    pub const Options = struct {
        /// Exec mode: the guest's argv. `argv[0]` is also the executable path
        /// passed to `execve`; no `PATH` search is performed, so it must be a
        /// path.
        argv: []const [:0]const u8 = &.{},
        /// Image mode: the memory image to run directly instead of exec'ing.
        umi: ?UMI = null,
        /// Fds installed as the guest's standard streams. The sandbox takes
        /// ownership of each fd and closes it in the parent after the spawn;
        /// the child keeps its copy (and `dup2` to 0/1/2 clears `CLOEXEC`).
        stdin: ?posix.fd_t = null,
        stdout: ?posix.fd_t = null,
        stderr: ?posix.fd_t = null,
    };

    /// init spawns the guest in new namespaces, stopped under `ptrace`, waits
    /// for its initial stop, enables syscall tracing, and in image mode points
    /// it at the image entry. The guest does not run until `run` is called.
    ///
    /// Returns `error.NamespacesUnavailable` when the kernel refuses to create
    /// the new namespaces (for example an unprivileged user namespace is not
    /// permitted); callers on such hosts cannot use the sandbox.
    pub fn init(options: Options, handler: Handler) !Sandbox {
        if (options.umi) |_| {
            if (options.argv.len != 0) return error.AmbiguousGuest;
        } else {
            if (options.argv.len == 0) return error.EmptyArgv;
            // The exec argv is built on this stack frame; the child gets its
            // own copy at spawn time, so it stays valid in the child after
            // init returns.
            if (options.argv.len + 1 > max_argv) return error.TooManyArgs;
        }

        var argv_buf: [max_argv]?[*:0]const u8 = undefined;
        for (options.argv, 0..) |arg, i| argv_buf[i] = arg.ptr;
        argv_buf[options.argv.len] = null;
        const argv: [*:null]const ?[*:0]const u8 = argv_buf[0..options.argv.len :null].ptr;

        // An empty environment. A guest that needs environment variables is
        // out of scope for the proof of concept.
        const envp_buf = [_:null]?[*:0]const u8{};
        const envp: [*:null]const ?[*:0]const u8 = @ptrCast(&envp_buf);

        // The uid/gid the child maps itself from inside the new user namespace.
        // They are read before the spawn and inherited by the child.
        const outer_uid = linux.getuid();
        const outer_gid = linux.getgid();

        // A single clone(2) creates the child directly in every namespace, with
        // the exit signal in the low byte. A null child stack makes it
        // fork-like. CLONE_NEWUSER is what makes the other namespaces grantable
        // to an unprivileged caller.
        const flags: usize = linux.CLONE.NEWUSER |
            linux.CLONE.NEWNS |
            linux.CLONE.NEWNET |
            linux.CLONE.NEWIPC |
            linux.CLONE.NEWUTS |
            linux.CLONE.NEWCGROUP |
            linux.CLONE.NEWPID |
            @backingInt(posix.SIG.CHLD);
        const rc = linux.syscall5(.clone, flags, 0, 0, 0, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .PERM, .ACCES, .NOSYS => return error.NamespacesUnavailable,
            .AGAIN, .NOMEM => return error.SystemResources,
            else => return error.ForkFailed,
        }
        const pid: posix.pid_t = @intCast(rc);

        if (pid == 0) childMain(options, argv, envp, outer_uid, outer_gid);
        errdefer killAndReap(pid);

        // Parent: the child has its own copies of the stdio fds now.
        if (options.stdin) |fd| _ = linux.close(fd);
        if (options.stdout) |fd| _ = linux.close(fd);
        if (options.stderr) |fd| _ = linux.close(fd);

        // The guest starts with `PTRACE_TRACEME` followed by a self-`SIGSTOP`,
        // so this wait returns in a signal-delivery-stop with the guest parked
        // before it runs any guest instruction.
        var status: i32 = 0;
        while (true) {
            const w = linux.waitpid(pid, &status, 0);
            switch (linux.errno(w)) {
                .SUCCESS => break,
                .INTR => continue,
                else => return error.WaitFailed,
            }
        }
        if (!linux.W.IFSTOPPED(@intCast(status))) return error.GuestDidNotStop;

        // Make syscall-stops distinguishable from an ordinary SIGTRAP.
        _ = try ptrace(linux.PTRACE.SETOPTIONS, pid, 0, linux.PTRACE.O.TRACESYSGOOD);

        if (options.umi) |umi| {
            var regs: Regs = undefined;
            _ = try ptrace(linux.PTRACE.GETREGS, pid, 0, @intFromPtr(&regs));
            arch.setEntry(&regs, umi.entry, umi.stack);
            _ = try ptrace(linux.PTRACE.SETREGS, pid, 0, @intFromPtr(&regs));
        }

        return .{ .pid = pid, .handler = handler };
    }

    /// run resumes the guest and services its syscalls until it exits. It
    /// returns after the guest terminates; the outcome is in `term`.
    pub fn run(self: *Sandbox) !void {
        // A signal to deliver on the next resume. The initial resume suppresses
        // the guest's self-`SIGSTOP`, which is what releases it into its first
        // instruction (or `execve`).
        var deliver: usize = 0;
        while (true) {
            _ = try ptrace(linux.PTRACE.SYSCALL, self.pid, 0, deliver);
            deliver = 0;

            var status: i32 = 0;
            const w = linux.waitpid(self.pid, &status, 0);
            switch (linux.errno(w)) {
                .SUCCESS => {},
                .INTR => continue,
                .CHILD => {
                    self.reaped = true;
                    self.term = .{ .unknown = 0 };
                    return;
                },
                else => return error.WaitFailed,
            }

            const st: u32 = @intCast(status);
            if (linux.W.IFEXITED(st)) {
                self.reaped = true;
                self.term = .{ .exited = linux.W.EXITSTATUS(st) };
                return;
            }
            if (linux.W.IFSIGNALED(st)) {
                self.reaped = true;
                self.term = .{ .signal = linux.W.TERMSIG(st) };
                return;
            }
            if (!linux.W.IFSTOPPED(st)) {
                self.reaped = true;
                self.term = .{ .unknown = st };
                return;
            }

            const sig = linux.W.STOPSIG(st);
            if (@backingInt(sig) == (@backingInt(posix.SIG.TRAP) | 0x80)) {
                try self.serviceSyscall();
            } else if (sig == .TRAP) {
                // A ptrace event stop (the trap after a successful execve).
            } else if (sig == .STOP) {
                // A group-stop; do not redeliver the SIGSTOP.
            } else {
                // A real signal (SIGSEGV, ...) for the guest.
                deliver = @backingInt(sig);
            }
        }
    }

    /// teardown kills and reaps the guest. It is a no-op after `run` returned
    /// an exit status, so it is safe to call unconditionally.
    pub fn teardown(self: *Sandbox) void {
        if (self.reaped) return;
        killAndReap(self.pid);
        self.reaped = true;
    }

    /// serviceSyscall handles one syscall-stop: it reports syscall entries to
    /// the handler and applies emulation on the corresponding exit.
    fn serviceSyscall(self: *Sandbox) !void {
        var info: SyscallInfo = undefined;
        _ = ptrace(
            linux.PTRACE.GET_SYSCALL_INFO,
            self.pid,
            @sizeOf(SyscallInfo),
            @intFromPtr(&info),
        ) catch return;

        switch (info.op) {
            SyscallInfo.ENTRY => {
                const args = info.data.entry.args;
                const action = self.handler.callback(
                    self.handler.ctx,
                    @intCast(info.data.entry.nr),
                    .{ .pid = self.pid },
                    args,
                );
                switch (action) {
                    .proceed => {},
                    .result => |value| {
                        self.pending_result = value;
                        if (arch.skip_request) |request| {
                            _ = try ptrace(request, self.pid, 0, @bitCast(@as(isize, -1)));
                        } else {
                            var regs: Regs = undefined;
                            _ = try ptrace(linux.PTRACE.GETREGS, self.pid, 0, @intFromPtr(&regs));
                            // Mark the syscall skipped; the real result is
                            // written over the kernel's placeholder at exit.
                            arch.neutralize(&regs);
                            arch.setReturn(&regs, value);
                            _ = try ptrace(linux.PTRACE.SETREGS, self.pid, 0, @intFromPtr(&regs));
                        }
                    },
                }
            },
            SyscallInfo.EXIT => {
                if (self.pending_result) |value| {
                    self.pending_result = null;
                    var regs: Regs = undefined;
                    _ = try ptrace(linux.PTRACE.GETREGS, self.pid, 0, @intFromPtr(&regs));
                    arch.setReturn(&regs, value);
                    _ = try ptrace(linux.PTRACE.SETREGS, self.pid, 0, @intFromPtr(&regs));
                }
            },
            else => {},
        }
    }
};

/// The maximum number of argv entries `init` accepts. Keeping the array on the
/// stack avoids allocating between spawn and exec.
const max_argv = 64;

/// killAndReap force-kills and reaps a guest, ignoring an already-reaped child.
fn killAndReap(pid: posix.pid_t) void {
    _ = linux.kill(pid, .KILL);
    var status: i32 = 0;
    while (true) {
        const w = linux.waitpid(pid, &status, 0);
        switch (linux.errno(w)) {
            .SUCCESS, .CHILD => break,
            .INTR => continue,
            else => break,
        }
    }
}

fn childMain(
    options: Sandbox.Options,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    outer_uid: u32,
    outer_gid: u32,
) noreturn {
    // The clone already put us in the new namespaces. Map root inside the user
    // namespace to the uid/gid we came from so file permissions work; without
    // this the process is the overflow id and writes into its own memory fail.
    mapRoot(outer_uid, outer_gid) catch linux.exit(124);
    // Stop mounts from propagating back to the host and give the new pid
    // namespace a /proc that no longer lists host processes.
    harden() catch {};
    // Image mode maps its regions here, in the guest's own address space. The
    // tracer points us at the entry before releasing us.
    if (options.umi) |umi| mapUmi(umi) catch linux.exit(125);

    const rc = linux.ptrace(linux.PTRACE.TRACEME, 0, 0, 0, 0);
    if (linux.errno(rc) != .SUCCESS) linux.exit(126);

    // Park here so the parent can set ptrace options (and, in image mode, the
    // entry point) before we run.
    _ = linux.kill(linux.getpid(), .STOP);

    if (options.umi != null) linux.exit(128); // unreachable: the tracer set pc

    if (options.stdin) |fd| _ = linux.dup2(fd, linux.STDIN_FILENO);
    if (options.stdout) |fd| _ = linux.dup2(fd, linux.STDOUT_FILENO);
    if (options.stderr) |fd| _ = linux.dup2(fd, linux.STDERR_FILENO);

    _ = linux.execve(options.argv[0].ptr, argv, envp);
    linux.exit(127);
}

/// mapUmi maps every image region into the calling (child) address space and
/// copies its contents, then maps the stack.
fn mapUmi(umi: UMI) !void {
    for (umi.regions) |r| {
        const len = std.mem.alignForward(usize, @max(r.contents.len, 1), page_size);
        // Map writable so the contents can be copied in, then apply the
        // region's real protection.
        const addr = linux.mmap(
            @ptrFromInt(r.addr),
            len,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true },
            -1,
            0,
        );
        if (linux.errno(addr) != .SUCCESS) return error.MmapFailed;
        if (r.contents.len > 0) {
            const dst: [*]u8 = @ptrFromInt(r.addr);
            @memcpy(dst[0..r.contents.len], r.contents);
        }
        const prot = linux.PROT{
            .READ = r.perm.read,
            .WRITE = r.perm.write,
            .EXEC = r.perm.execute,
        };
        const pr = linux.mprotect(@ptrFromInt(r.addr), len, prot);
        if (linux.errno(pr) != .SUCCESS) return error.MprotectFailed;
    }

    if (umi.stack_size != 0) {
        const base = umi.stack - umi.stack_size;
        const sr = linux.mmap(
            @ptrFromInt(base),
            umi.stack_size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true },
            -1,
            0,
        );
        if (linux.errno(sr) != .SUCCESS) return error.MmapFailed;
    }
}

/// mapRoot writes `0 <outer> 1` into the new user namespace's uid and gid maps
/// so the guest runs as root there but as its real user on the host.
fn mapRoot(outer_uid: u32, outer_gid: u32) !void {
    var uid_buf: [64]u8 = undefined;
    const uid_line = std.fmt.bufPrint(&uid_buf, "0 {d} 1\n", .{outer_uid}) catch return error.MapFailed;
    try writeProc("/proc/self/uid_map", uid_line);

    // Writing gid_map requires setgroups to be denied first.
    try writeProc("/proc/self/setgroups", "deny");

    var gid_buf: [64]u8 = undefined;
    const gid_line = std.fmt.bufPrint(&gid_buf, "0 {d} 1\n", .{outer_gid}) catch return error.MapFailed;
    try writeProc("/proc/self/gid_map", gid_line);
}

/// harden makes the mount tree private and mounts a fresh procfs over the old
/// one. The procfs mount is best-effort: if the kernel refuses, the guest keeps
/// the host's /proc rather than losing it entirely.
fn harden() !void {
    const rc = linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0);
    if (linux.errno(rc) != .SUCCESS) return error.MountFailed;
    _ = linux.mount("proc", "/proc", "proc", 0, 0);
}

/// writeProc writes `data` to a /proc control file opened write-only.
fn writeProc(path: [*:0]const u8, data: []const u8) !void {
    const fd = linux.open(path, .{ .ACCMODE = .WRONLY }, 0);
    if (linux.errno(fd) != .SUCCESS) return error.WriteFailed;
    defer _ = linux.close(@intCast(fd));

    var off: usize = 0;
    while (off < data.len) {
        const w = linux.write(@intCast(fd), data[off..].ptr, data.len - off);
        if (linux.errno(w) != .SUCCESS) return error.WriteFailed;
        if (w == 0) return error.WriteFailed;
        off += w;
    }
}

/// Handler receives the guest's syscalls.
pub const Handler = struct {
    /// Passed back to `callback`; lets a handler keep per-sandbox state without
    /// globals.
    ctx: ?*anyopaque = null,

    /// callback is invoked at every syscall entry, before the kernel runs it.
    callback: *const fn (
        ctx: ?*anyopaque,
        syscall_number: u32,
        mem: GuestMemory,
        args: [6]u64,
    ) Action,

    pub const Action = union(enum) {
        /// Run the syscall normally.
        proceed,
        /// Skip the kernel syscall and return this value to the guest.
        result: usize,
    };

    /// GuestMemory reads and writes the traced guest's address space through
    /// `PTRACE_PEEKDATA`/`PTRACE_POKEDATA`.
    pub const GuestMemory = struct {
        pid: posix.pid_t,

        pub fn read(self: GuestMemory, addr: usize, buf: []u8) !void {
            var off: usize = 0;
            const word_bytes = @sizeOf(usize);
            while (off < buf.len) {
                const a = addr + off;
                const aligned = a & ~@as(usize, word_bytes - 1);
                const word = try peek(self.pid, aligned);
                const bytes: [word_bytes]u8 = @bitCast(word);
                const start = a - aligned;
                const n = @min(buf.len - off, word_bytes - start);
                @memcpy(buf[off .. off + n], bytes[start .. start + n]);
                off += n;
            }
        }

        pub fn write(self: GuestMemory, addr: usize, buf: []const u8) !void {
            var off: usize = 0;
            const word_bytes = @sizeOf(usize);
            while (off < buf.len) {
                const a = addr + off;
                const aligned = a & ~@as(usize, word_bytes - 1);
                var bytes: [word_bytes]u8 = @bitCast(try peek(self.pid, aligned));
                const start = a - aligned;
                const n = @min(buf.len - off, word_bytes - start);
                @memcpy(bytes[start .. start + n], buf[off .. off + n]);
                try poke(self.pid, aligned, @bitCast(bytes));
                off += n;
            }
        }
    };
};

fn ptrace(request: u32, pid: posix.pid_t, addr: usize, data: usize) !usize {
    const rc = linux.ptrace(request, pid, addr, data, 0);
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        else => error.PtraceFailed,
    };
}

fn peek(pid: posix.pid_t, addr: usize) !usize {
    // The kernel writes the word through the `data` pointer; the syscall's
    // return value only reports success.
    var word: usize = 0;
    _ = try ptrace(linux.PTRACE.PEEKDATA, pid, addr, @intFromPtr(&word));
    return word;
}

fn poke(pid: posix.pid_t, addr: usize, word: usize) !void {
    _ = try ptrace(linux.PTRACE.POKEDATA, pid, addr, word);
}

test {
    _ = @import("sandbox_test.zig");
}
