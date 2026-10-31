const std = @import("std");
const linux = std.os.linux;
const config = @import("config.zig");

const ContainerConfig = config.Container;
const MountConfig = config.Mount;
const NetworkConfig = config.Network;
const TUNConfig = config.TUN;

// this is the entrypoint for the container shim, that set's up
// namespaces and then execs the user process.
// args[1] should be valid JSON containiner the container config
pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    setupLifecycle();

    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) return error.InvalidArguments;

    // Cleanup mode: `want-shim -cleanup <json>` removes the host paths named
    // by the JSON as mapped root. The executor falls back to it when it cannot
    // delete container scratch itself: with subordinate ids mapped, files the
    // container wrote are owned by subuids on the host, and the directories
    // they own deny the unprivileged caller entry.
    if (std.mem.eql(u8, args[1], "-cleanup")) {
        if (args.len < 3) return error.InvalidArguments;
        return cleanupPaths(io, alloc, args[2]);
    }

    checkWorkingDirEmpty(io) catch |e| {
        std.debug.print("ERROR: working directory is not empty: {}\n", .{e});
        return e;
    };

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

    try setupNetwork(cfg.network);

    // Wait for the spawner to finish setting up the container's memory cgroup
    // so the forked init inherits it. The spawner releases the gate by closing
    // the pipe's write end (EOF); if it could not set a cgroup it still releases
    // the gate, and the container runs uncapped.
    try waitGate(cfg.gate_fd);

    const pid = linux.fork();
    switch (std.posix.errno(pid)) {
        .SUCCESS => {
            const child_pid: linux.pid_t = @intCast(pid);
            if (child_pid > 0) {
                // Reap the init before exiting. A signal may interrupt the
                // wait (EINTR); without the retry the shim would exit while
                // its container init still runs, orphaning the namespace it
                // owns. Any other wait failure is treated like today: exit
                // with a failure code (the default below).
                var status: i32 = 0;
                while (true) {
                    switch (linux.errno(linux.waitpid(child_pid, &status, 0))) {
                        .SUCCESS => break,
                        .INTR => continue,
                        else => break,
                    }
                }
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

    // Capture the container root's absolute host path before mounting anything.
    // Overlay mounts and the final root entry resolve it by path. realPath
    // needs a real dir handle: the cwd() pseudo-fd (AT_FDCWD) is not resolvable
    // through fcntl(F_GETPATH).
    const root = ".";
    var root_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer root_dir.close(io);
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try std.Io.Dir.realPath(root_dir, io, &abs_buf);
    const abs_root = abs_buf[0..abs_len];
    try mountRootfsForConfig(io, alloc, root, abs_root, cfg.mounts);

    try enterRoot(io, root);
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

// Network constants. std.os.linux carries the ioctl request codes and the
// ifreq/IFF types, but not TUN/TAP's TUNSETIFF or the RTF_* route flags.
const IFF_TUN: u16 = 0x0001;
const IFF_NO_PI: u16 = 0x1000;
const TUNSETIFF: u32 = 0x400454ca;
const RTF_UP: u16 = 0x0001;
const RTF_GATEWAY: u16 = 0x0002;

const AddrField = enum { addr, dstaddr, netmask };

/// RtEntry mirrors struct rtentry (linux/route.h), used with SIOCADDRT. Only
/// the fields we set are relied upon; the pads preserve the kernel ABI layout.
const RtEntry = extern struct {
    pad1: usize = 0,
    dst: linux.sockaddr = undefined,
    gateway: linux.sockaddr = undefined,
    genmask: linux.sockaddr = undefined,
    flags: u16 = 0,
    pad2: i16 = 0,
    pad3: usize = 0,
    pad4: usize = 0,
    metric: i16 = 0,
    dev: usize = 0,
    mtu: usize = 0,
    window: usize = 0,
    irtt: u16 = 0,
};

/// setupNetwork configures the interfaces named by cfg in the container's
/// freshly unshared network namespace. It runs before the fork: the netns
/// already exists and this process holds CAP_NET_ADMIN in the userns that owns
/// it, while the host's /dev/net/tun is still reachable (the root has not been
/// chrooted yet).
pub fn setupNetwork(networks: []const NetworkConfig) !void {
    for (networks) |net| {
        switch (net) {
            .loopback => try netUpLoopback(),
            .tun => |tun| try netSetupTun(tun),
        }
    }
}

fn netUpLoopback() !void {
    const sock = try ctlSocket();
    defer closeFd(sock);
    var req = try makeIfreq("lo");
    try ioctlIfreq(sock, linux.SIOCGIFFLAGS, &req);
    req.ifru.flags.UP = true;
    req.ifru.flags.RUNNING = true;
    try ioctlIfreq(sock, linux.SIOCSIFFLAGS, &req);
}

fn netSetupTun(tun: TUNConfig) !void {
    if (tun.name.len == 0 or tun.name.len >= linux.IFNAMESIZE) return error.InvalidArgument;
    const tun_fd = try openTun(tun.name);
    errdefer closeFd(tun_fd);

    const sock = try ctlSocket();
    defer closeFd(sock);
    try setIfAddr(sock, tun.name, .addr, tun.ip);
    try setIfAddr(sock, tun.name, .dstaddr, tun.peer);
    try setIfAddr(sock, tun.name, .netmask, tun.netmask);
    try setIfMtu(sock, tun.name, tun.mtu);
    try setUpFlags(sock, tun.name);
    try addDefaultRoute(sock, tun.peer);

    // Hand the device fd to the host over the inherited socketpair and drop
    // our copy: the host (want) is the only party that reads/writes packets,
    // and the payload must not inherit the control socket.
    try sendFd(@intCast(tun.fd), tun_fd);
    closeFd(tun_fd);
}

fn openTun(name: []const u8) !i32 {
    const rc = linux.open("/dev/net/tun", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    try checkSyscall(rc);
    const fd: i32 = @intCast(rc);
    errdefer closeFd(fd);

    var req = try makeIfreq(name);
    req.ifru.flags = @bitCast(IFF_TUN | IFF_NO_PI);
    try ioctlIfreq(fd, TUNSETIFF, &req);
    return fd;
}

fn ctlSocket() !i32 {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    try checkSyscall(rc);
    return @intCast(rc);
}

fn makeIfreq(name: []const u8) !linux.ifreq {
    if (name.len == 0 or name.len >= linux.IFNAMESIZE) return error.InvalidArgument;
    var req: linux.ifreq = std.mem.zeroes(linux.ifreq);
    @memcpy(req.ifrn.name[0..name.len], name);
    return req;
}

fn ioctlIfreq(fd: i32, request: u32, req: *linux.ifreq) !void {
    const rc = linux.ioctl(fd, request, @intFromPtr(req));
    try checkSyscall(rc);
}

fn ipv4Sockaddr(ip: [4]u8) linux.sockaddr {
    var sa: linux.sockaddr = std.mem.zeroes(linux.sockaddr);
    sa.family = linux.AF.INET;
    // sockaddr_in's sin_addr sits at byte offset 4; sockaddr.data starts at 2.
    @memcpy(sa.data[2..6], &ip);
    return sa;
}

fn setIfAddr(sock: i32, name: []const u8, comptime field: AddrField, ip: [4]u8) !void {
    var req = try makeIfreq(name);
    const sa = ipv4Sockaddr(ip);
    switch (field) {
        .addr => req.ifru.addr = sa,
        .dstaddr => req.ifru.dstaddr = sa,
        .netmask => req.ifru.netmask = sa,
    }
    const request = comptime switch (field) {
        .addr => linux.SIOCSIFADDR,
        .dstaddr => linux.SIOCSIFDSTADDR,
        .netmask => linux.SIOCSIFNETMASK,
    };
    try ioctlIfreq(sock, request, &req);
}

fn setIfMtu(sock: i32, name: []const u8, mtu: u32) !void {
    var req = try makeIfreq(name);
    req.ifru.mtu = @intCast(mtu);
    try ioctlIfreq(sock, linux.SIOCSIFMTU, &req);
}

fn setUpFlags(sock: i32, name: []const u8) !void {
    var req = try makeIfreq(name);
    try ioctlIfreq(sock, linux.SIOCGIFFLAGS, &req);
    req.ifru.flags.UP = true;
    req.ifru.flags.RUNNING = true;
    req.ifru.flags.POINTOPOINT = true;
    try ioctlIfreq(sock, linux.SIOCSIFFLAGS, &req);
}

fn addDefaultRoute(sock: i32, gateway: [4]u8) !void {
    var rt: RtEntry = std.mem.zeroes(RtEntry);
    rt.dst = ipv4Sockaddr(.{ 0, 0, 0, 0 });
    rt.genmask = ipv4Sockaddr(.{ 0, 0, 0, 0 });
    rt.gateway = ipv4Sockaddr(gateway);
    rt.flags = RTF_UP | RTF_GATEWAY;
    try checkSyscall(linux.ioctl(sock, linux.SIOCADDRT, @intFromPtr(&rt)));
}

fn cmsgAlign(comptime len: usize) usize {
    const a: usize = @sizeOf(usize);
    return (len + a - 1) & ~(a - 1);
}

fn cmsgSpace(comptime len: usize) usize {
    return cmsgAlign(@sizeOf(linux.cmsghdr)) + cmsgAlign(len);
}

fn cmsgLen(comptime len: usize) usize {
    return cmsgAlign(@sizeOf(linux.cmsghdr)) + len;
}

fn sendFd(sock_fd: i32, fd: i32) !void {
    var payload = [1]u8{0};
    var iov = [1]std.posix.iovec_const{.{ .base = payload[0..].ptr, .len = payload.len }};

    var control: [cmsgSpace(@sizeOf(i32))]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    @memset(&control, 0);
    const cmsg: *linux.cmsghdr = @ptrCast(&control);
    cmsg.len = cmsgLen(@sizeOf(i32));
    cmsg.level = linux.SOL.SOCKET;
    cmsg.type = linux.SCM.RIGHTS;
    const data_ptr: *i32 = @ptrCast(@alignCast(@as([*]u8, @ptrCast(cmsg)) + cmsgAlign(@sizeOf(linux.cmsghdr))));
    data_ptr.* = fd;

    var msg = linux.msghdr_const{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = iov.len,
        .control = &control,
        .controllen = cmsg.len,
        .flags = 0,
    };
    const n = linux.sendmsg(sock_fd, &msg, 0);
    try checkSyscall(n);
    if (n != 1) return error.ShortWrite;
}

pub fn setupNamespaces(io: std.Io) !void {
    try setupUserNamespace(io);
    try unshareRemainingNamespaces();
}

/// setupUserNamespace creates the user namespace and installs the id mapping
/// the shim runs under: the caller's own id at 0 plus, when the host offers
/// them, the caller's subordinate ids above it. The process ends as mapped
/// root. Container setup adds the remaining namespaces afterwards; cleanup
/// mode uses this alone, so it can remove files created as any mapped id.
fn setupUserNamespace(io: std.Io) !void {
    const outer_uid = linux.getuid();
    const outer_gid = linux.getgid();

    // Root in this namespace can only write a single-line map (its own id) for
    // itself: the kernel demands CAP_SETUID/CAP_SETGID in the parent namespace
    // for anything more, and a process that has entered the new namespace does
    // not hold them. Fork a helper that stays here and writes the mirrored
    // ranges for us after the unshare, so a nested runtime (podman/crun) can
    // use every id the container has, not just 0.
    if (outer_uid == 0) {
        if (forkMirrorWriter(io)) |writer| {
            try unshareUserNamespace();
            signalMapHelper(writer) catch {};
            if (!waitMapHelper(writer.pid)) try writeUserMappings(io, outer_uid, outer_gid);
        } else |_| {
            try unshareUserNamespace();
            try writeUserMappings(io, outer_uid, outer_gid);
        }
        try switchToMappedRoot();
        return;
    }

    // Unprivileged: a subordinate-id range plus the setuid newuidmap/newgidmap
    // helpers map more than uid 0, which images whose USER is not root (e.g.
    // postgres) need. Without /etc/subuid, /etc/subgid, or the helpers, fall
    // back to mapping only the caller's own id.
    if (try unshareWithSubids(io, outer_uid, outer_gid)) return;

    try unshareUserNamespace();
    try writeUserMappings(io, outer_uid, outer_gid);
    try switchToMappedRoot();
}

/// CleanupConfig is the wire format for the shim's cleanup mode: the absolute
/// host paths the executor wants removed. Paths come from the executor's own
/// job directory, never from a task.
const CleanupConfig = struct {
    paths: []const []const u8,
};

/// cleanupPaths removes the host paths named by `json` after entering the same
/// user namespace mapping a container run would get. That mapping is what
/// makes the removal possible: files the container created as a mapped id are
/// owned on the host by the caller's subordinate ids, which the unprivileged
/// caller cannot traverse, while mapped root owns — and can remove — every id
/// the container could have used. Failures are reported and exit non-zero so
/// the caller can warn about whatever is left.
fn cleanupPaths(io: std.Io, alloc: std.mem.Allocator, json: []const u8) !void {
    const parsed = try std.json.parseFromSlice(CleanupConfig, alloc, json, .{});
    defer parsed.deinit();

    try setupUserNamespace(io);

    var failed = false;
    for (parsed.value.paths) |path| {
        std.Io.Dir.cwd().deleteTree(io, path) catch |err| {
            std.debug.print("want-shim: cannot remove container scratch {s}: {s}\n", .{ path, @errorName(err) });
            failed = true;
        };
    }
    if (failed) linux.exit_group(1);
}

/// SubidRange is one subordinate-id allocation: `count` ids starting at
/// `start`, reserved for the calling user in /etc/subuid or /etc/subgid.
const SubidRange = struct { start: u32, count: u32 };

/// MapHelper is a forked setuid helper child waiting to write one id map for
/// this process. `go_fd` is the write end of the pipe that releases it.
const MapHelper = struct {
    pid: linux.pid_t,
    go_fd: i32,
};

/// unshareWithSubids creates the user namespace with the caller's own id at 0
/// and the subordinate-id range above it, using newuidmap/newgidmap. It
/// returns false (having done nothing) when the host has no subordinate-id
/// configuration or lacks the setuid helpers; the caller then falls back to
/// the single-id mapping. When it returns true the user namespace has been
/// created; a helper failure degrades to the single-id mapping for whichever
/// map is still empty.
///
/// The helpers are forked *before* the namespace is created: executing a
/// setuid binary after unshare(CLONE_NEWUSER) would not grant it any
/// privilege, because its owner is not mapped in the new namespace. The
/// children block until the namespace exists, then exec the helper, which
/// writes our map from outside as the setuid owner.
fn unshareWithSubids(io: std.Io, uid: linux.uid_t, gid: linux.gid_t) !bool {
    var uid_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var gid_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const uid_range = subidRangeForUser(io, "/etc/subuid", uid) orelse return false;
    const gid_range = subidRangeForUser(io, "/etc/subgid", gid) orelse return false;
    const uid_helper = findExecutable("newuidmap", &uid_path_buf) orelse return false;
    const gid_helper = findExecutable("newgidmap", &gid_path_buf) orelse return false;

    const uid_child = try forkMapHelper(uid_helper, uid, uid_range);
    const gid_child = forkMapHelper(gid_helper, gid, gid_range) catch |err| {
        std.posix.kill(uid_child.pid, std.posix.SIG.KILL) catch {};
        _ = waitMapHelper(uid_child.pid);
        closeFd(uid_child.go_fd);
        return err;
    };

    try unshareUserNamespace();

    signalMapHelper(uid_child) catch {};
    const uid_ok = waitMapHelper(uid_child.pid);
    if (!uid_ok) {
        std.posix.kill(gid_child.pid, std.posix.SIG.KILL) catch {};
    } else {
        signalMapHelper(gid_child) catch {};
        _ = waitMapHelper(gid_child.pid);
    }

    // Fill in a single-id mapping for any map a helper failed to write, so a
    // helper failure degrades to the old behavior instead of leaving the
    // namespace unconfigured. Both maps are populated when the helpers
    // succeeded, so this is a no-op.
    try writeUserMappings(io, uid, gid);
    try switchToMappedRoot();
    return true;
}

/// forkMapHelper forks a child that waits for the parent to create its user
/// namespace, then execs `helper` (newuidmap or newgidmap) with the mapping
/// `0 <own_id> 1` and `1 <range.start> <range.count>`. The child uses only
/// async-signal-safe operations after fork.
fn forkMapHelper(helper: [:0]const u8, own_id: linux.uid_t, range: SubidRange) !MapHelper {
    var go: [2]i32 = undefined;
    try checkSyscall(linux.pipe2(&go, .{ .CLOEXEC = true }));

    const pid = linux.fork();
    switch (std.posix.errno(pid)) {
        .SUCCESS => {},
        else => |e| {
            closeFd(go[0]);
            closeFd(go[1]);
            return errnoToError(e);
        },
    }
    if (pid == 0) {
        closeFd(go[1]);
        var b: [1]u8 = undefined;
        while (true) {
            const n = linux.read(go[0], &b, 1);
            switch (std.posix.errno(n)) {
                .SUCCESS => break,
                .INTR => continue,
                else => linux.exit_group(127),
            }
            if (n == 0) linux.exit_group(127);
        }
        closeFd(go[0]);

        var pid_buf: [16]u8 = undefined;
        var own_buf: [16]u8 = undefined;
        var start_buf: [16]u8 = undefined;
        var count_buf: [16]u8 = undefined;
        const pid_s = std.fmt.bufPrintSentinel(&pid_buf, "{d}", .{linux.getppid()}, 0) catch linux.exit_group(127);
        const own_s = std.fmt.bufPrintSentinel(&own_buf, "{d}", .{own_id}, 0) catch linux.exit_group(127);
        const start_s = std.fmt.bufPrintSentinel(&start_buf, "{d}", .{range.start}, 0) catch linux.exit_group(127);
        const count_s = std.fmt.bufPrintSentinel(&count_buf, "{d}", .{range.count}, 0) catch linux.exit_group(127);

        const argv = [_:null]?[*:0]const u8{
            helper.ptr,
            pid_s.ptr,
            "0",
            own_s.ptr,
            "1",
            "1",
            start_s.ptr,
            count_s.ptr,
        };
        const envp = [_:null]?[*:0]const u8{};
        _ = linux.execve(helper.ptr, @ptrCast(&argv), @ptrCast(&envp));
        linux.exit_group(127);
    }

    closeFd(go[0]);
    return .{ .pid = @intCast(pid), .go_fd = go[1] };
}

/// signalMapHelper releases a forked helper (and closes the pipe).
fn signalMapHelper(h: MapHelper) !void {
    defer closeFd(h.go_fd);
    var one = [1]u8{1};
    while (true) {
        const rc = linux.write(h.go_fd, &one, 1);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return,
            .INTR, .AGAIN => continue,
            else => |e| return errnoToError(e),
        }
    }
}

/// waitMapHelper waits for a forked helper and reports whether it exited 0.
fn waitMapHelper(pid: linux.pid_t) bool {
    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, 0);
        switch (std.posix.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return false,
        }
    }
    const status_u32: u32 = @bitCast(status);
    return std.posix.W.IFEXITED(status_u32) and std.posix.W.EXITSTATUS(status_u32) == 0;
}

/// subidRangeForUser returns the first subordinate-id range allocated to the
/// user `uid` in the `name:start:count` database at `path`. The entry name may
/// be the user's login name (resolved through /etc/passwd) or the decimal uid.
fn subidRangeForUser(io: std.Io, path: []const u8, uid: linux.uid_t) ?SubidRange {
    var passwd_buf: [64 * 1024]u8 = undefined;
    var name_buf: [256]u8 = undefined;
    const name = userNameForUid(io, uid, &passwd_buf, &name_buf) orelse return null;

    var data_buf: [64 * 1024]u8 = undefined;
    const data = std.Io.Dir.cwd().readFile(io, path, &data_buf) catch return null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const entry_name = fields.next() orelse continue;
        const start_s = fields.next() orelse continue;
        const count_s = fields.next() orelse continue;
        const name_matches = std.mem.eql(u8, std.mem.trim(u8, entry_name, " \t"), name);
        const uid_matches = std.fmt.parseInt(linux.uid_t, std.mem.trim(u8, entry_name, " \t"), 10) catch null;
        if (!name_matches and (uid_matches == null or uid_matches.? != uid)) continue;
        const start = std.fmt.parseInt(u32, std.mem.trim(u8, start_s, " \t"), 10) catch continue;
        const count = std.fmt.parseInt(u32, std.mem.trim(u8, count_s, " \t"), 10) catch continue;
        if (count == 0) continue;
        return .{ .start = start, .count = count };
    }
    return null;
}

