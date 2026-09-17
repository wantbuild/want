const std = @import("std");
const linux = std.os.linux;
const config = @import("config.zig");

const ContainerConfig = config.ContainerConfig;
const MountConfig = config.MountConfig;

// this is the entrypoint for the container shim, that set's up
// namespaces and then execs the user process.
// args[1] should be valid JSON containiner the container config
pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    setupLifecycle();
    checkWorkingDirEmpty(io) catch |e| {
        std.debug.print("ERROR: working directory is not empty: {}\n", .{e});
        return e;
    };

    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) return error.InvalidArguments;

    const parsed = try std.json.parseFromSlice(ContainerConfig, alloc, args[1], .{});
    const cfg = parsed.value;
    try enterContainer(io, alloc, cfg);
}

/// setupLifecycle detaches the shim from the spawner's signal state so the
/// container's processes get default signal dispositions (spawned children
/// inherit the parent's signal mask, and a masked SIGINT/SIGTERM would make
/// the whole container ignore ^C), and ties the shim's life to its parent:
/// if the spawner (want) dies for any reason — including SIGKILL — the shim
/// is killed too, instead of leaking as an orphan alongside the container.
fn setupLifecycle() void {
    // Clear any inherited signal mask so default dispositions apply.
    const empty = std.posix.sigemptyset();
    std.posix.sigprocmask(std.posix.SIG.SETMASK, &empty, null);

    // Our own process group, so runtime-level kills (e.g. job cancellation)
    // target the shim and its container without touching the spawner.
    _ = linux.setpgid(0, 0);

    // Die when the spawner dies. PR_SET_PDEATHSIG persists across the exec
    // of the container's init, and the fork child re-arms it below so the
    // whole want -> shim -> container chain collapses from the top down.
    _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);
    // Fork/exec race: if the parent already died before the prctl took
    // effect we have been reparented — exit rather than leak.
    if (linux.getppid() == 1) linux.exit_group(1);
}

fn checkWorkingDirEmpty(io: std.Io) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterate();
    if (try iter.next(io)) |ent| {
        std.debug.print("found: {s}\n", .{ent.name});
        return error.WorkingDirectoryNotEmpty;
    }
}

pub fn enterContainer(io: std.Io, alloc: std.mem.Allocator, cfg: ContainerConfig) !void {
    try setupNamespaces(io);

    // The namespace setup's credential changes (setgid/setuid to map root)
    // cleared the PDEATHSIG armed at startup — re-arm it so the shim still
    // dies if want dies.
    _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);

    const pid = linux.fork();
    switch (std.posix.errno(pid)) {
        .SUCCESS => {
            const child_pid: linux.pid_t = @intCast(pid);
            if (child_pid > 0) {
                var status: i32 = 0;
                _ = linux.waitpid(child_pid, &status, 0);
                const status_u32: u32 = @bitCast(status);
                var exit_code: u8 = 1;
                if (std.posix.W.IFEXITED(status_u32)) {
                    exit_code = std.posix.W.EXITSTATUS(status_u32);
                }
                linux.exit_group(exit_code);
            }
            // The forked child becomes the container init: re-arm PDEATHSIG
            // (fork clears it) so the container dies if the shim dies. Must
            // happen after the namespace setup's credential changes (which
            // clear PDEATHSIG) and before any setup that can fail.
            _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);
        },
        else => return error.ForkFailed,
    }

    try closeExtraFds(io, cfg);

    const root = ".";
    try mountRootfsForConfig(io, alloc, root, cfg.mounts);

    try enterRoot(root);
    // now mount everything that needs to be after the container.
    try applyMountsAfterEnter(io, alloc, cfg.mounts);
    try setHostname("");

    try seedSeededMounts(io, cfg.mounts);

    try execFromFd(alloc, cfg);
    unreachable;
}

pub fn setHostname(hostname: []const u8) !void {
    const rc = linux.syscall2(
        .sethostname,
        @intFromPtr(hostname.ptr),
        hostname.len,
    );

    if (linux.errno(rc) != .SUCCESS)
        return error.SetHostnameFailed;
}

pub fn setupNamespaces(io: std.Io) !void {
    const outer_uid = linux.getuid();
    const outer_gid = linux.getgid();
    try unshareUserNamespace();
    try writeUserMappings(io, outer_uid, outer_gid);
    try switchToMappedRoot();
    try unshareRemainingNamespaces();
}

