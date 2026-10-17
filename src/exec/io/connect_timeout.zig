//! connect_timeout is the download executor's connect deadline.
//!
//! Each `download.*` HTTP client runs on a TimeoutIo (see wrap): a std.Io
//! whose netConnectIp abandons a TCP connect that has not been established
//! within `connect_deadline`. Multipart downloads race several mirrors over
//! one file; without a deadline, one unreachable mirror's SYN can stall a
//! HEAD probe or a chunk range — and the probe teardown waiting on it — for
//! the kernel's connect timeout, minutes later. The deadline turns that into
//! error.Timeout, the URL is dropped from the attempt, and the remaining
//! mirrors finish the download.
//!
//! The deadline cannot ride on IpAddress.ConnectOptions.timeout: Io.Threaded
//! (the process-wide io here) panics on it (ziglang/zig#25747), and
//! std.http.Client does not pass a connect timeout down at all. So the
//! connect is driven directly here: a non-blocking socket, polled until it is
//! writable or the deadline passes, on POSIX. Other modes, and platforms
//! without POSIX non-blocking sockets, fall back to the base io's connect
//! (untimed). The caller's task cancelation is observed between polls, so a
//! canceled download abandons its connects promptly.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const io_forward = @import("io_forward.zig");

/// connect_deadline is how long a single TCP connect may take before it is
/// abandoned with error.Timeout. Tests shorten it (see download_test.zig) so
/// their blackhole mirror is cheap; production runs the 5-second default.
pub var connect_deadline: std.Io.Duration = .fromSeconds(5);

/// poll_slice_ms is how long one poll waits before the deadline and the
/// caller's cancelation are re-checked. A ready socket ends the wait
/// immediately, so this only bounds the latency of giving up.
const poll_slice_ms: i32 = 20;

/// socket_flags_unsupported: Darwin and Haiku reject SOCK_CLOEXEC in the
/// socket(2) flags; FD_CLOEXEC is set with fcntl instead, as std does.
const socket_flags_unsupported = builtin.os.tag.isDarwin() or builtin.os.tag == .haiku;

/// wrap returns a TimeoutIo over `base`, snapshotting the current
/// connect_deadline. The wrapper (not a copy of it) must outlive every use of
/// its io(): the returned io points at the wrapper's memory.
pub fn wrap(base: std.Io) TimeoutIo {
    return .{ .base = base, .deadline = connect_deadline };
}

/// TimeoutIo wraps a std.Io with a connect deadline.
pub const TimeoutIo = struct {
    base: std.Io,
    deadline: std.Io.Duration,

    pub fn io(self: *TimeoutIo) std.Io {
        return .{ .userdata = self, .vtable = &io_forward.Forward(TimeoutIo).vtable };
    }

    /// netConnectIp establishes `address` within the wrapper's deadline.
    /// ConnectOptions.timeout is ignored: the wrapper's deadline is what
    /// bounds the connect. It is pub for io_forward's Forward contract, not
    /// as a user API.
    pub fn netConnectIp(
        self: *TimeoutIo,
        address: *const std.Io.net.IpAddress,
        options: std.Io.net.IpAddress.ConnectOptions,
    ) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
        // Non-POSIX platforms and non-stream sockets keep the base behavior;
        // only TCP is driven through the non-blocking poll below.
        if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) {
            return self.baseConnect(address, options);
        }
        if (options.mode != .stream) return self.baseConnect(address, options);
        return self.timedConnect(address, options);
    }

    fn baseConnect(
        self: *TimeoutIo,
        address: *const std.Io.net.IpAddress,
        options: std.Io.net.IpAddress.ConnectOptions,
    ) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
        return self.base.vtable.netConnectIp(self.base.userdata, address, options);
    }

    /// timedConnect opens a non-blocking TCP socket, starts the connect, and
    /// waits at most `deadline` for it to become writable. On timeout (or
    /// cancelation) the socket is closed, so nothing outlives the call.
    fn timedConnect(
        self: *TimeoutIo,
        address: *const std.Io.net.IpAddress,
        options: std.Io.net.IpAddress.ConnectOptions,
    ) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
        const family: posix.sa_family_t = switch (address.*) {
            .ip4 => posix.AF.INET,
            .ip6 => posix.AF.INET6,
        };
        const flags: u32 = posix.SOCK.STREAM |
            (if (socket_flags_unsupported) 0 else posix.SOCK.CLOEXEC);
        const protocol: u32 = if (options.protocol) |p| @backingInt(p) else 0;

        const rc = posix.system.socket(family, flags, protocol);
        const fd: posix.fd_t = switch (posix.errno(rc)) {
            .SUCCESS => @intCast(rc),
            .AFNOSUPPORT => return error.AddressFamilyUnsupported,
            .INVAL => return error.ProtocolUnsupportedBySystem,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOBUFS, .NOMEM => return error.SystemResources,
            .PROTONOSUPPORT => return error.ProtocolUnsupportedByAddressFamily,
            .PROTOTYPE => return error.SocketModeUnsupported,
            else => return error.Unexpected,
        };
        errdefer self.closeSocket(fd, address);

        if (socket_flags_unsupported) try setCloexec(fd);
        try setNonblocking(fd, true);

        var storage: PosixAddress = undefined;
        const addr_len = addressToPosix(address, &storage);
        while (true) switch (posix.errno(posix.system.connect(fd, &storage.any, addr_len))) {
            .SUCCESS => break,
            .INTR => try self.base.checkCancel(),
            .INPROGRESS, .AGAIN => {
                try self.waitWritable(fd);
                break;
            },
            else => |err| return connectErrno(err),
        };

        // A writable socket means the connect finished with success or
        // failure; the failure is only in SO_ERROR.
        var sock_err: c_int = 0;
        var err_len: posix.socklen_t = @sizeOf(c_int);
        const opt_rc = posix.system.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, @ptrCast(&sock_err), &err_len);
        if (posix.errno(opt_rc) != .SUCCESS) return error.Unexpected;
        if (sock_err != 0) return connectErrno(@fromBackingInt(@intCast(sock_err)));

        // The consumers of this socket (std.http.Client's streams) expect
        // blocking reads and writes, so restore the blocking flag.
        try setNonblocking(fd, false);
        return .{ .handle = fd, .address = address.* };
    }

    /// waitWritable polls for connect completion until the socket is ready,
    /// the deadline passes, or the calling task is canceled.
    fn waitWritable(self: *TimeoutIo, fd: posix.fd_t) std.Io.net.IpAddress.ConnectError!void {
        const start = std.Io.Timestamp.now(self.base, .awake);
        var fds = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
        while (true) {
            const ready = std.posix.poll(&fds, poll_slice_ms) catch return error.Unexpected;
            if (ready > 0) return;
            try self.base.checkCancel();
            if (start.untilNow(self.base, .awake).nanoseconds >= self.deadline.nanoseconds) {
                return error.Timeout;
            }
        }
    }

    /// closeSocket closes a socket through the base io, so the io's own
    /// bookkeeping (not just the file descriptor) is released.
    fn closeSocket(self: *TimeoutIo, fd: posix.fd_t, address: *const std.Io.net.IpAddress) void {
        var socket = std.Io.net.Socket{ .handle = fd, .address = address.* };
        socket.close(self.base);
    }
};