/// userNameForUid resolves `uid` to its login name through /etc/passwd. The
/// name is copied into `name_buf`, which the caller must keep alive.
fn userNameForUid(io: std.Io, uid: linux.uid_t, passwd_buf: []u8, name_buf: []u8) ?[]const u8 {
    const data = std.Io.Dir.cwd().readFile(io, "/etc/passwd", passwd_buf) catch return null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const name = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const uid_s = fields.next() orelse continue;
        const got = std.fmt.parseInt(linux.uid_t, uid_s, 10) catch continue;
        if (got != uid) continue;
        if (name.len > name_buf.len) return null;
        @memcpy(name_buf[0..name.len], name);
        return name_buf[0..name.len];
    }
    return null;
}

/// findExecutable returns the absolute path of `name` in the standard binary
/// directories, or null. The path is written into `buf` with a terminating
/// NUL; the returned slice borrows `buf`.
fn findExecutable(name: []const u8, buf: *[std.fs.max_path_bytes]u8) ?[:0]const u8 {
    const dirs = [_][]const u8{ "/usr/bin/", "/bin/", "/usr/sbin/", "/sbin/", "/usr/local/bin/", "/run/wrappers/bin/" };
    for (dirs) |dir| {
        const len = dir.len + name.len;
        if (len >= buf.len) continue;
        @memcpy(buf[0..dir.len], dir);
        @memcpy(buf[dir.len..][0..name.len], name);
        buf[len] = 0;
        const z: [*:0]const u8 = @ptrCast(buf);
        if (std.posix.errno(linux.access(z, std.posix.X_OK)) == .SUCCESS) {
            return buf[0..len :0];
        }
    }
    return null;
}