pub fn mountRootfsForConfig(io: std.Io, alloc: std.mem.Allocator, root: []const u8, mounts: []const MountConfig) !void {
    try std.Io.Dir.cwd().createDirPath(io, root);
    try mountTmpfsRoot(root);
    try applyMountConfigsBeforeEnter(io, alloc, root, mounts);
}

fn unshareUserNamespace() !void {
    try checkSyscall(linux.unshare(linux.CLONE.NEWUSER));
}

fn unshareRemainingNamespaces() !void {
    const flags = linux.CLONE.NEWNS | linux.CLONE.NEWPID | linux.CLONE.NEWUTS | linux.CLONE.NEWIPC | linux.CLONE.NEWNET | linux.CLONE.NEWCGROUP;
    try checkSyscall(linux.unshare(flags));
}

fn writeUserMappings(io: std.Io, uid: linux.uid_t, gid: linux.gid_t) !void {
    var uid_map_buf: [64]u8 = undefined;
    const uid_map = try std.fmt.bufPrint(&uid_map_buf, "0 {d} 1\n", .{uid});

    var gid_map_buf: [64]u8 = undefined;
    const gid_map = try std.fmt.bufPrint(&gid_map_buf, "0 {d} 1\n", .{gid});

    try writeAbsoluteFile(io, "/proc/self/setgroups", "deny\n");
    try writeAbsoluteFile(io, "/proc/self/uid_map", uid_map);
    try writeAbsoluteFile(io, "/proc/self/gid_map", gid_map);
}

fn switchToMappedRoot() !void {
    try checkSyscall(linux.setgid(0));
    try checkSyscall(linux.setuid(0));
}

fn writeAbsoluteFile(io: std.Io, path: []const u8, contents: []const u8) !void {
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .write_only });
    defer file.close(io);
    try file.writeStreamingAll(io, contents);
}

fn mountTmpfsRoot(root: []const u8) !void {
    // The root tmpfs also serves as the destination for a "/" snapshot mount
    // (a container whose root filesystem is seeded directly), so it must be
    // large enough for an unpacked rootfs, not just ephemeral state.
    try mountRaw("tmpfs", root, "tmpfs", 0, "size=256m");
    try mountRaw(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, null);
}

fn applyMountConfigsBeforeEnter(io: std.Io, alloc: std.mem.Allocator, root: []const u8, mounts: []const MountConfig) !void {
    for (mounts) |mount_cfg| {
        try validateDestination(mount_cfg.dst);

        const dst_in_root = try std.mem.concat(alloc, u8, &.{ root, mount_cfg.dst });
        defer alloc.free(dst_in_root);

        switch (mount_cfg.src) {
            .host_rw => |src| {
                try prepareMountTarget(io, src, dst_in_root);
                try mountRaw(src, dst_in_root, null, linux.MS.BIND, null);
            },
            .host_ro => |src| {
                try prepareMountTarget(io, src, dst_in_root);
                try mountRaw(src, dst_in_root, null, linux.MS.BIND, null);
                try mountRaw(null, dst_in_root, null, linux.MS.BIND | linux.MS.REMOUNT | linux.MS.RDONLY, null);
            },
            .tmpfs => |tmpfs_cfg| {
                try std.Io.Dir.cwd().createDirPath(io, dst_in_root);
                var size_buf: [64]u8 = undefined;
                const size_str = try std.fmt.bufPrint(&size_buf, "size={d},mode=755", .{tmpfs_cfg.max_size});
                try mountRaw("tmpfs", dst_in_root, "tmpfs", 0, size_str);
            },
            .empty_dir => {
                try std.Io.Dir.cwd().createDirPath(io, dst_in_root);
            },
            else => {},
        }
    }
}

