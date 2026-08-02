const std = @import("std");
const os = std.os;
const git = @import("git.zig");

const MAX_EVENTS = 64;

pub const LiveFS = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    inotify_fd: i32,
    thread: ?std.Thread,
    stop_pipe: [2]i32,
    event_queue: EventQueue,

    const EventQueue = struct {
        queue: std.Io.Queue([std.fs.max_path_bytes]u8),
        buf: [MAX_EVENTS][std.fs.max_path_bytes]u8,

        fn create() EventQueue {
            var eq: EventQueue = undefined;
            eq.queue = std.Io.Queue([std.fs.max_path_bytes]u8).init(&eq.buf);
            return eq;
        }

        fn push(self: *EventQueue, io: std.Io, path: []const u8) void {
            var item: [std.fs.max_path_bytes]u8 = undefined;
            @memcpy(item[0..path.len], path);
            item[path.len] = 0;
            _ = self.queue.putUncancelable(io, &.{item}, 0) catch return;
        }

        fn pop(self: *EventQueue, io: std.Io, buf: []u8) ?[]u8 {
            var items: [1][std.fs.max_path_bytes]u8 = undefined;
            const n = self.queue.get(io, &items, 0) catch return null;
            if (n == 0) return null;
            const event_str = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&items[0])), 0);
            @memcpy(buf[0..event_str.len], event_str);
            return buf[0..event_str.len];
        }
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !LiveFS {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = try std.Io.Dir.realPath(dir, io, &cwd_buf);
        const wd_path = cwd_buf[0..cwd_len];

        const ifd_raw = os.linux.inotify_init1(0);
        if (@as(isize, @bitCast(ifd_raw)) < 0) return error.InotifyInitFailed;
        const inotify_fd: i32 = @intCast(ifd_raw);
        errdefer _ = os.linux.close(inotify_fd);

        var gitignore = try git.Gitignore.load(allocator, wd_path);
        defer gitignore.deinit();

        var walk_dir = try std.Io.Dir.openDirAbsolute(io, wd_path, .{ .iterate = true });
        defer walk_dir.close(io);

        var walker = try walk_dir.walk(allocator);
        defer walker.deinit();

        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (gitignore.matches(entry.path)) continue;

            const abs_path = try std.fs.path.joinZ(allocator, &.{ wd_path, entry.path });
            defer allocator.free(abs_path);

            const dir_path = std.fs.path.dirname(abs_path) orelse continue;
            const dir_path_z = try allocator.dupeZ(u8, dir_path);
            defer allocator.free(dir_path_z);

            const mask = os.linux.IN.CLOSE_WRITE | os.linux.IN.DELETE | os.linux.IN.EXCL_UNLINK | os.linux.IN.MOVED_TO;
            const wd_raw = os.linux.inotify_add_watch(inotify_fd, dir_path_z.ptr, mask);
            _ = @as(isize, @bitCast(wd_raw));
        }

        var pipe_fds: [2]i32 = undefined;
        const pipe_raw = os.linux.pipe(&pipe_fds);
        if (@as(isize, @bitCast(pipe_raw)) < 0) {
            _ = os.linux.close(inotify_fd);
            return error.PipeFailed;
        }

        var self = LiveFS{
            .allocator = allocator,
            .io = io,
            .inotify_fd = inotify_fd,
            .thread = null,
            .stop_pipe = pipe_fds,
            .event_queue = EventQueue.create(),
        };

        const thread = try std.Thread.spawn(.{}, threadMain, .{&self});
        self.thread = thread;

        return self;
    }

    pub fn deinit(self: *LiveFS) void {
        _ = os.linux.write(self.stop_pipe[1], &.{1}, 1);
        if (self.thread) |t| t.join();
        _ = os.linux.close(self.inotify_fd);
        _ = os.linux.close(self.stop_pipe[0]);
        _ = os.linux.close(self.stop_pipe[1]);
    }

    pub fn poll(self: *LiveFS, buf: []u8) ?[]const u8 {
        return self.event_queue.pop(self.io, buf);
    }

    fn threadMain(self: *LiveFS) void {
        defer self.event_queue.queue.close(self.io);

        var buf: [4096]u8 align(@alignOf(os.linux.inotify_event)) = undefined;

        var fds = [_]os.linux.pollfd{
            .{ .fd = self.inotify_fd, .events = os.linux.POLL.IN, .revents = 0 },
            .{ .fd = self.stop_pipe[0], .events = os.linux.POLL.IN, .revents = 0 },
        };

        while (true) {
            _ = os.linux.poll(@as([*]os.linux.pollfd, @ptrCast(&fds)), fds.len, -1);

            if (fds[1].revents != 0) break;

            if (fds[0].revents != 0) {
                fds[0].revents = 0;
                const n = os.linux.read(self.inotify_fd, @ptrCast(&buf), buf.len);
                if (@as(isize, @bitCast(n)) < 0) break;

                var ptr: [*]u8 = &buf;
                const end_ptr = ptr + n;
                while (@intFromPtr(ptr) < @intFromPtr(end_ptr)) {
                    const event: *os.linux.inotify_event = @ptrCast(@alignCast(ptr));
                    const name_buf = ptr + @sizeOf(os.linux.inotify_event);
                    const name = std.mem.span(@as([*:0]u8, @ptrCast(name_buf)));

                    self.event_queue.push(self.io, name);

                    ptr = @alignCast(ptr + @sizeOf(os.linux.inotify_event) + event.len);
                }
            }
        }
    }
};