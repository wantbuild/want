//! proc spawns and waits for the host helper processes the sandbox runs: QEMU
//! for the usermode driver and, through the vm executor, QEMU's machine
//! guests. It is the `vm.amd64` executor's process plumbing, shared so the two
//! usermode paths do not each carry a copy.
//!
//! The child leads its own process group (so `Ctx.kill_pgid` can kill it and
//! everything it spawned) and dies with this process through
//! `PR_SET_PDEATHSIG`, so an early want exit never leaves a guest running.

const std = @import("std");
const linux = std.os.linux;

/// Proc is a child process started by `spawnChild`: its pid is also its process
/// group id, because the child leads its own group.
pub const Proc = struct {
    pid: linux.pid_t,

    /// wait waits for the child to exit and returns its Term. It goes through
    /// the Io runtime's async child wait (zio's io_uring waitid), so it does
    /// not block the runtime thread and a cancelled job interrupts it; the
    /// child is killed by the job's cancellation path (kill_pgid) or dies with
    /// this process through the child's PR_SET_PDEATHSIG.
    pub fn wait(self: Proc, io: std.Io) !std.process.Child.Term {
        var child: std.process.Child = .{
            .id = self.pid,
            .thread_handle = {},
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        };
        return child.wait(io);
    }
};

/// spawnChild starts `argv` as a child process whose stdin is /dev/null, whose
/// stdout and stderr are the given files, and which leads its own process
/// group. On any failure up to and including the exec, the child is reaped
/// before the error is returned, so no zombie is left behind.
///
/// WORKAROUND(std-spawn-reap): this exists only because std.process.spawn
/// (std.Io.Threaded.processSpawnPosix) forks the child and reports its
/// pre-exec error without a waitpid, so a spawn that fails before exec — a
/// missing QEMU, or an exec that fails under memory pressure — leaves a
/// zombie until want exits. Delete this helper and go back to
/// std.process.spawn once the runtime we spawn through reaps the child on a
/// failed spawn: zio carries the fix (processSpawnImpl in
/// zig-pkg/zio-*/src/io.zig has a TODO to implement its own fork+exec
/// wrapper), and the std error path is the underlying bug.
pub fn spawnChild(
    io: std.Io,
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    stdout: std.Io.File,
    stderr: std.Io.File,
) !Proc {
    // execve's argv is NUL-terminated, so an embedded NUL would silently
    // truncate an argument (a name, path, or flag). Reject it up front rather
    // than exec a mangled argv.
    if (argv.len == 0 or argv[0].len == 0) return error.InvalidArg;
    for (argv) |arg| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArg;
    }

    // Marshal everything the child needs before the fork: between fork and
    // exec the child may only run async-signal-safe code, and it must not
    // allocate (the allocator may be a libc allocator). Reject embedded NULs
    // before they can silently truncate an argument at execve.
    const argv_z = try alloc.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |arg, i| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArgument;
        argv_z[i] = (try alloc.dupeSentinel(u8, arg, 0)).ptr;
    }

    const devnull = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .read_write });
    defer devnull.close(io);

    // The child writes its errno here when it fails before (or at) the exec.
    // CLOEXEC makes a successful exec close the write end, which the parent
    // reads as EOF.
    var err_pipe: [2]linux.fd_t = undefined;
    switch (linux.errno(linux.pipe2(&err_pipe, .{ .CLOEXEC = true }))) {
        .SUCCESS => {},
        else => |e| return errnoError(e),
    }

    const rc = linux.fork();
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| {
            _ = linux.close(err_pipe[0]);
            _ = linux.close(err_pipe[1]);
            return errnoError(e);
        },
    }
    if (rc == 0) {
        // Child: no allocation, no std.Io, and no cleanup that could run on
        // the way out — just the stdio/exec sequence and an exit.
        _ = linux.close(err_pipe[0]);
        var err = dupStdio(devnull.handle, 0);
        if (err == .SUCCESS) err = dupStdio(stdout.handle, 1);
        if (err == .SUCCESS) err = dupStdio(stderr.handle, 2);
        if (err == .SUCCESS) err = linux.errno(linux.setpgid(0, 0));
        // Die if the parent (want) dies, on every exit path, not only the
        // job's cancellation path: ctrl-c, a crash, or any early exit must
        // never leave QEMU running.
        if (err == .SUCCESS) err = linux.errno(linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0));
        if (err == .SUCCESS) err = linux.errno(linux.execve(argv_z[0].?, @ptrCast(argv_z.ptr), @ptrCast(std.c.environ)));
        const code: [2]u8 = @bitCast(@backingInt(err));
        _ = linux.write(err_pipe[1], &code, code.len);
        linux.exit(127);
    }

    _ = linux.close(err_pipe[1]);
    const child_pid: linux.pid_t = @intCast(rc);
    var err_buf: [2]u8 = undefined;
    var got: usize = 0;
    while (got < err_buf.len) {
        const n = linux.read(err_pipe[0], err_buf[got..].ptr, err_buf.len - got);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) break; // Exec succeeded: the CLOEXEC write end closed.
                got += n;
            },
            .INTR => continue,
            // An unreadable pipe leaves the child's fate unknown; treat it as
            // a successful exec (Proc.wait then reaps it) rather than guess.
            else => break,
        }
    }
    _ = linux.close(err_pipe[0]);
    if (got == err_buf.len) {
        // The child failed before exec: reap it, then report the errno it
        // sent, under the name std.process.spawn would have used.
        var status: i32 = 0;
        _ = linux.waitpid(child_pid, &status, 0);
        const err: u16 = @bitCast(err_buf);
        return errnoError(@fromBackingInt(@intCast(err)));
    }
    return .{ .pid = child_pid };
}

