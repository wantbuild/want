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

    var file = try std.Io.Dir.createFileAbsolute(io, args[1], .{ .read = true, .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, "spawn-ok\n");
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