fn applyMountsAfterEnter(io: std.Io, _: std.mem.Allocator, mounts: []const MountConfig) !void {
    for (mounts) |mount_cfg| {
        try validateDestination(mount_cfg.dst);
        const dst = mount_cfg.dst;
        switch (mount_cfg.src) {
            .procfs => {
                try std.Io.Dir.cwd().createDirPath(io, mount_cfg.dst);
                try mountRaw("proc", mount_cfg.dst, "proc", 0, null);
            },
            .sysfs => {
                try std.Io.Dir.cwd().createDirPath(io, mount_cfg.dst);
                try mountRaw("", mount_cfg.dst, "sysfs", 0, null);
            },
            .cgroup2fs => {
                try std.Io.Dir.cwd().createDirPath(io, mount_cfg.dst);
                try mountRaw("", mount_cfg.dst, "cgroup2", 0, null);
            },
            .devpts => {
                try std.Io.Dir.cwd().createDirPath(io, dst);
                try mountRaw("", dst, "devpts", 0, "newinstance,ptmxmode=0666");
            },
            .devtmpfs => {
                try std.Io.Dir.cwd().createDirPath(io, dst);
                try mountRaw("", dst, "devtmpfs", 0, "mode=755");
            },
            .symlink => |target| {
                const parent = std.fs.path.dirname(dst) orelse return error.InvalidMountDestination;
                try std.Io.Dir.cwd().createDirPath(io, parent);
                const target_z = try std.heap.page_allocator.dupeSentinel(u8, target, 0);
                defer std.heap.page_allocator.free(target_z);
                const dst_z = try std.heap.page_allocator.dupeSentinel(u8, dst, 0);
                defer std.heap.page_allocator.free(dst_z);
                try checkSyscall(linux.symlink(target_z.ptr, dst_z.ptr));
            },
            else => {},
        }
    }
}

fn validateDestination(dst: []const u8) !void {
    if (dst.len == 0 or dst[0] != '/') return error.InvalidMountDestination;

    var it = std.mem.splitScalar(u8, dst, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.InvalidMountDestination;
    }
}

fn prepareMountTarget(io: std.Io, src: []const u8, dst: []const u8) !void {
    const st = try std.Io.Dir.cwd().statFile(io, src, .{});
    if (st.kind == .directory) {
        try std.Io.Dir.cwd().createDirPath(io, dst);
        return;
    }

    const parent = std.fs.path.dirname(dst) orelse return error.InvalidMountDestination;
    try std.Io.Dir.cwd().createDirPath(io, parent);
    var file = try std.Io.Dir.createFileAbsolute(io, dst, .{ .truncate = false, .read = true });
    file.close(io);
}

fn enterRoot(root: []const u8) !void {
    const root_z = try std.heap.page_allocator.dupeSentinel(u8, root, 0);
    defer std.heap.page_allocator.free(root_z);

    try checkSyscall(linux.chroot(root_z.ptr));
    try checkSyscall(linux.chdir("/"));
}

fn closeExtraFds(io: std.Io, cfg: ContainerConfig) !void {
    var dir = try std.Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        const fd_num = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        // The memfd'd payload's fd survives into the container only in the
        // memfd case; a path main needs no fd.
        const is_main = switch (cfg.main) {
            .memfd => |fd| fd_num == fd,
            .path => false,
        };
        if (is_main or fd_num == dir.handle) continue;
        var keep = false;
        for (cfg.fds) |shim_fd| {
            const referenced_fd: i32 = @intCast(shim_fd);
            if (fd_num == referenced_fd) {
                keep = true;
                break;
            }
        }
        if (!keep) {
            _ = linux.close(fd_num);
        }
    }
    dir.close(io);
}

fn seedSeededMounts(io: std.Io, mounts: []const config.MountConfig) !void {
    for (mounts) |mc| {
        switch (mc.src) {
            .seeded => |fd| {
                if (std.mem.eql(u8, mc.dst, "/")) {
                    // A "/" snapshot seeds the container root itself, which is
                    // already a tmpfs (mountTmpfsRoot); copy straight into it
                    // rather than stacking a second tmpfs over the root.
                    try copyTreeFromFd(@intCast(fd), "/");
                } else {
                    try std.Io.Dir.cwd().createDirPath(io, mc.dst);
                    // Seeded mounts can carry whole toolchains (e.g. a Zig
                    // distribution mounted beside a Debian root), so size the
                    // tmpfs for an unpacked tree rather than a small seed.
                    try mountRaw("tmpfs", mc.dst, "tmpfs", 0, "size=1g,mode=755");
                    try copyTreeFromFd(@intCast(fd), mc.dst);
                }
                // The donor directory's contents have been copied; close it so
                // the payload never inherits a handle into the host staging dir.
                closeFd(@intCast(fd));
            },
            else => {},
        }
    }
}

// copyTreeFromFd copies the contents of the directory at `fd` into the
// container path `dst` (relative to the container root).
fn copyTreeFromFd(fd: i32, dst: []const u8) !void {
    // The inherited fd's file position is unknown; rewind it so we read the
    // whole directory from the start.
    const rc = linux.lseek(fd, 0, linux.SEEK.SET);
    try checkSyscall(rc);
    try mkdirPathRaw(dst);
    try copyDirContentsFromFd(fd, dst);
}