/// forkMirrorWriter forks a child that waits for the caller to create its user
/// namespace, then writes the caller's mirrored id maps into
/// /proc/<caller>/{uid,gid}_map. The child stays in the caller's (parent) user
/// namespace, where it holds the CAP_SETUID/CAP_SETGID the kernel requires for
/// a multi-line map write; the caller forfeits those capabilities by entering
/// the new namespace. The maps to mirror are read here, before the caller
/// unshares, so they are the parent namespace's ranges.
fn forkMirrorWriter(io: std.Io) !MapHelper {
    var uid_buf: [16384]u8 = undefined;
    var gid_buf: [16384]u8 = undefined;
    const uid_map = try std.Io.Dir.cwd().readFile(io, "/proc/self/uid_map", &uid_buf);
    const gid_map = try std.Io.Dir.cwd().readFile(io, "/proc/self/gid_map", &gid_buf);

    var go: [2]i32 = undefined;
    try checkSyscall(linux.pipe2(&go, .{ .CLOEXEC = true }));

    const pid = linux.fork();
    switch (std.posix.errno(pid)) {
        .SUCCESS => {},
        else => |e| {
            closeFd(go[0]);
            closeFd(go[1]);
            return errnoToError(e);
        },
    }
    if (pid == 0) {
        closeFd(go[1]);
        var b: [1]u8 = undefined;
        while (true) {
            const n = linux.read(go[0], &b, 1);
            switch (std.posix.errno(n)) {
                .SUCCESS => break,
                .INTR => continue,
                else => linux.exit_group(127),
            }
            if (n == 0) linux.exit_group(127);
        }
        closeFd(go[0]);

        var pid_buf: [16]u8 = undefined;
        const parent_pid = std.fmt.bufPrint(&pid_buf, "{d}", .{linux.getppid()}) catch linux.exit_group(127);
        writeMirroredMapRaw(parent_pid, "uid_map", uid_map) catch linux.exit_group(127);
        writeMirroredMapRaw(parent_pid, "gid_map", gid_map) catch linux.exit_group(127);
        linux.exit_group(0);
    }

    closeFd(go[0]);
    return .{ .pid = @intCast(pid), .go_fd = go[1] };
}

