const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const config = @import("config.zig");

const ContainerConfig = config.ContainerConfig;

const shim_binary = @import("embedded").want_shim;

pub const FDConfig = union(enum) {
    /// host is a host file descriptor number to place at this container slot.
    /// For slots 0/1/2, spawn arranges for the shim's stdio to come from this
    /// fd (inherit if the number equals the slot, dup2 otherwise). For slots
    /// >=3 the fd survives at its own host number (no remap to the slot index).
    host: i32,
    closed, // TODO: remove this
    file: std.Io.File,
    /// empty is an open, empty stream (/dev/null), for runtimes that require
    /// standard descriptors to be open rather than closed.
    empty,
};

/// Main is the executable the container's init process runs: either the
/// payload's bytes (spawn copies them into an anonymous memfd — the original
/// behavior), or an absolute path of an executable already within the
/// container root (exec'd by the shim after chroot, so /proc/self/exe names
/// a real, openable file).
pub const Main = union(enum) {
    memfd: []const u8,
    path: []const u8,
};

pub const SpawnConfig = struct {
    /// main is what the container's init process executes.
    main: Main,
    args: []const []const u8,
    env: []const []const u8,
    /// root is where the containers rootfs will go.
    /// it must be empty, when the shim reads it.
    root: std.Io.Dir,
    mounts: []const config.MountConfig,
    network: []const config.NetworkConfig,
    /// wd is the container's working directory, applied by the shim after
    /// chroot and all mounts, before exec'ing the main process.
    wd: []const u8,
    /// fds is the authoritative, positional table of what the container sees.
    /// fds[0] is the container's stdin, fds[1] stdout, fds[2] stderr.
    /// Slots >=3 become extra container fds (kept at their host fd number).
    /// Missing slots (len < 3) default to .closed.
    /// Slot `main` is reserved for the payload; spawn() picks the lowest free
    /// slot >= 3 whose entry is .closed (or beyond fds.len).
    fds: []const FDConfig,
    /// gate_fd is an inherited pipe read end the shim blocks on before forking
    /// the container init, so the init always inherits the memory cgroup the
    /// spawner set up. null means no gate.
    gate_fd: ?i32 = null,
};

