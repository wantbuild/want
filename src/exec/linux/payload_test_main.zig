const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) return error.InvalidArguments;

    if (std.mem.eql(u8, args[1], "cat")) {
        // cat <src> <dst>: copies the file at src to dst.
        if (args.len < 4) return error.InvalidArguments;
        var src = try std.Io.Dir.openFileAbsolute(io, args[2], .{});
        defer src.close(io);
        var dst = try std.Io.Dir.createFileAbsolute(io, args[3], .{ .read = true, .truncate = true });
        defer dst.close(io);
        try copyFile(io, src, dst);
        return;
    }

    if (std.mem.eql(u8, args[1], "check")) {
        // check <path> <expected>: exits 0 iff the file's contents match.
        if (args.len < 4) return error.InvalidArguments;
        var f = try std.Io.Dir.openFileAbsolute(io, args[2], .{});
        defer f.close(io);
        var buf: [4096]u8 = undefined;
        const contents = try readFileAll(io, f, &buf);
        if (!std.mem.eql(u8, contents, args[3])) {
            std.process.exit(1);
        }
        return;
    }

    if (std.mem.eql(u8, args[1], "sleep")) {
        // sleep <path> <seconds>: touch <path> (so the spawner knows the
        // container is up), then loop until killed. Used by cancellation and
        // leak tests: the payload only ends when its process group is killed.
        if (args.len < 4) return error.InvalidArguments;
        var file = try std.Io.Dir.createFileAbsolute(io, args[2], .{ .read = true, .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, "up\n");

        const deadline = std.Io.Timestamp.now(io, .real).toMilliseconds() + 60_000;
        while (std.Io.Timestamp.now(io, .real).toMilliseconds() < deadline) {
            const req: std.os.linux.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
            _ = std.os.linux.nanosleep(&req, null);
        }
        std.process.exit(42);
    }

    if (std.mem.eql(u8, args[1], "alloc")) {
        // alloc <mib>: allocate and fault in <mib> MiB, then exit 0. Under a
        // memory cap the kernel OOM-kills the process instead.
        if (args.len < 3) return error.InvalidArguments;
        const mib = try std.fmt.parseInt(usize, args[2], 10);
        const buf = try std.heap.page_allocator.alloc(u8, mib * 1024 * 1024);
        defer std.heap.page_allocator.free(buf);
        var i: usize = 0;
        while (i < buf.len) : (i += 4096) buf[i] = 1;
        std.mem.doNotOptimizeAway(buf);
        return;
    }

    if (std.mem.eql(u8, args[1], "iface")) {
        // iface <name>: exits 0 iff the named interface exists and is up.
        if (args.len < 3) return error.InvalidArguments;
        var req: std.os.linux.ifreq = std.mem.zeroes(std.os.linux.ifreq);
        if (args[2].len == 0 or args[2].len >= std.os.linux.IFNAMESIZE) return error.InvalidArguments;
        @memcpy(req.ifrn.name[0..args[2].len], args[2]);
        const fd = std.os.linux.socket(std.os.linux.AF.INET, std.os.linux.SOCK.DGRAM, 0);
        if (std.posix.errno(fd) != .SUCCESS) return error.SocketFailed;
        defer _ = std.os.linux.close(@intCast(fd));
        if (std.posix.errno(std.os.linux.ioctl(@intCast(fd), std.os.linux.SIOCGIFFLAGS, @intFromPtr(&req))) != .SUCCESS)
            return error.IoctlFailed;
        if (!req.ifru.flags.UP) std.process.exit(1);
        return;
    }

    if (std.mem.eql(u8, args[1], "noiface")) {
        // noiface <name>: exits 0 iff the named interface is absent, 1 if it
        // exists. Used to assert a container was not given an interface.
        if (args.len < 3) return error.InvalidArguments;
        var req: std.os.linux.ifreq = std.mem.zeroes(std.os.linux.ifreq);
        if (args[2].len == 0 or args[2].len >= std.os.linux.IFNAMESIZE) return error.InvalidArguments;
        @memcpy(req.ifrn.name[0..args[2].len], args[2]);
        const fd = std.os.linux.socket(std.os.linux.AF.INET, std.os.linux.SOCK.DGRAM, 0);
        if (std.posix.errno(fd) != .SUCCESS) return error.SocketFailed;
        defer _ = std.os.linux.close(@intCast(fd));
        if (std.posix.errno(std.os.linux.ioctl(@intCast(fd), std.os.linux.SIOCGIFFLAGS, @intFromPtr(&req))) == .SUCCESS)
            std.process.exit(1);
        return;
    }

    if (std.mem.eql(u8, args[1], "connect")) {
        // connect <ipv4> <port> <dst>: opens a TCP connection through the
        // container's interface, reads until EOF, and writes the bytes to dst.
        if (args.len < 5) return error.InvalidArguments;
        const ip = try parseIpv4(args[2]);
        const port = try std.fmt.parseInt(u16, args[3], 10);

        const sfd = std.os.linux.socket(std.os.linux.AF.INET, std.os.linux.SOCK.STREAM, 0);
        if (std.posix.errno(sfd) != .SUCCESS) return error.SocketFailed;
        const fd: i32 = @intCast(sfd);
        defer _ = std.os.linux.close(fd);

        var addr: std.os.linux.sockaddr.in = .{ .family = std.os.linux.AF.INET, .port = 0, .addr = 0 };
        addr.port = std.mem.nativeToBig(u16, port);
        @memcpy(std.mem.asBytes(&addr.addr), &ip);
        if (std.posix.errno(std.os.linux.connect(fd, @ptrCast(&addr), @sizeOf(std.os.linux.sockaddr.in))) != .SUCCESS)
            return error.ConnectFailed;

        var out = try std.Io.Dir.createFileAbsolute(io, args[4], .{ .read = true, .truncate = true });
        defer out.close(io);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = std.os.linux.read(fd, &buf, buf.len);
            switch (std.posix.errno(n)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.ReadFailed,
            }
            if (n == 0) break;
            try out.writeStreamingAll(io, buf[0..n]);
        }
        return;
    }

    if (std.mem.eql(u8, args[1], "udp")) {
        // udp <ipv4> <port>: sends one datagram and exits. Used to exercise
        // the observe-only network path without blocking on a connect.
        if (args.len < 4) return error.InvalidArguments;
        const ip = try parseIpv4(args[2]);
        const port = try std.fmt.parseInt(u16, args[3], 10);

        const sfd = std.os.linux.socket(std.os.linux.AF.INET, std.os.linux.SOCK.DGRAM, 0);
        if (std.posix.errno(sfd) != .SUCCESS) return error.SocketFailed;
        const fd: i32 = @intCast(sfd);
        defer _ = std.os.linux.close(fd);

        var addr: std.os.linux.sockaddr.in = .{ .family = std.os.linux.AF.INET, .port = 0, .addr = 0 };
        addr.port = std.mem.nativeToBig(u16, port);
        @memcpy(std.mem.asBytes(&addr.addr), &ip);
        if (std.posix.errno(std.os.linux.connect(fd, @ptrCast(&addr), @sizeOf(std.os.linux.sockaddr.in))) != .SUCCESS)
            return error.ConnectFailed;

        const msg = "demo";
        _ = std.os.linux.write(fd, msg.ptr, msg.len);
        return;
    }

    var file = try std.Io.Dir.createFileAbsolute(io, args[1], .{ .read = true, .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, "spawn-ok\n");
}

fn parseIpv4(s: []const u8) ![4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i >= 4) return error.InvalidAddress;
        out[i] = try std.fmt.parseInt(u8, part, 10);
    }
    if (i != 4) return error.InvalidAddress;
    return out;
}

fn copyFile(io: std.Io, src: std.Io.File, dst: std.Io.File) !void {
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = src.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try dst.writeStreamingAll(io, buf[0..n]);
    }
}

fn readFileAll(io: std.Io, f: std.Io.File, buf: []u8) ![]u8 {
    var off: usize = 0;
    while (off < buf.len) {
        const n = f.readStreaming(io, &.{buf[off..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        off += n;
    }
    return buf[0..off];
}