/// writeMirroredMapRaw writes the parent namespace's id map `src` to
/// /proc/<pid>/<name> with each range mirrored (`<inside> <outside> <count>`
/// becomes `<inside> <inside> <count>`), so the child namespace maps every id
/// the parent namespace has. It runs in a forked child and uses only raw
/// syscalls, never the parent's runtime state.
fn writeMirroredMapRaw(pid: []const u8, name: []const u8, src: []const u8) !void {
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/proc/{s}/{s}", .{ pid, name }, 0);
    const rc = linux.open(path.ptr, .{ .ACCMODE = .WRONLY }, 0);
    try checkSyscall(rc);
    const fd: i32 = @intCast(rc);
    defer closeFd(fd);

    var out_buf: [16384]u8 = undefined;
    const mirrored = try mirrorMap(src, &out_buf);
    var written: usize = 0;
    while (written < mirrored.len) {
        const n = linux.write(fd, mirrored.ptr + written, mirrored.len - written);
        switch (std.posix.errno(n)) {
            .SUCCESS => written += @intCast(n),
            .INTR => continue,
            else => |e| return errnoToError(e),
        }
    }
}

/// mirrorMap rewrites `<inside> <outside> <count>` lines as
/// `<inside> <inside> <count>`.
fn mirrorMap(src: []const u8, out: []u8) ![]const u8 {
    var w: usize = 0;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const inside = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const count = fields.next() orelse continue;
        const written = try std.fmt.bufPrint(out[w..], "{s} {s} {s}\n", .{ inside, inside, count });
        w += written.len;
    }
    return out[0..w];
}

