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
pub fn watch(io: std.Io, path: []const u8) Outcome {
    const fd = connectRetry(io, path) catch return .unknown;
    defer _ = linux.close(fd);

    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    // The greeting is the first line; discard it, then enable capabilities so
    // QEMU sends events.
    _ = nextLine(fd, &buf, &len);
    if (!sendAll(fd, "{\"execute\":\"qmp_capabilities\"}\n")) return .unknown;

    while (nextLine(fd, &buf, &len)) |line| {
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
/// finishes creating it.
fn connectRetry(io: std.Io, path: []const u8) !i32 {
    for (0..1000) |_| {
        if (connect(path)) |fd| {
            return fd;
        } else |_| {}
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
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

/// nextLine returns the next newline-terminated line from `fd`, draining it
/// from the persistent buffer `buf`/`len`. It returns null on EOF or error.
fn nextLine(fd: i32, buf: []u8, len: *usize) ?[]const u8 {
    while (true) {
        if (std.mem.indexOfScalar(u8, buf[0..len.*], '\n')) |nl| {
            const line = buf[0..nl];
            const rest = len.* - nl - 1;
            std.mem.copyForwards(u8, buf[0..rest], buf[nl + 1 .. len.*]);
            len.* = rest;
            return line;
        }
        if (len.* == buf.len) return null; // line too long: give up
        const n = linux.read(fd, buf[len.*..].ptr, buf.len - len.*);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return null,
        }
        if (n == 0) return null;
        len.* += n;
    }
}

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
