//! Watcher watches a directory tree for filesystem changes with inotify.
//!
//! The inotify poll/read loop is a blocking syscall loop, so it cannot run as
//! an io fiber: it owns one real OS thread (`std.Thread`), independent of the
//! io implementation the rest of the process uses. That thread is the single
//! writer of a cross-thread-safe `std.Io.Queue(Event)`; any `std.Io`
//! implementation can read from that queue and wait on it, because the queue's
//! wait primitive is the `io` the reader passes to `next`/`get`.
//!
//! Every event carries as much of the kernel's report as possible: the
//! root-relative path, the raw inotify mask (including `IN_ISDIR` and
//! `IN_Q_OVERFLOW`), the watch descriptor, and the rename cookie.

const std = @import("std");
const wantignore = @import("wantignore.zig");

/// Event is one filesystem change reported by inotify.
pub const Event = struct {
    /// path_buf/path_len hold the changed entry's path relative to the watch
    /// root, slash-separated (e.g. "src/foo.zig"). The path is empty when the
    /// event is about a watch root or an overflow (see `mask`/`wd`).
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    path_len: u32 = 0,
    /// truncated is true when the path did not fit in `path_buf` (a path
    /// deeper than the OS budget); the prefix is still valid.
    truncated: bool = false,
    /// mask is the raw inotify event mask: the action bits (`IN_CREATE`,
    /// `IN_DELETE`, `IN_MODIFY`, `IN_ATTRIB`, `IN_CLOSE_WRITE`,
    /// `IN_MOVED_FROM`/`IN_MOVED_TO`, `IN_DELETE_SELF`, `IN_MOVE_SELF`,
    /// `IN_IGNORED`) plus `IN_ISDIR` when the subject is a directory, or
    /// `IN_Q_OVERFLOW` when the kernel event queue overflowed.
    mask: u32,
    /// wd is the watch descriptor of the directory that changed, or -1 for an
    /// `IN_Q_OVERFLOW` event.
    wd: i32,
    /// cookie pairs an `IN_MOVED_FROM` with its `IN_MOVED_TO` (0 otherwise).
    cookie: u32,

    /// path returns the changed entry's root-relative path.
    pub fn path(self: *const Event) []const u8 {
        return self.path_buf[0..@intCast(self.path_len)];
    }

    /// isDir reports whether the changed subject is a directory.
    pub fn isDir(self: *const Event) bool {
        return self.mask & std.os.linux.IN.ISDIR != 0;
    }

    /// isOverflow reports whether the kernel dropped events (the queue may be
    /// missing changes).
    pub fn isOverflow(self: *const Event) bool {
        return self.mask & std.os.linux.IN.Q_OVERFLOW != 0;
    }
};