pub fn mountRootfsForConfig(io: std.Io, alloc: std.mem.Allocator, root: []const u8, abs_root: []const u8, mounts: []const MountConfig) !void {
    try std.Io.Dir.cwd().createDirPath(io, root);
    try mountTmpfsRoot(root);
    // Step into the fresh tmpfs. A cwd's mount pointer does not cross a mount
    // stacked on its own dentry, so without this the relative mount paths below
    // (and the final root) would land on the directory underneath the tmpfs.
    try chdirPath(abs_root);
    // Overlay mounts must be established before any other before-enter mount:
    // a mount nested under an overlay's destination would otherwise land on the
    // underlying tmpfs and be hidden by the overlay.
    try applyOverlayMounts(io, alloc, root, abs_root, mounts);
    // If a "/" overlay was stacked, step into it so the mounts below and the
    // final root land in the merged tree rather than under it.
    try chdirPath(abs_root);
    try applyMountConfigsBeforeEnter(io, alloc, root, mounts);
}

fn chdirPath(path: []const u8) !void {
    const z = try std.heap.smp_allocator.dupeSentinel(u8, path, 0);
    defer std.heap.smp_allocator.free(z);
    try checkSyscall(linux.chdir(z.ptr));
}

// applyOverlayMounts establishes every `.overlay` mount. Each overlay uses the
// read-only directory named by `lower` (an inherited fd) as its lower layer.
// Its writable upper/work pair lives on the base named by `upper`: a host
// directory (e.g. a drive) reopened in this namespace, or a small tmpfs the
// shim mounts at the destination (the root tmpfs for "/"). The lower is never
// modified; the layer fds are closed once the overlay is mounted so the payload
// never inherits them.
fn applyOverlayMounts(io: std.Io, alloc: std.mem.Allocator, root: []const u8, abs_root: []const u8, mounts: []const MountConfig) !void {
    // Open a handle on the root tmpfs before any overlay is stacked. The
    // shim-managed uppers' work directories live on a tmpfs, but once the "/"
    // overlay is mounted, resolving such a path through the parent overlay
    // yields a dentry on the overlay's superblock, which overlayfs rejects as
    // an upper layer (EINVAL). Naming the directories through this fd — and
    // through a fresh fd for each per-destination tmpfs — keeps path resolution
    // on the raw tmpfs underneath the overlay.
    var root_tmpfs = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer root_tmpfs.close(io);

    for (mounts) |mount_cfg| {
        const oc: config.Overlay = switch (mount_cfg.src) {
            .overlay => |o| o,
            else => continue,
        };
        try validateDestination(mount_cfg.dst);

        const dst_in_root = try std.mem.concat(alloc, u8, &.{ root, mount_cfg.dst });
        defer alloc.free(dst_in_root);

        // The base directory that holds this overlay's .upper/.work pair. A
        // dir upper is a host directory (e.g. a drive) reopened in this
        // namespace. A tmpfs upper mounts a fresh tmpfs at the destination
        // (except "/", which reuses the root tmpfs). TMPFS IS RAM, so callers
        // that need real scratch pass a drive instead.
        var base_dir: ?std.Io.Dir = null;
        defer if (base_dir) |*d| d.close(io);
        var base_fd: i32 = root_tmpfs.handle;
        var base_owned = false;
        switch (oc.upper) {
            .dir => |fd| {
                base_fd = try reopenFd(fd);
                base_owned = true;
            },
            .tmpfs => |size| {
                if (std.mem.eql(u8, mount_cfg.dst, "/")) {
                    // The root tmpfs mounted by mountTmpfsRoot is already the
                    // "/" overlay's upper base, so `size` does not apply here;
                    // a caller that needs a larger "/" upper passes a drive.
                    base_fd = root_tmpfs.handle;
                } else {
                    try std.Io.Dir.cwd().createDirPath(io, dst_in_root);
                    var sz_buf: [64]u8 = undefined;
                    const data = try std.fmt.bufPrint(&sz_buf, "size={d},mode=755", .{size});
                    try mountRaw("tmpfs", dst_in_root, "tmpfs", 0, data);
                    base_dir = try std.Io.Dir.cwd().openDir(io, dst_in_root, .{});
                    base_fd = base_dir.?.handle;
                }
            },
        }

        // The overlay mount target must exist even when the base is elsewhere.
        try std.Io.Dir.cwd().createDirPath(io, dst_in_root);

        var up_buf: [64]u8 = undefined;
        const upper = try std.fmt.bufPrint(&up_buf, "/proc/self/fd/{d}/.upper", .{base_fd});
        var wk_buf: [64]u8 = undefined;
        const work = try std.fmt.bufPrint(&wk_buf, "/proc/self/fd/{d}/.work", .{base_fd});
        try std.Io.Dir.cwd().createDirPath(io, upper);
        try std.Io.Dir.cwd().createDirPath(io, work);

        // The layer fds were opened by the spawning process, outside this user
        // namespace. overlayfs rejects a layer whose fd was opened by a process
        // in a different user namespace (EINVAL), so re-open each here. The
        // lower fd references the read-only snapshot in the executor's runtime
        // dir, so the path is always resolvable before chroot.
        const lower_fd2 = try reopenFd(oc.lower);

        // lowerdir names the fresh fd via /proc/self/fd (this process's fd
        // table); userxattr is required because we lack CAP_SYS_ADMIN over the
        // trusted.* xattr namespace in a user namespace.
        const data = try std.fmt.allocPrint(
            alloc,
            "lowerdir=/proc/self/fd/{d},upperdir={s},workdir={s},userxattr",
            .{ lower_fd2, upper, work },
        );
        defer alloc.free(data);
        try mountRaw("overlay", dst_in_root, "overlay", 0, data);

        // Step into the new root view: after stacking the "/" overlay, the
        // process's cwd still points at the tmpfs underneath it, so later
        // relative mount destinations (and their upper/work dirs) would land on
        // the hidden tmpfs instead of the merged tree.
        try chdirPath(abs_root);

        closeFd(lower_fd2);
        if (base_owned) closeFd(base_fd);
        closeFd(oc.lower);
        switch (oc.upper) {
            .dir => |fd| closeFd(fd),
            .tmpfs => {},
        }
    }
}