pub fn spawn(io: std.Io, alloc: std.mem.Allocator, cfg: SpawnConfig) !std.process.Child {
    // Resolve the container stdio from the positional fds table. Missing slots
    // (len < 3) default to .closed.
    const stdio: struct { stdin: std.process.SpawnOptions.StdIo, stdout: std.process.SpawnOptions.StdIo, stderr: std.process.SpawnOptions.StdIo } = .{
        .stdin = fdConfigToStdIo(cfg.fds, 0),
        .stdout = fdConfigToStdIo(cfg.fds, 1),
        .stderr = fdConfigToStdIo(cfg.fds, 2),
    };

    // Pick the main payload slot: the lowest n >= 3 whose container entry is
    // free (or beyond fds.len) and whose host fd number is unused. The host
    // check matters: the fds table says what the *container* sees, but the
    // payload memfd is moved onto this host fd before the fork, and the host
    // process has fds of its own (the io runtime's rings, LMDB, log files)
    // that the container contract says nothing about. Moving the payload onto
    // one of those closes it for the whole spawn window: a runtime ring
    // replaced by a memfd fails io_uring_enter with EOPNOTSUPP, and a
    // completion submitted in that window is lost. We never reuse a
    // non-closed slot claimed by the caller so the positional fd-table
    // contract holds.
    const main_slot = blk: {
        var n: usize = 3;
        while (true) : (n += 1) {
            const declared_free = n >= cfg.fds.len or cfg.fds[n] == .closed;
            if (declared_free and hostFdFree(@intCast(n))) break :blk n;
        }
    };
    const main_fd: i32 = @intCast(main_slot);

    // Relocate any inherited/donor fd that already occupies the main slot so
    // the payload move does not clobber it. The shim memfd is created after
    // these fds are open, so it can never collide with them.
    var relocated = std.AutoHashMap(i32, i32).init(alloc);
    defer relocated.deinit();

    const shimFdFor = struct {
        fn get(rc: *std.AutoHashMap(i32, i32), fd: i32, main: i32) !i32 {
            if (fd == main) {
                if (rc.get(fd)) |existing| return existing;
                const new_fd = try dupFd(fd);
                closeFd(fd);
                try rc.put(fd, new_fd);
                return new_fd;
            }
            return fd;
        }
    }.get;

    // Build the shim keep-list (ContainerConfig.fds): the fd numbers the shim
    // must preserve through closeExtraFds so the payload inherits them. This
    // is a flat list of fd numbers, NOT positional.
    //
    // For slots 0/1/2, std.process.spawn places the value at that fileno in
    // the shim child (via dup2 for .file/.host, or inheritance when the host
    // number equals the slot), so the shim keeps fd i. For slots >=3,
    // std.process.spawn does nothing; the host fd survives at its own number
    // (.host -> n, .file -> file.handle), so we keep that number.
    var shim_fds = std.ArrayList(config.ShimFD).empty;
    defer shim_fds.deinit(alloc);

    for (cfg.fds, 0..) |fd_cfg, i| {
        const slot: i32 = @intCast(i);
        const keep: i32 = switch (fd_cfg) {
            .closed => continue,
            // std.process.spawn has already placed /dev/null at the stdio
            // slot (0/1/2) for a null stream; keep that fd.
            .empty => slot,
            // Slots 0/1/2: std.process.spawn places the value at fileno `slot`.
            // Slots >=3: no remap; the fd survives at its host number.
            .host => |n| if (i < 3) slot else n,
            .file => |f| if (i < 3) slot else f.handle,
        };
        const shim_fd = try shimFdFor(&relocated, keep, main_fd);
        try shim_fds.append(alloc, shim_fd);
    }

    var mounts = std.ArrayList(config.MountConfig).empty;
    defer mounts.deinit(alloc);
    for (cfg.mounts) |mc| {
        switch (mc.src) {
            .seeded => |spfd| {
                const shim_fd = try shimFdFor(&relocated, @intCast(spfd), main_fd);
                try mounts.append(alloc, .{ .dst = mc.dst, .src = .{ .seeded = @intCast(shim_fd) } });
                // Keep the donor directory open in the shim until it is copied
                // and closed, so closeExtraFds does not reap it.
                try shim_fds.append(alloc, shim_fd);
            },
            .overlay => |oc| {
                const lower = try shimFdFor(&relocated, @intCast(oc.lower), main_fd);
                try shim_fds.append(alloc, lower);
                const upper: config.OverlayUpper = switch (oc.upper) {
                    .tmpfs => |n| .{ .tmpfs = n },
                    .dir => |fd| blk: {
                        const u = try shimFdFor(&relocated, @intCast(fd), main_fd);
                        try shim_fds.append(alloc, u);
                        break :blk .{ .dir = @intCast(u) };
                    },
                };
                try mounts.append(alloc, .{ .dst = mc.dst, .src = .{ .overlay = .{
                    .lower = @intCast(lower),
                    .upper = upper,
                } } });
                // Keep the layer directories open until the shim has mounted
                // the overlay; the shim closes them immediately after.
            },
            else => try mounts.append(alloc, mc),
        }
    }

    var networks = std.ArrayList(config.NetworkConfig).empty;
    defer networks.deinit(alloc);
    for (cfg.network) |net| {
        switch (net) {
            .tun => |tun| {
                // The SpawnConfig carries a host fd; remap it to a shim fd and
                // keep it open through closeExtraFds so the shim can send the
                // tun device fd back over it.
                const shim_fd = try shimFdFor(&relocated, @intCast(tun.fd), main_fd);
                try networks.append(alloc, .{ .tun = .{
                    .name = tun.name,
                    .fd = @intCast(shim_fd),
                    .ip = tun.ip,
                    .peer = tun.peer,
                    .netmask = tun.netmask,
                    .mtu = tun.mtu,
                } });
                try shim_fds.append(alloc, shim_fd);
            },
            else => try networks.append(alloc, net),
        }
    }

    // The main payload. The memfd variant copies the executable's bytes into
    // an anonymous memfd placed at main_fd (which must survive until the shim
    // child has been spawned, hence the function-scope restore). The path
    // variant needs no fd at all: the shim execs the file after chroot.
    var payload_restore: ?FdRestore = null;
    defer if (payload_restore) |r| r.restore();

    const main: config.Main = switch (cfg.main) {
        .memfd => |bytes| blk: {
            const payload_fd = try createExecutableMemfd("want-payload", bytes);
            errdefer closeFd(payload_fd);
            // Move the payload onto a host-free slot. The candidate check and
            // the move cannot be atomic: another thread can open the candidate
            // fd in between, and dup3 reports that race as EBUSY (Linux), so
            // advance to the next candidate and retry.
            var n: usize = main_slot;
            while (true) : (n += 1) {
                if (!hostFdFree(@intCast(n))) continue;
                payload_restore = replaceFd(payload_fd, @intCast(n)) catch |err| switch (err) {
                    error.ResourceBusy => continue,
                    else => |e| return e,
                };
                break :blk .{ .memfd = @intCast(n) };
            }
        },
        .path => |p| .{ .path = p },
    };

    // Relocate the gate fd if it collides with the payload slot; it is read by
    // the shim before the fork and closed there, and is deliberately NOT added
    // to the keep-list so closeExtraFds reaps it from the container.
    var gate_fd: config.ShimFD = -1;
    if (cfg.gate_fd) |g| gate_fd = @intCast(try shimFdFor(&relocated, g, main_fd));

    const container_cfg = ContainerConfig{
        .main = main,
        .args = cfg.args,
        .env = cfg.env,
        .mounts = mounts.items,
        .network = networks.items,
        .wd = cfg.wd,
        .fds = shim_fds.items,
        .gate_fd = gate_fd,
    };

    for (container_cfg.fds) |fd_num| {
        const flags = linux.fcntl(fd_num, linux.F.GETFD, 0);
        if (syscallErrno(flags) == .SUCCESS) {
            _ = linux.fcntl(fd_num, linux.F.SETFD, flags & ~@as(usize, linux.FD_CLOEXEC));
        }
    }

    const shim_fd = try createExecutableMemfd("want-shim", shim_binary);
    defer closeFd(shim_fd);

    var shim_path_buf: [64]u8 = undefined;
    const shim_path = try std.fmt.bufPrint(&shim_path_buf, "/proc/self/fd/{d}", .{shim_fd});

    var json_buf: std.Io.Writer.Allocating = .init(alloc);
    defer json_buf.deinit();
    try std.json.Stringify.value(container_cfg, .{}, &json_buf.writer);

    const argv = [_][]const u8{ shim_path, json_buf.written() };
    const spawned = try std.process.spawn(io, .{
        .argv = argv[0..],
        .cwd = .{ .dir = cfg.root },
        .stdin = stdio.stdin,
        .stdout = stdio.stdout,
        .stderr = stdio.stderr,
    });
    // The child holds its own copy of the gate read end now; drop the parent's.
    if (gate_fd >= 0) closeFd(gate_fd);
    return spawned;
}