/// Watcher watches one directory and its existing subtree. Build one with
/// `init`; it starts a background thread immediately. `deinit` stops the
/// thread, closes the queue, and frees the watcher.
pub const Watcher = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    thread: ?std.Thread = null,
    /// root_buf/root_len is the absolute, symlink-resolved watch root; event
    /// paths are relative to it.
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root_len: usize = 0,
    inotify_fd: i32 = -1,
    /// stop_pipe wakes the blocking poll loop on deinit. `stop_pipe[1]` is
    /// written by the owner, `stop_pipe[0]` is polled by the worker.
    stop_pipe: [2]i32 = .{ -1, -1 },
    /// queue is the cross-thread channel: the worker thread puts events, any
    /// io implementation gets them (see `next`). It is a public field so a
    /// reader can wait on it with its own io.
    queue: std.Io.Queue(Event) = undefined,
    queue_buf: [MAX_EVENTS]Event = undefined,
    /// wd_paths maps an inotify watch descriptor to the watched directory's
    /// root-relative path (empty for the root). The worker thread owns it
    /// after `init` returns: it adds an entry when a directory is created or
    /// moved in, and drops one on `IN_IGNORED`.
    wd_paths: std.AutoHashMapUnmanaged(i32, []const u8) = .{},
    /// ignore is the root `.wantignore` matcher. No watch is installed on an
    /// ignored directory, and events for ignored paths are dropped, so the
    /// event stream covers exactly the files the importer would snapshot. It
    /// is immutable after `init`; the worker thread only reads it.
    ignore: ?wantignore.WantIgnore = null,

    /// MAX_EVENTS bounds the event queue. A reader that falls this far behind
    /// loses events (inotify's own queue reports `IN_Q_OVERFLOW` when the
    /// kernel drops them).
    const MAX_EVENTS = 64;

    /// watch_mask is the set of inotify events installed on every watched
    /// directory. It covers content and metadata changes, renames, and
    /// watch self-removal. The read-only events (`IN_ACCESS`, `IN_OPEN`,
    /// `IN_CLOSE_NOWRITE`) are deliberately excluded: a build's own imports
    /// read the tree, and watching reads would make the watcher observe its
    /// own importer.
    const watch_mask = std.os.linux.IN.CREATE |
        std.os.linux.IN.DELETE |
        std.os.linux.IN.MODIFY |
        std.os.linux.IN.ATTRIB |
        std.os.linux.IN.MOVED_FROM |
        std.os.linux.IN.MOVED_TO |
        std.os.linux.IN.CLOSE_WRITE |
        std.os.linux.IN.DELETE_SELF |
        std.os.linux.IN.MOVE_SELF;

    /// init resolves `dir`, installs an inotify watch on it and every existing
    /// subdirectory, and starts the background thread. `io` is used to resolve
    /// and walk the tree and is the io the worker thread writes the queue with;
    /// it need not be the io any reader uses. The returned watcher owns its
    /// thread and queue; release it with `deinit`.
    pub fn init(io: std.Io, allocator: std.mem.Allocator, dir: std.Io.Dir) !*Watcher {
        const self = try allocator.create(Watcher);
        errdefer allocator.destroy(self);
        self.* = .{ .io = io, .alloc = allocator };
        self.queue = std.Io.Queue(Event).init(&self.queue_buf);
        // Load the ignore matcher before registering the state cleanup: a
        // failure here frees only `self`.
        self.ignore = try wantignore.WantIgnore.load(io, allocator, dir);
        // Release the fds, the path map, and the matcher on any later failure.
        // `self` itself is freed by the errdefer above.
        errdefer self.deinitState();

        self.root_len = try std.Io.Dir.realPath(dir, io, &self.root_buf);
        const root = self.root_buf[0..self.root_len];

        const ifd_raw = std.os.linux.inotify_init1(0);
        if (@as(isize, @bitCast(ifd_raw)) < 0) return error.InotifyInitFailed;
        self.inotify_fd = @intCast(ifd_raw);

        var pipe_fds: [2]i32 = undefined;
        if (@as(isize, @bitCast(std.os.linux.pipe(&pipe_fds))) < 0) return error.PipeFailed;
        self.stop_pipe = pipe_fds;

        try self.addWatch(root, "");

        var walk_dir = try std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true });
        defer walk_dir.close(io);
        var walker = try walk_dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            if (self.ignore.?.ignores(entry.path, true)) {
                // `walk` has already entered the directory; leave it so its
                // children are not walked. This mirrors the importer, which
                // prunes an ignored directory rather than descending into it
                // (an unanchored pattern like `.*` matches `.git` but not
                // `.git/objects`, so pruning is what keeps all of `.git` out).
                walker.leave(io);
                continue;
            }
            const abs = try std.fs.path.joinZ(allocator, &.{ root, entry.path });
            defer allocator.free(abs);
            try self.addWatch(abs, entry.path);
        }

        // The blocking poll/read loop is the single raw thread; everything
        // after this point hands events to the rest of the process through the
        // queue only.
        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        return self;
    }

    /// deinit stops the background thread, closes the queue, releases the
    /// inotify state, and frees the watcher. A reader blocked in `next` wakes
    /// with `error.Closed`.
    pub fn deinit(self: *Watcher) void {
        // Close before stopping: it wakes a reader blocked in `get`, and any
        // in-flight `put` sees `error.Closed` instead of blocking.
        self.queue.close(self.io);
        if (self.stop_pipe[1] >= 0) {
            _ = std.os.linux.write(self.stop_pipe[1], &.{1}, 1);
        }
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.deinitState();
        const alloc = self.alloc;
        alloc.destroy(self);
    }

    /// next waits for and returns the next event, using `io` for the wait. It
    /// returns `error.Closed` once the watcher is deinited and the queue is
    /// drained.
    pub fn next(self: *Watcher, io: std.Io) (std.Io.QueueClosedError || std.Io.Cancelable)!Event {
        return self.queue.getOne(io);
    }

    /// deinitState releases everything except the queue and the thread: the
    /// watch-descriptor map, the inotify fd, and the stop pipe. Safe on a
    /// partially initialized watcher (the fields default to sentinels).
    fn deinitState(self: *Watcher) void {
        if (self.ignore) |*ignore| ignore.deinit(self.alloc);

        var it = self.wd_paths.valueIterator();
        while (it.next()) |rel| self.alloc.free(rel.*);
        self.wd_paths.deinit(self.alloc);

        if (self.inotify_fd >= 0) _ = std.os.linux.close(self.inotify_fd);
        if (self.stop_pipe[0] >= 0) _ = std.os.linux.close(self.stop_pipe[0]);
        if (self.stop_pipe[1] >= 0) _ = std.os.linux.close(self.stop_pipe[1]);
    }

    /// addWatch installs the inotify watch on the directory at absolute path
    /// `abs_dir` and records its root-relative path `rel_dir`. A descriptor
    /// already present is left as is.
    fn addWatch(self: *Watcher, abs_dir: []const u8, rel_dir: []const u8) !void {
        const abs_z = try self.alloc.dupeSentinel(u8, abs_dir, 0);
        defer self.alloc.free(abs_z);

        const wd_raw = std.os.linux.inotify_add_watch(self.inotify_fd, abs_z.ptr, watch_mask);
        if (@as(isize, @bitCast(wd_raw)) < 0) return error.InotifyAddWatchFailed;
        const wd: i32 = @intCast(wd_raw);

        if (self.wd_paths.contains(wd)) return;
        const rel = try self.alloc.dupe(u8, rel_dir);
        errdefer self.alloc.free(rel);
        try self.wd_paths.put(self.alloc, wd, rel);
    }

    /// addDirWatch installs a watch on the newly seen directory `rel` (a
    /// root-relative path), best effort: a failure to watch a subtree must not
    /// kill the whole watcher.
    fn addDirWatch(self: *Watcher, rel: []const u8) void {
        const abs = std.fs.path.join(self.alloc, &.{ self.root_buf[0..self.root_len], rel }) catch return;
        defer self.alloc.free(abs);
        self.addWatch(abs, rel) catch {};
    }

    /// workerMain is the background thread: a blocking poll/read loop over the
    /// inotify fd and the stop pipe. It is the only caller of `dispatch` and
    /// the only writer of the queue.
    fn workerMain(self: *Watcher) void {
        defer self.queue.close(self.io);

        var buf: [4096]u8 align(@alignOf(std.os.linux.inotify_event)) = undefined;
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = self.inotify_fd, .events = std.os.linux.POLL.IN, .revents = 0 },
            .{ .fd = self.stop_pipe[0], .events = std.os.linux.POLL.IN, .revents = 0 },
        };

        while (true) {
            _ = std.os.linux.poll(@as([*]std.os.linux.pollfd, @ptrCast(&fds)), fds.len, -1);

            if (fds[1].revents != 0) break;
            if (fds[0].revents == 0) continue;
            fds[0].revents = 0;

            const n = std.os.linux.read(self.inotify_fd, @ptrCast(&buf), buf.len);
            if (@as(isize, @bitCast(n)) < 0) break;

            var ptr: [*]u8 = &buf;
            const end = ptr + n;
            while (@intFromPtr(ptr) < @intFromPtr(end)) {
                const ev: *const std.os.linux.inotify_event = @ptrCast(@alignCast(ptr));
                const name = if (ev.len > 0)
                    std.mem.sliceTo(@as([*:0]const u8, @ptrCast(ptr + @sizeOf(std.os.linux.inotify_event))), 0)
                else
                    "";
                self.dispatch(ev, name);
                ptr = @alignCast(ptr + @sizeOf(std.os.linux.inotify_event) + ev.len);
            }
        }
    }

    /// dispatch turns one parsed inotify event into an `Event`, queues it, and
    /// maintains the dynamic directory watches (add one for a new directory,
    /// forget one the kernel ignored).
    fn dispatch(self: *Watcher, ev: *const std.os.linux.inotify_event, name: []const u8) void {
        const dir_rel = self.wd_paths.get(ev.wd) orelse "";

        var item: Event = .{ .mask = ev.mask, .wd = ev.wd, .cookie = ev.cookie };
        var len: usize = 0;
        if (dir_rel.len > 0) {
            const n = @min(dir_rel.len, item.path_buf.len);
            @memcpy(item.path_buf[0..n], dir_rel[0..n]);
            len = n;
            if (n < dir_rel.len) item.truncated = true;
        }
        if (name.len > 0) {
            // A separator only between a directory prefix and the name; a
            // name directly under the watch root has no prefix.
            if (len > 0) {
                if (len < item.path_buf.len) {
                    item.path_buf[len] = '/';
                    len += 1;
                } else {
                    item.truncated = true;
                }
            }
            const n = @min(name.len, item.path_buf.len - len);
            @memcpy(item.path_buf[len..][0..n], name[0..n]);
            len += n;
            if (n < name.len) item.truncated = true;
        }
        item.path_len = @intCast(len);

        // Ignored paths are not reported and ignored directories are not
        // watched, so the event stream matches the importer's snapshot.
        const is_dir = item.isDir();
        if (!self.ignore.?.ignores(item.path(), is_dir)) {
            // Best effort: never block the poll loop on a slow reader. A full
            // queue drops the event; inotify reports `IN_Q_OVERFLOW` when the
            // kernel's own queue overflows.
            _ = self.queue.putUncancelable(self.io, &.{item}, 0) catch {};

            if (is_dir and ev.mask & (std.os.linux.IN.CREATE | std.os.linux.IN.MOVED_TO) != 0) {
                self.addDirWatch(item.path());
            }
        }
        if (ev.mask & std.os.linux.IN.IGNORED != 0) {
            if (self.wd_paths.fetchRemove(ev.wd)) |kv| self.alloc.free(kv.value);
        }
    }
};