/// spawnFork forks a child that runs `childMain(ctx)` and exits with its return
/// code, without exec. The child leads its own process group and dies with
/// this process through PR_SET_PDEATHSIG, like spawnChild. `childMain` must be
/// async-signal-safe (no allocation, no std.Io, raw syscalls only): it runs
/// after fork in a multithreaded process. The parent also sets the child's
/// process group before returning so cancellation cannot race the child's own
/// setpgid.
pub fn spawnFork(io: std.Io, ctx: anytype, comptime childMain: fn (@TypeOf(ctx)) u8) !Proc {
    _ = io;
    const rc = linux.fork();
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| return errnoError(e),
    }
    if (rc == 0) {
        var err = linux.errno(linux.setpgid(0, 0));
        if (err == .SUCCESS) err = linux.errno(linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0));
        const code: u8 = if (err != .SUCCESS) 127 else childMain(ctx);
        linux.exit_group(code);
    }
    const child_pid: linux.pid_t = @intCast(rc);
    _ = linux.setpgid(child_pid, child_pid);
    return .{ .pid = child_pid };
}

/// dupStdio makes `new` a copy of `old`, clearing CLOEXEC on the copy so it
/// survives the exec. dup2 is a no-op when the numbers already match (and
/// would leave CLOEXEC set), so that case clears the flag directly.
fn dupStdio(old: linux.fd_t, new: linux.fd_t) std.posix.E {
    if (old == new) {
        const rc = linux.fcntl(old, linux.F.GETFD, 0);
        const err = linux.errno(rc);
        if (err != .SUCCESS) return err;
        return linux.errno(linux.fcntl(old, linux.F.SETFD, rc & ~@as(usize, linux.FD_CLOEXEC)));
    }
    return linux.errno(linux.dup2(old, new));
}

/// errnoError maps a raw syscall errno to the error it stands for, using the
/// name std.process.SpawnError would have produced where one exists.
fn errnoError(e: std.posix.E) anyerror {
    return switch (e) {
        .NOENT => error.FileNotFound,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .NOMEM, .AGAIN => error.SystemResources,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        else => error.Unexpected,
    };
}