fn unshareUserNamespace() !void {
    try checkSyscall(linux.unshare(linux.CLONE.NEWUSER));
}

fn unshareRemainingNamespaces() !void {
    const flags = linux.CLONE.NEWNS | linux.CLONE.NEWPID | linux.CLONE.NEWUTS | linux.CLONE.NEWIPC | linux.CLONE.NEWNET | linux.CLONE.NEWCGROUP;
    try checkSyscall(linux.unshare(flags));
}

fn writeUserMappings(io: std.Io, uid: linux.uid_t, gid: linux.gid_t) !void {
    // Only the caller's own id is mapped, so setgroups is denied (required by
    // the kernel for an unprivileged gid_map write).
    if (mappingIsEmpty(io, "/proc/self/uid_map")) {
        var uid_map_buf: [64]u8 = undefined;
        const uid_map = try std.fmt.bufPrint(&uid_map_buf, "0 {d} 1\n", .{uid});
        try writeAbsoluteFile(io, "/proc/self/uid_map", uid_map);
    }
    if (mappingIsEmpty(io, "/proc/self/gid_map")) {
        writeAbsoluteFile(io, "/proc/self/setgroups", "deny\n") catch {};
        var gid_map_buf: [64]u8 = undefined;
        const gid_map = try std.fmt.bufPrint(&gid_map_buf, "0 {d} 1\n", .{gid});
        try writeAbsoluteFile(io, "/proc/self/gid_map", gid_map);
    }
}

