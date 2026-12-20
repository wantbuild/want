//! qmp.zig reads QEMU's QMP monitor to classify why a VM stopped. QEMU's
//! process exit code alone cannot distinguish a guest that powered off (a
//! success) from one that reset, because both can end with status 0. The
//! executor runs QEMU with `-qmp unix:...` and `-no-shutdown` and watches the
//! monitor: a guest shutdown (`SHUTDOWN` with reason `guest-shutdown`) is the
//! success signal; a reset, panic, or watchdog is a failure.
const std = @import("std");
const linux = std.os.linux;

/// Outcome is what the monitor said about why the VM stopped.
pub const Outcome = enum(u8) {
    /// No terminal event: QEMU exited on its own (a VMM or host failure).
    unknown = 0,
    /// The guest asked to power off: a clean stop.
    success = 1,
    /// The guest reset, panicked, or hit a watchdog: not a clean stop.
    failure = 2,
};

/// watch connects to the QMP socket at `path` and blocks until a terminal
/// event arrives or the connection closes. It returns success on a guest
/// shutdown, failure on a reset/panic/watchdog event, and unknown if the
/// connection ends without one.
pub fn watch(path: []const u8) Outcome {
    const fd = connectRetry(path) catch return .unknown;
    defer _ = linux.close(fd);

    var reader = LineReader{ .fd = fd };
    // The greeting is the first line; discard it, then enable capabilities so
    // QEMU sends events.
    _ = reader.next();
    if (!sendAll(fd, "{\"execute\":\"qmp_capabilities\"}\n")) return .unknown;

    while (reader.next()) |line| {
        if (classify(line)) |outcome| return outcome;
    }
    return .unknown;
}

/// classify returns the outcome a QMP event line carries, or null when the
/// line is not a terminal event. The event names and reasons are QEMU's
/// documented QMP enums.
fn classify(line: []const u8) ?Outcome {
    if (std.mem.indexOf(u8, line, "\"event\": \"SHUTDOWN\"") != null and
        std.mem.indexOf(u8, line, "\"reason\": \"guest-shutdown\"") != null)
    {
        return .success;
    }
    if (std.mem.indexOf(u8, line, "\"event\": \"RESET\"") != null) return .failure;
    if (std.mem.indexOf(u8, line, "\"event\": \"GUEST_PANICKED\"") != null) return .failure;
    if (std.mem.indexOf(u8, line, "\"event\": \"WATCHDOG\"") != null) return .failure;
    return null;
}

/// connectRetry connects to the unix socket at `path`, retrying while QEMU
/// finishes creating it. It runs on a raw OS thread, so it sleeps with a plain
/// nanosleep instead of routing through the system's async Io runtime.
fn connectRetry(path: []const u8) !i32 {
    const req: linux.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
    for (0..1000) |_| {
        if (connect(path)) |fd| {
            return fd;
        } else |_| {}
        _ = linux.nanosleep(&req, null);
    }
    return error.ConnectTimeout;
}

fn connect(path: []const u8) !i32 {
    const raw = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(raw) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(raw);
    errdefer _ = linux.close(fd);

    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len);
    if (linux.errno(linux.connect(fd, @ptrCast(&addr), len)) != .SUCCESS) return error.ConnectFailed;
    return fd;
}

/// LineReader reads newline-terminated QMP lines from a socket without
/// invalidating a returned line until the next call. A single read can contain
/// several events, so compacting the buffer before the caller consumes the
/// current line would corrupt it.
const LineReader = struct {
    fd: i32,
    buf: [4096]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    /// next returns the next line, or null on EOF/error/overlong line.
    fn next(self: *LineReader) ?[]const u8 {
        while (true) {
            if (std.mem.indexOfScalar(u8, self.buf[self.start..self.end], '\n')) |rel| {
                const nl = self.start + rel;
                const line = self.buf[self.start..nl];
                self.start = nl + 1;
                if (self.start == self.end) {
                    self.start = 0;
                    self.end = 0;
                }
                return line;
            }
            if (self.start > 0) {
                const n = self.end - self.start;
                std.mem.copyForwards(u8, self.buf[0..n], self.buf[self.start..self.end]);
                self.start = 0;
                self.end = n;
            }
            if (self.end == self.buf.len) return null; // line too long: give up
            const n = linux.read(self.fd, self.buf[self.end..].ptr, self.buf.len - self.end);
            switch (linux.errno(n)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return null,
            }
            if (n == 0) return null;
            self.end += n;
        }
    }
};

fn sendAll(fd: i32, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = linux.write(fd, data[off..].ptr, data.len - off);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return false,
        }
        if (n == 0) return false;
        off += n;
    }
    return true;
}