/// cleanup removes the host directories named by `paths` (container scratch:
/// drives, output staging) through the shim's cleanup mode: a process that
/// enters the same user namespace mapping a container run gets, running as
/// mapped root. The caller may not be able to do this itself: with subordinate
/// ids mapped, files the container wrote are owned by the caller's subuids on
/// the host, and a directory they own denies the unprivileged caller entry.
pub fn cleanup(io: std.Io, alloc: std.mem.Allocator, paths: []const []const u8) !void {
    if (paths.len == 0) return;

    var json_buf: std.Io.Writer.Allocating = .init(alloc);
    defer json_buf.deinit();
    try std.json.Stringify.value(.{ .paths = paths }, .{}, &json_buf.writer);

    const shim_fd = try createExecutableMemfd("want-shim", shim_binary);
    defer closeFd(shim_fd);

    var shim_path_buf: [64]u8 = undefined;
    const shim_path = try std.fmt.bufPrint(&shim_path_buf, "/proc/self/fd/{d}", .{shim_fd});

    const argv = [_][]const u8{ shim_path, "-cleanup", json_buf.written() };
    var child = try std.process.spawn(io, .{
        .argv = argv[0..],
        .stdin = .ignore,
        .stdout = .ignore,
        // Tests call cleanup directly; the shim's error output must not land
        // on the test process's stderr (see DEV.md). Production keeps stderr
        // so a failed cleanup is still visible.
        .stderr = if (comptime builtin.is_test) .ignore else .inherit,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return error.CleanupFailed,
        else => return error.CleanupFailed,
    }
}

fn fdConfigToStdIo(fds: []const FDConfig, slot: usize) std.process.SpawnOptions.StdIo {
    if (slot >= fds.len) return .close;
    return switch (fds[slot]) {
        // When the host fd equals the slot, the child inherits it directly via
        // fork. Otherwise we wrap the raw fd so std.process.spawn dup2's it to
        // the slot in the shim child.
        .host => |n| if (n == @as(i32, @intCast(slot)))
            .inherit
        else
            .{ .file = .{ .handle = n, .flags = .{ .nonblocking = false } } },
        .closed => .close,
        .empty => .ignore,
        .file => |f| .{ .file = f },
    };
}

const FdRestore = struct {
    had_old: bool,
    backup_fd: i32,
    target_fd: i32,

    fn restore(self: FdRestore) void {
        if (self.had_old) {
            _ = linux.dup3(self.backup_fd, self.target_fd, 0);
            closeFd(self.backup_fd);
            return;
        }
        closeFd(self.target_fd);
    }
};

/// hostFdFree reports whether the host process has no file descriptor open at
/// `fd`. The container's fd table contract describes only the fds the shim
/// manages; the payload move must also avoid the host's own fds (the io
/// runtime's rings, LMDB, log files), which it would otherwise close for the
/// duration of the spawn.
fn hostFdFree(fd: i32) bool {
    return syscallErrno(linux.fcntl(fd, linux.F.GETFD, 0)) == .BADF;
}

fn replaceFd(payload_fd: i32, target_fd: i32) !FdRestore {
    if (payload_fd == target_fd) {
        return .{ .had_old = false, .backup_fd = -1, .target_fd = target_fd };
    }

    const backup_fd: i32 = backup: {
        const rc = linux.dup(target_fd);
        switch (syscallErrno(rc)) {
            .SUCCESS => break :backup @intCast(rc),
            .BADF => break :backup -1,
            else => |err| return errnoToError(err),
        }
    };

    try checkSyscall(linux.dup3(payload_fd, target_fd, 0));
    closeFd(payload_fd);

    return .{
        .had_old = backup_fd != -1,
        .backup_fd = backup_fd,
        .target_fd = target_fd,
    };
}

fn createExecutableMemfd(name: []const u8, content: []const u8) !i32 {
    const name_z = try std.heap.page_allocator.dupeSentinel(u8, name, 0);
    defer std.heap.page_allocator.free(name_z);

    const fd: i32 = fd: {
        const rc = linux.memfd_create(name_z.ptr, 0);
        try checkSyscall(rc);
        break :fd @intCast(rc);
    };
    errdefer closeFd(fd);

    try checkSyscall(linux.fchmod(fd, 0o700));
    try writeAll(fd, content);
    return fd;
}

fn writeAll(fd: i32, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const rc = linux.write(fd, bytes[offset..].ptr, bytes.len - offset);
        const err = syscallErrno(rc);
        switch (err) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) return error.WriteFailed;
                offset += n;
            },
            .INTR, .AGAIN => continue,
            else => return errnoToError(err),
        }
    }
}