fn copyDirContentsFromFd(fd: i32, dst: []const u8) !void {
    var iter = DirIter.init(fd);
    while (try iter.next()) |ent| {
        const name = ent.name;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const dst_path = try std.fmt.allocPrint(std.heap.page_allocator, "{s}/{s}", .{ dst, name });
        defer std.heap.page_allocator.free(dst_path);
        switch (ent.type) {
            linux.DT.DIR => {
                const sub_fd = try openatFd(fd, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true });
                defer closeFd(sub_fd);
                try mkdirPathRaw(dst_path);
                try copyDirContentsFromFd(sub_fd, dst_path);
            },
            linux.DT.REG => {
                const src_fd = try openatFd(fd, name, .{ .ACCMODE = .RDONLY });
                defer closeFd(src_fd);
                const out_fd = try openatFd(linux.AT.FDCWD, dst_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true });
                defer closeFd(out_fd);
                try copyFdToFd(src_fd, out_fd);
                const mode = try fstatMode(src_fd);
                try checkSyscall(linux.fchmod(out_fd, mode & 0o7777));
            },
            linux.DT.LNK => {
                // Recreate symlinks so the seeded root (e.g. /bin -> usr/bin,
                // /lib64 -> usr/lib64) resolves, otherwise the payload's ELF
                // interpreter and shared libraries are unreachable.
                const target = try readLinkAtFd(fd, name);
                defer std.heap.page_allocator.free(target);
                try symlinkAtRaw(target, dst_path);
            },
            else => {}, // other special files are skipped.
        }
    }
}

fn readLinkAtFd(fd: i32, name: []const u8) ![]u8 {
    const z = try std.heap.page_allocator.dupeSentinel(u8, name, 0);
    defer std.heap.page_allocator.free(z);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = linux.readlinkat(fd, z.ptr, &buf, buf.len);
    try checkSyscall(n);
    return std.heap.page_allocator.dupe(u8, buf[0..@intCast(n)]);
}

fn symlinkAtRaw(target: []const u8, dst_path: []const u8) !void {
    const target_z = try std.heap.page_allocator.dupeSentinel(u8, target, 0);
    defer std.heap.page_allocator.free(target_z);
    const dst_z = try std.heap.page_allocator.dupeSentinel(u8, dst_path, 0);
    defer std.heap.page_allocator.free(dst_z);
    try checkSyscall(linux.symlinkat(target_z.ptr, linux.AT.FDCWD, dst_z.ptr));
}

const DirIter = struct {
    fd: i32,
    buf: [8192]u8 align(8) = undefined,
    pos: usize = 0,
    len: usize = 0,

    const Entry = struct {
        type: u8,
        name: []const u8,
    };

    fn init(fd: i32) DirIter {
        return .{ .fd = fd };
    }

    fn next(self: *DirIter) !?Entry {
        while (self.pos >= self.len) {
            const rc = linux.getdents64(self.fd, &self.buf, self.buf.len);
            try checkSyscall(rc);
            if (rc == 0) return null;
            self.pos = 0;
            self.len = rc;
        }
        const ent: *linux.dirent64 = @ptrCast(@alignCast(&self.buf[self.pos]));
        self.pos += ent.reclen;
        const name_ptr: [*]const u8 = @ptrCast(&ent.name);
        const name = name_ptr[0 .. ent.reclen - @offsetOf(linux.dirent64, "name")];
        const trimmed = std.mem.indexOfScalar(u8, name, 0) orelse name.len;
        return .{ .type = ent.type, .name = name[0..trimmed] };
    }
};

fn openatFd(dirfd: i32, path: []const u8, flags: linux.O) !i32 {
    const z = try std.heap.page_allocator.dupeSentinel(u8, path, 0);
    defer std.heap.page_allocator.free(z);
    const rc = linux.openat(dirfd, z.ptr, flags, 0);
    try checkSyscall(rc);
    return @intCast(rc);
}

fn copyFdToFd(src: i32, dst: i32) !void {
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const rrc = linux.read(src, &buf, buf.len);
        switch (std.posix.errno(rrc)) {
            .SUCCESS => {},
            .INTR, .AGAIN => continue,
            else => |e| return errnoToError(e),
        }
        if (rrc == 0) break;
        var off: usize = 0;
        while (off < rrc) {
            const wrc = linux.write(dst, buf[off..].ptr, rrc - off);
            switch (std.posix.errno(wrc)) {
                .SUCCESS => {},
                .INTR, .AGAIN => continue,
                else => |e| return errnoToError(e),
            }
            off += wrc;
        }
    }
}