/// PosixAddress is a sockaddr storage big enough for IPv4 and IPv6, the same
/// shape the std Io implementations use.
const PosixAddress = extern union {
    any: posix.sockaddr,
    in: posix.sockaddr.in,
    in6: posix.sockaddr.in6,
};

fn addressToPosix(a: *const std.Io.net.IpAddress, storage: *PosixAddress) posix.socklen_t {
    return switch (a.*) {
        .ip4 => |ip4| {
            const addr_raw: *align(1) const u32 = @ptrCast(&ip4.bytes);
            storage.in = .{
                .port = std.mem.nativeToBig(u16, ip4.port),
                .addr = addr_raw.*,
            };
            return @sizeOf(posix.sockaddr.in);
        },
        .ip6 => |ip6| {
            storage.in6 = .{
                .port = std.mem.nativeToBig(u16, ip6.port),
                .flowinfo = ip6.flow,
                .addr = ip6.bytes,
                .scope_id = ip6.interface.index,
            };
            return @sizeOf(posix.sockaddr.in6);
        },
    };
}

/// connectErrno maps a connect(2) or SO_ERROR errno into the ConnectError
/// vocabulary the Io interface promises.
fn connectErrno(err: posix.E) std.Io.net.IpAddress.ConnectError {
    return switch (err) {
        .SUCCESS => error.Unexpected, // never passed on a failure path
        .ACCES, .PERM => error.AccessDenied,
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .ALREADY => error.ConnectionPending,
        .BADF, .FAULT, .NOTSOCK => error.Unexpected,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .INPROGRESS, .AGAIN => error.WouldBlock,
        .ISCONN => error.Unexpected, // unreachable on a fresh socket
        .MFILE => error.ProcessFdQuotaExceeded,
        .NETDOWN => error.NetworkDown,
        .NETUNREACH => error.NetworkUnreachable,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => error.SystemResources,
        .TIMEDOUT => error.Timeout,
        else => error.Unexpected,
    };
}

fn setCloexec(fd: posix.fd_t) std.Io.net.IpAddress.ConnectError!void {
    while (true) switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC)))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.Unexpected,
    };
}

/// setNonblocking toggles O_NONBLOCK on an open socket.
fn setNonblocking(fd: posix.fd_t, nonblocking: bool) std.Io.net.IpAddress.ConnectError!void {
    var fl: usize = while (true) {
        const rc = posix.system.fcntl(fd, posix.F.GETFL, @as(u32, 0));
        switch (posix.errno(rc)) {
            .SUCCESS => break @intCast(rc),
            .INTR => continue,
            else => return error.Unexpected,
        }
    };
    const nonblock: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
    if (nonblocking) fl |= nonblock else fl &= ~nonblock;
    while (true) switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, fl))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.Unexpected,
    };
}