fn closeFd(fd: i32) void {
    _ = linux.close(fd);
}

fn dupFd(fd: i32) !i32 {
    const rc = linux.dup(fd);
    try checkSyscall(rc);
    return @intCast(rc);
}

/// syscallErrno decodes the errno of a raw linux syscall return. Do not use
/// std.posix.errno for these: with libc linked it only recognizes -1 and
/// reports .SUCCESS for the kernel's raw -errno encodings, so a failed syscall
/// would look like a success (verified: -EBADF -> .SUCCESS under -lc).
fn syscallErrno(rc: usize) std.posix.E {
    if (rc <= std.math.maxInt(usize) - 4095) return .SUCCESS;
    const e: u16 = @intCast(-@as(isize, @bitCast(rc)));
    return @enumFromInt(e);
}

fn checkSyscall(rc: usize) !void {
    const err = syscallErrno(rc);
    if (err == .SUCCESS) return;
    return errnoToError(err);
}

fn errnoToError(code: std.posix.E) anyerror {
    return switch (code) {
        .PERM => error.PermissionDenied,
        .ACCES => error.AccessDenied,
        .NOENT => error.FileNotFound,
        .INVAL => error.InvalidArgument,
        .EXIST => error.PathAlreadyExists,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .NOSPC => error.NoSpaceLeft,
        .BUSY => error.ResourceBusy,
        .ROFS => error.ReadOnlyFileSystem,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOMEM => error.OutOfMemory,
        .TXTBSY => error.FileBusy,
        .AGAIN => error.ResourceLimitReached,
        .BADF => error.BadFileDescriptor,
        .IO => error.InputOutput,
        else => error.Unexpected,
    };
}
