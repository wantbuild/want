const std = @import("std");
const os = std.os;

const MAX_EVENTS = 64;

pub const LiveFS = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    thread: ?std.Thread,
    ctx: *ThreadCtx,

    const ThreadCtx = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        inotify_fd: i32,
        stop_pipe: [2]i32,
        event_queue: std.Io.Queue([std.fs.max_path_bytes]u8),
        event_queue_buf: [MAX_EVENTS][std.fs.max_path_bytes]u8,
        wd_paths: std.AutoHashMapUnmanaged(i32, []const u8),
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !LiveFS {
        var ctx = try allocator.create(ThreadCtx);
        errdefer allocator.destroy(ctx);
        ctx.* = .{
            .allocator = allocator,
            .io = io,
            .inotify_fd = -1,
            .stop_pipe = .{ -1, -1 },
            .event_queue = undefined,
            .event_queue_buf = undefined,
            .wd_paths = .{},
        };
        ctx.event_queue = std.Io.Queue([std.fs.max_path_bytes]u8).init(&ctx.event_queue_buf);
        errdefer {
            deinitCtx(ctx);
            allocator.destroy(ctx);
        }

        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = try std.Io.Dir.realPath(dir, io, &cwd_buf);
        const wd_path = cwd_buf[0..cwd_len];

        const ifd_raw = os.linux.inotify_init1(0);
        if (@as(isize, @bitCast(ifd_raw)) < 0) return error.InotifyInitFailed;
        ctx.inotify_fd = @intCast(ifd_raw);

        var pipe_fds: [2]i32 = undefined;
        const pipe_raw = os.linux.pipe(&pipe_fds);
        if (@as(isize, @bitCast(pipe_raw)) < 0) return error.PipeFailed;
        ctx.stop_pipe = pipe_fds;

        try addWatch(ctx, wd_path, "");

        var walk_dir = try std.Io.Dir.openDirAbsolute(io, wd_path, .{ .iterate = true });
        defer walk_dir.close(io);

        var walker = try walk_dir.walk(allocator);
        defer walker.deinit();

        while (try walker.next(io)) |entry| {
            if (entry.kind != .directory) continue;

            const abs_path_z = try std.fs.path.joinZ(allocator, &.{ wd_path, entry.path });
            defer allocator.free(abs_path_z);

            try addWatch(ctx, abs_path_z, entry.path);
        }

        // The inotify watcher is a blocking poll/read loop, so it must run on a
        // real OS thread (not as an `Io` fiber). This is the single intentional
        // raw thread — it is backend-independent and used under both Evented and
        // Threaded. It hands events back to the loop via the cross-thread-safe
        // `Io.Queue`; `poll()` drains that queue on the loop side asynchronously.
        const thread = std.Thread.spawn(.{}, workerMain, .{ctx}) catch |err| {
            // The errdefer above deinits and frees `ctx`.
            return err;
        };
        return .{ .allocator = allocator, .io = io, .thread = thread, .ctx = ctx };
    }

    pub fn deinit(self: *LiveFS) void {
        // Signal the watcher thread to stop (wakes its block on poll), then join.
        if (self.ctx.stop_pipe[1] >= 0) {
            _ = os.linux.write(self.ctx.stop_pipe[1], &.{1}, 1);
        }
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }

        deinitCtx(self.ctx);
        self.allocator.destroy(self.ctx);
        self.* = undefined;
    }

    pub fn poll(self: *LiveFS, buf: []u8) ?[]const u8 {
        var items: [1][std.fs.max_path_bytes]u8 = undefined;
        const n = self.ctx.event_queue.get(self.io, &items, 0) catch return null;
        if (n == 0) return null;
        const event_str = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&items[0])), 0);
        @memcpy(buf[0..event_str.len], event_str);
        return buf[0..event_str.len];
    }

    fn addWatch(ctx: *ThreadCtx, abs_dir_path: []const u8, rel_dir_path: []const u8) !void {
        const abs_path_z = try ctx.allocator.dupeSentinel(u8, abs_dir_path, 0);
        defer ctx.allocator.free(abs_path_z);

        const mask = os.linux.IN.CLOSE_WRITE |
            os.linux.IN.CREATE |
            os.linux.IN.DELETE |
            os.linux.IN.MOVED_TO |
            os.linux.IN.MOVED_FROM |
            os.linux.IN.DELETE_SELF |
            os.linux.IN.MOVE_SELF;
        const wd_raw = os.linux.inotify_add_watch(ctx.inotify_fd, abs_path_z.ptr, mask);
        if (@as(isize, @bitCast(wd_raw)) < 0) return error.InotifyAddWatchFailed;
        const wd: i32 = @intCast(wd_raw);

        if (ctx.wd_paths.contains(wd)) return;
        const rel_copy = try ctx.allocator.dupe(u8, rel_dir_path);
        errdefer ctx.allocator.free(rel_copy);
        try ctx.wd_paths.put(ctx.allocator, wd, rel_copy);
    }

    fn workerMain(ctx: *ThreadCtx) void {
        defer ctx.event_queue.close(ctx.io);

        var buf: [4096]u8 align(@alignOf(os.linux.inotify_event)) = undefined;

        var fds = [_]os.linux.pollfd{
            .{ .fd = ctx.inotify_fd, .events = os.linux.POLL.IN, .revents = 0 },
            .{ .fd = ctx.stop_pipe[0], .events = os.linux.POLL.IN, .revents = 0 },
        };

        while (true) {
            _ = os.linux.poll(@as([*]os.linux.pollfd, @ptrCast(&fds)), fds.len, -1);

            if (fds[1].revents != 0) break;

            if (fds[0].revents != 0) {
                fds[0].revents = 0;
                const n = os.linux.read(ctx.inotify_fd, @ptrCast(&buf), buf.len);
                if (@as(isize, @bitCast(n)) < 0) break;

                var ptr: [*]u8 = &buf;
                const end_ptr = ptr + n;
                while (@intFromPtr(ptr) < @intFromPtr(end_ptr)) {
                    const event: *os.linux.inotify_event = @ptrCast(@alignCast(ptr));

                    const dir_rel = ctx.wd_paths.get(event.wd) orelse "";
                    const name_buf = ptr + @sizeOf(os.linux.inotify_event);
                    const name = if (event.len > 0)
                        std.mem.sliceTo(@as([*:0]u8, @ptrCast(name_buf)), 0)
                    else
                        "";

                    if (name.len > 0) {
                        var item: [std.fs.max_path_bytes]u8 = @splat(0);
                        var cursor: usize = 0;
                        if (dir_rel.len > 0) {
                            if (dir_rel.len + 1 >= item.len) {
                                ptr = @alignCast(ptr + @sizeOf(os.linux.inotify_event) + event.len);
                                continue;
                            }
                            @memcpy(item[cursor .. cursor + dir_rel.len], dir_rel);
                            cursor += dir_rel.len;
                            item[cursor] = '/';
                            cursor += 1;
                        }
                        if (cursor + name.len >= item.len) {
                            ptr = @alignCast(ptr + @sizeOf(os.linux.inotify_event) + event.len);
                            continue;
                        }
                        @memcpy(item[cursor .. cursor + name.len], name);
                        cursor += name.len;
                        item[cursor] = 0;

                        _ = ctx.event_queue.putUncancelable(ctx.io, &.{item}, 0) catch {};
                    }

                    ptr = @alignCast(ptr + @sizeOf(os.linux.inotify_event) + event.len);
                }
            }
        }
    }

    fn deinitCtx(ctx: *ThreadCtx) void {
        var it = ctx.wd_paths.valueIterator();
        while (it.next()) |rel_path| {
            ctx.allocator.free(rel_path.*);
        }
        ctx.wd_paths.deinit(ctx.allocator);

        if (ctx.inotify_fd >= 0) _ = os.linux.close(ctx.inotify_fd);
        if (ctx.stop_pipe[0] >= 0) _ = os.linux.close(ctx.stop_pipe[0]);
        if (ctx.stop_pipe[1] >= 0) _ = os.linux.close(ctx.stop_pipe[1]);
    }
};