/// mappingIsEmpty reports whether the id-map file at `path` still has no
/// mapping lines (a previous helper may have written some already).
fn mappingIsEmpty(io: std.Io, path: []const u8) bool {
    var buf: [512]u8 = undefined;
    const data = std.Io.Dir.cwd().readFile(io, path, &buf) catch return true;
    return std.mem.trim(u8, data, " \t\n\r").len == 0;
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
    // The root tmpfs is also the upper layer for a "/" snapshot overlay. It is
    // deliberately small (10 MB) because tmpfs is RAM: the container's rootfs
    // lower is read-only, and a job that needs real writable scratch space
    // should mount a drive (a host-disk-backed directory) rather than depend on
    // a large in-memory root.
    try mountRaw("tmpfs", root, "tmpfs", 0, "size=10m");
    try mountRaw(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, null);
}

/// waitGate blocks until the spawner releases the fork gate (by closing the
/// pipe's write end) or closes the fd. It runs after network setup and before
/// the fork, so the container init is forked only once the spawner has placed
/// the shim in its memory cgroup. A negative fd means no gate.
fn waitGate(fd: config.ShimFD) !void {
    if (fd < 0) return;
    defer closeFd(fd);
    var buf: [1]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &buf, 1);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            else => |e| return errnoToError(e),
        }
    }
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
            // devnull binds the shim's own /dev/null (still visible before
            // chroot) onto the mount point: the container gets a null device
            // without the caller naming any host path.
            .devnull => {
                try prepareMountTarget(io, "/dev/null", dst_in_root);
                try mountRaw("/dev/null", dst_in_root, null, linux.MS.BIND, null);
            },
            // Virtual filesystems are mounted before pivot_root, not after:
            // mounting procfs (and friends) after pivot_root fails with EPERM,
            // while mounting them at the root-prefixed path beforehand works.
            .procfs => {
                try std.Io.Dir.cwd().createDirPath(io, dst_in_root);
                try mountRaw("proc", dst_in_root, "proc", 0, null);
            },
            .sysfs => {
                try std.Io.Dir.cwd().createDirPath(io, dst_in_root);
                try mountRaw("", dst_in_root, "sysfs", 0, null);
            },
            .cgroup2fs => {
                try std.Io.Dir.cwd().createDirPath(io, dst_in_root);
                try mountRaw("", dst_in_root, "cgroup2", 0, null);
            },
            .devpts => {
                try std.Io.Dir.cwd().createDirPath(io, dst_in_root);
                try mountRaw("", dst_in_root, "devpts", 0, "newinstance,ptmxmode=0666");
            },
            .devtmpfs => {
                try std.Io.Dir.cwd().createDirPath(io, dst_in_root);
                try mountRaw("", dst_in_root, "devtmpfs", 0, "mode=755");
            },
            // devnodes binds the standard host device nodes into dst (expected
            // /dev) and mounts a message-queue filesystem at dst/mqueue. A user
            // namespace cannot mknod device nodes or mount devtmpfs, so
            // runtimes that expect a populated /dev need the nodes bound from
            // the host while it is still visible (before chroot). /dev/tty is
            // in the OCI default device set but binding the host's controlling
            // terminal would expose want's terminal to the container, so it is
            // substituted with /dev/null (the path exists without granting
            // terminal access). See DESIGN.md.
            .devnodes => {
                const nodes = [_]struct { name: []const u8, src: []const u8 }{
                    .{ .name = "null", .src = "/dev/null" },
                    .{ .name = "zero", .src = "/dev/zero" },
                    .{ .name = "full", .src = "/dev/full" },
                    .{ .name = "random", .src = "/dev/random" },
                    .{ .name = "urandom", .src = "/dev/urandom" },
                    .{ .name = "tty", .src = "/dev/null" },
                };
                try std.Io.Dir.cwd().createDirPath(io, dst_in_root);
                for (nodes) |node| {
                    const dst = try std.mem.concat(alloc, u8, &.{ dst_in_root, "/", node.name });
                    defer alloc.free(dst);
                    // A host may lack one of the standard nodes (a minimal
                    // sandbox often has no /dev/full). Bind /dev/null in its
                    // place so the container still gets the expected path
                    // instead of failing the whole run; /dev/tty is already
                    // substituted for the same reason.
                    const src = blk: {
                        _ = std.Io.Dir.cwd().statFile(io, node.src, .{}) catch break :blk "/dev/null";
                        break :blk node.src;
                    };
                    try prepareMountTarget(io, src, dst);
                    try mountRaw(src, dst, null, linux.MS.BIND, null);
                }
                const mqueue = try std.mem.concat(alloc, u8, &.{ dst_in_root, "/mqueue" });
                defer alloc.free(mqueue);
                try std.Io.Dir.cwd().createDirPath(io, mqueue);
                try mountRaw("", mqueue, "mqueue", 0, null);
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
            .symlink => |target| {
                const parent = std.fs.path.dirname(dst) orelse return error.InvalidMountDestination;
                try std.Io.Dir.cwd().createDirPath(io, parent);
                const target_z = try std.heap.smp_allocator.dupeSentinel(u8, target, 0);
                defer std.heap.smp_allocator.free(target_z);
                const dst_z = try std.heap.smp_allocator.dupeSentinel(u8, dst, 0);
                defer std.heap.smp_allocator.free(dst_z);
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

/// enterRoot makes the container's root the process root using pivot_root(2)
/// rather than chroot(2). Linux returns EPERM for unshare(CLONE_NEWUSER) from
/// inside a chroot whose root is not on the initial root filesystem, so a
/// chrooted container cannot create a user namespace and therefore cannot
/// spawn nested containers. pivot_root changes the root mount without setting
/// the chroot flag, so nested containers work. cwd is already the new root (a
/// mount point established by mountRootfsForConfig); the old root is stacked
/// at .oldroot and detached.
fn enterRoot(io: std.Io, root: []const u8) !void {
    // pivot_root requires the new root and its parent to be private mounts; a
    // shared parent would propagate the move and be rejected.
    try mountRaw(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, null);

    // Stack the old root under the new root at .oldroot, then detach it. The
    // pivot_root(".", ".") shorthand leaves the process rooted on the detached
    // old root, which makes subsequent mounts (e.g. procfs) fail with EPERM; a
    // named put_old directory avoids that.
    const old_rel = try std.heap.smp_allocator.dupeSentinel(u8, ".oldroot", 0);
    defer std.heap.smp_allocator.free(old_rel);
    try std.Io.Dir.cwd().createDirPath(io, old_rel);

    const root_z = try std.heap.smp_allocator.dupeSentinel(u8, root, 0);
    defer std.heap.smp_allocator.free(root_z);
    try checkSyscall(linux.chdir(root_z.ptr));

    const dot_z = try std.heap.smp_allocator.dupeSentinel(u8, ".", 0);
    defer std.heap.smp_allocator.free(dot_z);
    try checkSyscall(linux.pivot_root(dot_z.ptr, old_rel.ptr));

    const old_abs = try std.heap.smp_allocator.dupeSentinel(u8, "/.oldroot", 0);
    defer std.heap.smp_allocator.free(old_abs);
    try checkSyscall(linux.umount2(old_abs.ptr, linux.MNT.DETACH));
    _ = linux.rmdir(old_abs.ptr);

    const slash_z = try std.heap.smp_allocator.dupeSentinel(u8, "/", 0);
    defer std.heap.smp_allocator.free(slash_z);
    try checkSyscall(linux.chdir(slash_z.ptr));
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

fn seedSeededMounts(io: std.Io, mounts: []const config.Mount) !void {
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
                    // A seeded mount is a small read-only base copied into RAM;
                    // keep it modest (10 MB) because tmpfs is memory. A job that
                    // needs large writable scratch space should mount a drive.
                    try mountRaw("tmpfs", mc.dst, "tmpfs", 0, "size=10m,mode=755");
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
        const dst_path = try std.fmt.allocPrint(std.heap.smp_allocator, "{s}/{s}", .{ dst, name });
        defer std.heap.smp_allocator.free(dst_path);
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
                defer std.heap.smp_allocator.free(target);
                try symlinkAtRaw(target, dst_path);
            },
            else => {}, // other special files are skipped.
        }
    }
}