fn fstatMode(fd: i32) !u16 {
    var stx: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &stx);
    try checkSyscall(rc);
    return stx.mode;
}

fn mkdirPathRaw(path: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = @splat(0);
    var len: usize = 0;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        if (len > 0) {
            buf[len] = '/';
            len += 1;
        }
        @memcpy(buf[len..][0..part.len], part);
        len += part.len;
        const z = buf[0..len :0];
        const rc = linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o755);
        switch (std.posix.errno(rc)) {
            .SUCCESS, .EXIST => {},
            else => |e| return errnoToError(e),
        }
    }
}

fn closeFd(fd: i32) void {
    _ = linux.close(fd);
}

fn execFromFd(alloc: std.mem.Allocator, cfg: ContainerConfig) !void {
    var argv = std.ArrayList(?[*:0]const u8).empty;
    defer argv.deinit(alloc);

    if (cfg.args.len == 0) {
        const arg0 = try alloc.dupeSentinel(u8, "init", 0);
        try argv.append(alloc, arg0.ptr);
    } else {
        for (cfg.args) |arg| {
            const arg_z = try alloc.dupeSentinel(u8, arg, 0);
            try argv.append(alloc, arg_z.ptr);
        }
    }
    try argv.append(alloc, null);

    var envp = std.ArrayList(?[*:0]const u8).empty;
    defer envp.deinit(alloc);
    for (cfg.env) |env| {
        const env_z = try alloc.dupeSentinel(u8, env, 0);
        try envp.append(alloc, env_z.ptr);
    }
    try envp.append(alloc, null);

    // The container's working directory: applied after chroot and all mounts,
    // just before exec. An empty wd stays at the container root.
    if (cfg.wd.len > 0) {
        const wd_z = try std.heap.page_allocator.dupeSentinel(u8, cfg.wd, 0);
        defer std.heap.page_allocator.free(wd_z);
        try checkSyscall(linux.chdir(wd_z.ptr));
    }

    switch (cfg.main) {
        .memfd => |fd| {
            // The payload's bytes live in an anonymous memfd at fd; exec it
            // via AT_EMPTY_PATH. /proc/self/exe will name the memfd.
            const rc = linux.execveat(@intCast(fd), "", @ptrCast(argv.items.ptr), @ptrCast(envp.items.ptr), .{
                .SYMLINK_NOFOLLOW = false,
                .EMPTY_PATH = true,
            });
            try checkSyscall(rc);
        },
        .path => |p| {
            // Exec the file at its absolute path within the container root:
            // /proc/self/exe names a real, openable file, which self
            // re-execing payloads (e.g. zig's linker driver) require.
            const p_z = try std.heap.page_allocator.dupeSentinel(u8, p, 0);
            defer std.heap.page_allocator.free(p_z);
            const rc = linux.execve(p_z.ptr, @ptrCast(argv.items.ptr), @ptrCast(envp.items.ptr));
            try checkSyscall(rc);
        },
    }
}

fn mountRaw(source: ?[]const u8, target: []const u8, fstype: ?[]const u8, flags: u32, data: ?[]const u8) !void {
    const source_z = if (source) |s| try std.heap.page_allocator.dupeSentinel(u8, s, 0) else null;
    defer if (source_z) |s| std.heap.page_allocator.free(s);

    const target_z = try std.heap.page_allocator.dupeSentinel(u8, target, 0);
    defer std.heap.page_allocator.free(target_z);

    const fstype_z = if (fstype) |t| try std.heap.page_allocator.dupeSentinel(u8, t, 0) else null;
    defer if (fstype_z) |t| std.heap.page_allocator.free(t);

    const data_z = if (data) |d| try std.heap.page_allocator.dupeSentinel(u8, d, 0) else null;
    defer if (data_z) |d| std.heap.page_allocator.free(d);

    const rc = linux.mount(
        if (source_z) |s| s.ptr else null,
        target_z.ptr,
        if (fstype_z) |t| t.ptr else null,
        flags,
        if (data_z) |d| @intFromPtr(d.ptr) else 0,
    );
    try checkSyscall(rc);
}

fn checkSyscall(rc: usize) !void {
    const err = std.posix.errno(rc);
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
        else => error.Unexpected,
    };
}