test "Watcher delivers a create event" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const w = try Watcher.init(io, alloc, tmp.dir);
    defer w.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hi\n" });

    // inotify delivers asynchronously; poll the queue with a bound so a
    // regression fails the test instead of hanging it.
    var found = false;
    var attempts: usize = 0;
    while (attempts < 200 and !found) : (attempts += 1) {
        var buf: [1]Event = undefined;
        const n = w.queue.getUncancelable(io, &buf, 0) catch break;
        for (buf[0..n]) |ev| {
            if ((ev.mask & std.os.linux.IN.CREATE) != 0 and std.mem.eql(u8, ev.path(), "hello.txt")) {
                found = true;
            }
        }
        if (!found) std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(found);
}

test "Watcher respects wantignore" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = ".wantignore", .data = "*.log\nskipdir/\n" });
    try tmp.dir.createDirPath(io, "skipdir");
    try tmp.dir.writeFile(io, .{ .sub_path = "skipdir/inner.txt", .data = "a\n" });
    // A nested subdirectory must be pruned too: its basename (`nested`) does
    // not itself match `skipdir/`, so only pruning the parent keeps it out.
    try tmp.dir.createDirPath(io, "skipdir/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "skipdir/nested/deep.txt", .data = "a\n" });

    const w = try Watcher.init(io, alloc, tmp.dir);
    defer w.deinit();

    // Under the ignored directory: no watch was installed, so no event.
    try tmp.dir.writeFile(io, .{ .sub_path = "skipdir/inner.txt", .data = "b\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "skipdir/nested/deep.txt", .data = "b\n" });
    // An ignored file directly in the root: watched, but filtered out.
    try tmp.dir.writeFile(io, .{ .sub_path = "skip.log", .data = "x\n" });
    // A kept file: its event ends the wait.
    try tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "y\n" });

    var saw_keep = false;
    var saw_ignored = false;
    var attempts: usize = 0;
    while (attempts < 200 and !saw_keep) : (attempts += 1) {
        var buf: [1]Event = undefined;
        const n = w.queue.getUncancelable(io, &buf, 0) catch break;
        for (buf[0..n]) |ev| {
            const p = ev.path();
            if (std.mem.eql(u8, p, "skip.log") or std.mem.startsWith(u8, p, "skipdir/")) saw_ignored = true;
            if ((ev.mask & std.os.linux.IN.CREATE) != 0 and std.mem.eql(u8, p, "keep.txt")) saw_keep = true;
        }
        if (!saw_keep) std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(saw_keep);
    try std.testing.expect(!saw_ignored);
}