fn readLinkAtFd(fd: i32, name: []const u8) ![]u8 {
    const z = try std.heap.smp_allocator.dupeSentinel(u8, name, 0);
    defer std.heap.smp_allocator.free(z);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = linux.readlinkat(fd, z.ptr, &buf, buf.len);
    try checkSyscall(n);
    return std.heap.smp_allocator.dupe(u8, buf[0..@intCast(n)]);
}

fn symlinkAtRaw(target: []const u8, dst_path: []const u8) !void {
    const target_z = try std.heap.smp_allocator.dupeSentinel(u8, target, 0);
    defer std.heap.smp_allocator.free(target_z);
    const dst_z = try std.heap.smp_allocator.dupeSentinel(u8, dst_path, 0);
    defer std.heap.smp_allocator.free(dst_z);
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

/// reopenFd re-opens the directory named by an inherited `fd` in this process
/// (and therefore this user namespace), returning the fresh fd. overlayfs
/// rejects a layer whose fd was opened by a process in another user namespace,
/// and the caller's fds always are, so every overlay lower/upper is reopened
/// through its /proc/self/fd path before the mount. The fd is read-only:
/// opening a directory O_RDWR is EISDIR, and the mode does not restrict
/// resolving paths under /proc/self/fd/<fd> or mkdir'ing the upper/work there.
fn reopenFd(fd: i32) !i32 {
    var proc_buf: [64]u8 = undefined;
    const proc_path = try std.fmt.bufPrint(&proc_buf, "/proc/self/fd/{d}", .{fd});
    const proc_z = try std.heap.smp_allocator.dupeSentinel(u8, proc_path, 0);
    defer std.heap.smp_allocator.free(proc_z);
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const link_n = linux.readlinkat(linux.AT.FDCWD, proc_z.ptr, &link_buf, link_buf.len);
    try checkSyscall(link_n);
    return openatFd(linux.AT.FDCWD, link_buf[0..@intCast(link_n)], .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
    });
}

fn openatFd(dirfd: i32, path: []const u8, flags: linux.O) !i32 {
    const z = try std.heap.smp_allocator.dupeSentinel(u8, path, 0);
    defer std.heap.smp_allocator.free(z);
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
        const wd_z = try std.heap.smp_allocator.dupeSentinel(u8, cfg.wd, 0);
        defer std.heap.smp_allocator.free(wd_z);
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
            const p_z = try std.heap.smp_allocator.dupeSentinel(u8, p, 0);
            defer std.heap.smp_allocator.free(p_z);
            const rc = linux.execve(p_z.ptr, @ptrCast(argv.items.ptr), @ptrCast(envp.items.ptr));
            try checkSyscall(rc);
        },
    }
}

fn mountRaw(source: ?[]const u8, target: []const u8, fstype: ?[]const u8, flags: u32, data: ?[]const u8) !void {
    const source_z = if (source) |s| try std.heap.smp_allocator.dupeSentinel(u8, s, 0) else null;
    defer if (source_z) |s| std.heap.smp_allocator.free(s);

    const target_z = try std.heap.smp_allocator.dupeSentinel(u8, target, 0);
    defer std.heap.smp_allocator.free(target_z);

    const fstype_z = if (fstype) |t| try std.heap.smp_allocator.dupeSentinel(u8, t, 0) else null;
    defer if (fstype_z) |t| std.heap.smp_allocator.free(t);

    const data_z = if (data) |d| try std.heap.smp_allocator.dupeSentinel(u8, d, 0) else null;
    defer if (data_z) |d| std.heap.smp_allocator.free(d);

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
