const std = @import("std");
const os = std.os;
const ordered = @import("ordered");
const stores = @import("stores");
const wantfs = @import("wantfs");
const wantignore = @import("wantignore");
const sys = @import("sys");

const compact_interval_ns = 200 * std.time.ns_per_ms;
const staging_threshold = 256;
const max_blob_size = 1 << 22;
const dir_mode: u32 = 0o040000;
const file_mode: u32 = 0o100644;
const btree_branching_factor = 8;

fn keyCompare(a: wantfs.Key, b: wantfs.Key) std.math.Order {
    const path_order = std.mem.order(u8, a.path, b.path);
    if (path_order != .eq) return path_order;
    return std.math.order(a.end_at, b.end_at);
}

const EntryMap = ordered.BTreeMap(wantfs.Key, wantfs.Value, keyCompare, btree_branching_factor);

const Buffer = struct {
    arena: std.heap.ArenaAllocator,
    map: EntryMap,

    fn create(alloc: std.mem.Allocator) !*Buffer {
        const buf = try alloc.create(Buffer);
        buf.arena = std.heap.ArenaAllocator.init(alloc);
        buf.map = EntryMap.init(buf.arena.allocator());
        return buf;
    }

    fn destroy(self: *Buffer, alloc: std.mem.Allocator) void {
        self.map.deinit();
        self.arena.deinit();
        alloc.destroy(self);
    }

    fn put(self: *Buffer, path: []const u8, end_at: usize, value: wantfs.Value) !void {
        const owned_path = try self.arena.allocator().dupe(u8, path);
        try self.map.put(.{ .path = owned_path, .end_at = @intCast(end_at) }, value);
    }
};

/// Snapshot is an immutable view of the worktree at one generation.
///
/// It is deliberately minimal: just the encoded Segment plus the read handle
/// of the store holding its transitive data (the entry wire blobs and every
/// file extent). Snapshots share one backing store — the WorkTree's blob
/// store, which for a worktree built with `createOn` is the persistent FSStore — so
/// publishing a new generation posts only the new wire entries and changed
/// file blobs, and a Snapshot is a cheap, allocation-light value to keep
/// alive. Old snapshots whose blobs were pruned elsewhere are content-
/// addressed and remain valid as long as their blobs exist.
pub const Snapshot = struct {
    segment: wantfs.Segment,
    store: stores.RO,
    handle_count: usize,

    fn create(alloc: std.mem.Allocator, segment: wantfs.Segment, store: stores.RO) !*Snapshot {
        const snapshot = try alloc.create(Snapshot);
        errdefer alloc.destroy(snapshot);
        snapshot.* = .{ .segment = segment, .store = store, .handle_count = 0 };
        return snapshot;
    }

    fn createFromBuffer(alloc: std.mem.Allocator, io: std.Io, src: *const Buffer, blobs: stores.RW) !*Snapshot {
        // Temporary work (entry decode, wire encoding) runs on an arena; the
        // resulting Segment references only blobs posted to the backing store.
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const tmp = arena.allocator();

        var w = wantfs.Writer.init(tmp, blobs.wo());
        defer w.deinit();

        var it = try src.map.iterator();
        defer it.deinit();
        while (try it.next()) |kv| {
            try w.push(io, .{ .key = kv.key, .value = kv.value });
        }

        const segment = try w.flush(io);
        return Snapshot.create(alloc, segment, blobs.ro());
    }

    fn destroy(self: *Snapshot, alloc: std.mem.Allocator) void {
        alloc.destroy(self);
    }

    fn retain(self: *Snapshot) void {
        self.handle_count += 1;
    }

    fn release(self: *Snapshot) void {
        std.debug.assert(self.handle_count > 0);
        self.handle_count -= 1;
    }
};

/// LiveFS watches a directory tree with inotify and hands changed paths to the
/// worktree. It owns one real OS thread (the inotify poll/read loop is
/// blocking, so it cannot run as an `Io` fiber) which pushes root-relative
/// event paths onto a cross-thread-safe `Io.Queue`; `poll` drains that queue
/// from the worktree's fiber.
const LiveFS = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    thread: ?std.Thread,
    ctx: *ThreadCtx,

    const MAX_EVENTS = 64;

    const ThreadCtx = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        inotify_fd: i32,
        stop_pipe: [2]i32,
        event_queue: std.Io.Queue([std.fs.max_path_bytes]u8),
        event_queue_buf: [MAX_EVENTS][std.fs.max_path_bytes]u8,
        wd_paths: std.AutoHashMapUnmanaged(i32, []const u8),
    };

    fn init(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !LiveFS {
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
        // Release `ctx`'s resources on a later failure; `ctx` itself is freed
        // by the errdefer above (a second destroy here would double-free).
        errdefer deinitCtx(ctx);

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

    fn deinit(self: *LiveFS) void {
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

    fn poll(self: *LiveFS, buf: []u8) ?[]const u8 {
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

pub const WorkTree = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// dir is the watched import root. It is the importer's own directory
    /// handle: the worktree owns it and closes it in deinit.
    dir: std.Io.Dir,
    watcher: LiveFS,
    worker: ?std.Io.Future(void),
    stop: std.atomic.Value(bool),

    lock: std.Io.Mutex,
    gen_cond: std.Io.Condition,

    staging: std.StringHashMapUnmanaged(void),
    buffer: *Buffer,
    snapshots: std.AutoHashMapUnmanaged(u64, *Snapshot),
    latest_gen: u64,
    last_compact_ns: i128,
    cancel_views: bool,
    /// blobs is the store every snapshot's transitive data lives in: file
    /// extents (posted by the Importer during scans), entry wire blobs, and
    /// anything derived through Handle.wo()/rw(). Worktrees built with
    /// `createOn` share the persistent FSStore; tests back it with a Mem store.
    blobs: stores.RW,
    /// importer is the single importer this worktree reuses for every scan.
    /// It is rooted at `dir` and carries the `.wantignore` filter.
    importer: wantfs.Importer,
    /// ignore is the root `.wantignore` matcher. It backs the importer's
    /// filter and is owned by the worktree for its whole lifetime. It is held
    /// behind a stable heap pointer because the importer's filter closure
    /// borrows it by address; a by-value field could move after the closure is
    /// taken.
    ignore: *wantignore.WantIgnore,

    /// openRoot opens `dir` as an absolute, iterable handle so the worktree can
    /// watch it and hand the importer a stable handle that outlives the
    /// caller's own.
    fn openRoot(io: std.Io, dir: std.Io.Dir) !std.Io.Dir {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path_len = try std.Io.Dir.realPath(dir, io, &path_buf);
        return std.Io.Dir.openDirAbsolute(io, path_buf[0..path_len], .{ .iterate = true });
    }

    /// createOn builds a WorkTree rooted at `dir` using the System's persistent
    /// importer cache and blob store. The caller owns the returned worktree and
    /// must release it with `destroy`.
    pub fn createOn(system: *sys.System, dir: std.Io.Dir) !*WorkTree {
        const alloc = system.alloc;
        const io = system.io;
        const own_dir = try openRoot(io, dir);
        const importer = system.dirImporter(own_dir, null) catch |err| {
            own_dir.close(io);
            return err;
        };
        const wt = alloc.create(WorkTree) catch |err| {
            own_dir.close(io);
            return err;
        };
        errdefer alloc.destroy(wt);
        try wt.init(alloc, io, system.fsstore.rw(), importer);
        return wt;
    }

    /// createLocal builds a WorkTree whose importer is constructed directly
    /// over `blobs` and an optional caller-owned cache, without a System. It is
    /// the constructor used by tests and other non-System callers.
    pub fn createLocal(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, blobs: stores.RW, cache: ?*wantfs.Importer.Cache) !*WorkTree {
        const own_dir = try openRoot(io, dir);
        const importer = wantfs.Importer.init(io, cache, blobs.wo(), own_dir, null) catch |err| {
            own_dir.close(io);
            return err;
        };
        const wt = alloc.create(WorkTree) catch |err| {
            own_dir.close(io);
            return err;
        };
        errdefer alloc.destroy(wt);
        try wt.init(alloc, io, blobs, importer);
        return wt;
    }

    /// init takes ownership of `importer` and its directory handle. It loads
    /// the root `.wantignore` from that directory, wires it into the importer
    /// as its filter, scans the tree once, and starts the watcher. On error
    /// everything it took ownership of is released.
    fn init(self: *WorkTree, alloc: std.mem.Allocator, io: std.Io, blobs: stores.RW, importer: wantfs.Importer) !void {
        const dir = importer.dir;

        // Build the owned components before publishing `self`. These errdefers
        // are scoped to the block, so a failure inside it releases each
        // component exactly once; once the block completes they are cancelled
        // and the components are owned by `self`, which `self.deinit` releases.
        var ignore: *wantignore.WantIgnore = undefined;
        var watcher: LiveFS = undefined;
        var buffer: *Buffer = undefined;
        {
            errdefer dir.close(io);

            // The matcher is heap-stable: the importer's filter closure borrows
            // it by address, so it must not move with the worktree.
            ignore = try alloc.create(wantignore.WantIgnore);
            errdefer alloc.destroy(ignore);
            ignore.* = try wantignore.WantIgnore.load(io, alloc, dir);
            errdefer ignore.deinit(alloc);

            watcher = try LiveFS.init(alloc, io, dir);
            errdefer watcher.deinit();

            buffer = try Buffer.create(alloc);
            errdefer buffer.destroy(alloc);
        }

        self.* = .{
            .alloc = alloc,
            .io = io,
            .dir = dir,
            .watcher = watcher,
            .worker = null,
            .stop = .init(false),
            .lock = .init,
            .gen_cond = .init,
            .staging = .{},
            .buffer = buffer,
            .snapshots = .{},
            .latest_gen = 0,
            .last_compact_ns = monoNowNs(),
            .cancel_views = false,
            .blobs = blobs,
            .importer = importer,
            .ignore = ignore,
        };
        // Wire the `.wantignore` matcher into the importer now that both live
        // at their final addresses.
        self.importer.filter = ignore.filter();
        errdefer self.deinit();

        try self.scanIntoBuffer("", self.buffer);

        const initial = try Snapshot.createFromBuffer(self.alloc, self.io, self.buffer, self.blobs);
        errdefer initial.destroy(self.alloc);

        self.latest_gen = 1;
        try self.snapshots.put(self.alloc, self.latest_gen, initial);

        self.worker = std.Io.async(self.io, workerMain, .{self});
    }

    pub fn deinit(self: *WorkTree) void {
        self.stop.store(true, .release);
        if (self.worker) |*worker| {
            worker.cancel(self.io);
            worker.await(self.io);
            self.worker = null;
        }
        self.watcher.deinit();

        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        self.clearStagingLocked();

        var gen_it = self.snapshots.valueIterator();
        while (gen_it.next()) |gen_ptr| {
            gen_ptr.*.destroy(self.alloc);
        }
        self.snapshots.deinit(self.alloc);
        self.buffer.destroy(self.alloc);
        self.ignore.deinit(self.alloc);
        self.alloc.destroy(self.ignore);

        self.dir.close(self.io);
    }

    /// destroy deinits the worktree and frees its allocation. Use it for
    /// worktrees returned by `createOn`/`createLocal`.
    pub fn destroy(self: *WorkTree, alloc: std.mem.Allocator) void {
        self.deinit();
        alloc.destroy(self);
    }

    pub fn compact(self: *WorkTree) !void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        try self.compactLocked();
    }

    pub fn generation(self: *WorkTree) u64 {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.latest_gen;
    }

    pub fn view(self: *WorkTree, io: std.Io, after_gen: ?u64) !Handle {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        try self.compactLocked();

        if (after_gen) |gen| {
            while (self.latest_gen <= gen) {
                if (self.cancel_views) return error.Canceled;
                try self.gen_cond.wait(io, &self.lock);
            }
        }

        const snapshot = self.snapshots.get(self.latest_gen).?;
        snapshot.retain();

        return .{
            .wt = self,
            .gen = self.latest_gen,
            .snapshot = snapshot,
            .ro = snapshot.store,
        };
    }

    pub fn cancelPendingViews(self: *WorkTree) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.cancel_views = true;
        self.gen_cond.broadcast(self.io);
    }

    pub fn clearPendingViewsCancel(self: *WorkTree) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.cancel_views = false;
    }

    pub fn exportFS(self: *WorkTree, alloc: std.mem.Allocator) !wantfs.MemFS {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        const latest = self.snapshots.get(self.latest_gen) orelse return error.NoGeneration;
        return decodeFS(self.io, alloc, latest.store, latest.segment);
    }

    fn workerMain(self: *WorkTree) void {
        var event_buf: [std.fs.max_path_bytes]u8 = undefined;

        while (!self.stop.load(.acquire)) {
            var saw_event = false;
            while (self.watcher.poll(&event_buf)) |path| {
                saw_event = true;
                self.stageEvent(path) catch {};
            }

            const now = monoNowNs();
            var should_compact = false;
            self.lock.lockUncancelable(self.io);
            if (self.staging.count() >= staging_threshold) {
                should_compact = true;
            } else if (saw_event and self.staging.count() > 0) {
                should_compact = true;
            } else if (self.staging.count() > 0 and now - self.last_compact_ns >= compact_interval_ns) {
                should_compact = true;
            }
            self.lock.unlock(self.io);

            if (should_compact) {
                self.compact() catch {};
            } else if (!saw_event and now - self.last_compact_ns >= compact_interval_ns) {
                self.rescanAndSnapshot() catch {};
            } else if (!saw_event) {
                // Async sleep that yields the fiber; never blocks the issuer thread.
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
            }
        }

        self.compact() catch {};
    }

    fn stageEvent(self: *WorkTree, path: []const u8) !void {
        if (path.len == 0) return;
        const is_dir = blk: {
            const st = self.dir.statFile(self.io, path, .{}) catch break :blk false;
            break :blk st.kind == .directory;
        };
        if (self.importer.ignores(path, is_dir)) return;

        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        try self.putStagingLocked(path);
    }

    fn putStagingLocked(self: *WorkTree, path: []const u8) !void {
        if (self.staging.contains(path)) return;

        const key = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(key);
        try self.staging.put(self.alloc, key, {});
    }

    fn compactLocked(self: *WorkTree) !void {
        if (self.staging.count() == 0) return;

        var staged_paths = std.ArrayList([]const u8).empty;
        defer staged_paths.deinit(self.alloc);

        var st_it = self.staging.keyIterator();
        while (st_it.next()) |path| {
            try staged_paths.append(self.alloc, path.*);
        }

        for (staged_paths.items) |path| {
            try removePathEntries(self.alloc, self.buffer, path);
            try self.scanIntoBuffer(path, self.buffer);
        }

        self.clearStagingLocked();
        try self.publishSnapshotLocked();
    }

    fn collectGarbageLocked(self: *WorkTree) void {
        var to_drop = std.ArrayList(u64).empty;
        defer to_drop.deinit(self.alloc);

        var it = self.snapshots.iterator();
        while (it.next()) |entry| {
            const gen = entry.key_ptr.*;
            if (gen == self.latest_gen) continue;
            if (entry.value_ptr.*.handle_count == 0) {
                to_drop.append(self.alloc, gen) catch {};
            }
        }

        for (to_drop.items) |gen| {
            if (self.snapshots.fetchRemove(gen)) |kv| {
                kv.value.destroy(self.alloc);
            }
        }
    }

    fn releaseSnapshotHandle(self: *WorkTree, gen: u64) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        if (self.snapshots.get(gen)) |snapshot| {
            if (snapshot.handle_count > 0) snapshot.release();
        }
        self.collectGarbageLocked();
    }

    /// scanIntoBuffer imports the subtree at root-relative `path` ("" for the
    /// whole tree) through the worktree's single Importer and folds the
    /// resulting entries into `buffer`. The Importer applies the `.wantignore`
    /// filter, so ignored paths are never read and their entries are absent.
    fn scanIntoBuffer(self: *WorkTree, path: []const u8, buffer: *Buffer) !void {
        const entries = try self.importer.importEntries(self.io, self.alloc, path);
        defer wantfs.freeEntries(self.alloc, entries);
        for (entries) |e| {
            try buffer.put(e.key.path, @intCast(e.key.end_at), e.value);
        }
    }

    fn clearStagingLocked(self: *WorkTree) void {
        var it = self.staging.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
        }
        self.staging.deinit(self.alloc);
        self.staging = .{};
    }

    fn rescanAndSnapshot(self: *WorkTree) !void {
        const fresh = try Buffer.create(self.alloc);
        // `owned` guards the errdefer below. Publishing the follow-up snapshot
        // posts its wire entries (I/O, so a cancellation point) and can fail —
        // including a cancel request landing here from WorkTree.deinit. Once
        // `fresh` has been adopted as self.buffer, an error must NOT free it or
        // self.buffer would dangle and segfault on the next access.
        var owned: bool = true;
        errdefer if (owned) fresh.destroy(self.alloc);
        try self.scanIntoBuffer("", fresh);

        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        if (buffersEqual(self.buffer, fresh)) {
            owned = false;
            fresh.destroy(self.alloc);
            self.last_compact_ns = monoNowNs();
            return;
        }

        self.buffer.destroy(self.alloc);
        self.buffer = fresh;
        owned = false;

        try self.publishSnapshotLocked();
    }

    fn publishSnapshotLocked(self: *WorkTree) !void {
        const next = try Snapshot.createFromBuffer(self.alloc, self.io, self.buffer, self.blobs);
        errdefer next.destroy(self.alloc);

        const new_gen = self.latest_gen + 1;
        try self.snapshots.put(self.alloc, new_gen, next);
        self.latest_gen = new_gen;
        self.last_compact_ns = monoNowNs();
        self.gen_cond.broadcast(self.io);
        self.collectGarbageLocked();
    }
};

pub const Handle = struct {
    wt: *WorkTree,
    gen: u64,
    snapshot: *Snapshot,
    ro: stores.RO = undefined,

    pub fn deinit(self: *Handle) void {
        self.wt.releaseSnapshotHandle(self.gen);
        self.* = undefined;
    }

    pub fn clone(self: *const Handle, alloc: std.mem.Allocator) !*Handle {
        self.snapshot.retain();
        const ptr = try alloc.create(Handle);
        ptr.* = .{
            .wt = self.wt,
            .gen = self.gen,
            .snapshot = self.snapshot,
            .ro = self.ro,
        };
        return ptr;
    }

    pub fn lookup(self: Handle, io: std.Io, path: []const u8) !?wantfs.Info {
        if (path.len == 0) return .{ .mode = dir_mode };

        // The snapshot Segment is wire-encoded, so lookup decodes entries via
        // Iter. Entries are sorted by (path, end_at), so an exact match
        // returns immediately (the info entry precedes the path's extents);
        // otherwise an entry strictly beneath `path` makes it a directory.
        var it = try wantfs.Iter.init(io, std.heap.page_allocator, self.ro, self.snapshot.segment, .{});
        defer it.deinit();

        var found: ?wantfs.Info = null;
        while (try it.next(io)) |entry| {
            const p = entry.key.path;
            if (std.mem.eql(u8, p, path)) {
                return switch (entry.value) {
                    .info => |info| info,
                    .extent => .{ .mode = file_mode },
                };
            }
            if (found == null and isDirectOrDescendant(p, path)) {
                found = .{ .mode = dir_mode };
            }
        }
        return found;
    }

    pub fn exportFS(self: Handle, alloc: std.mem.Allocator) !wantfs.MemFS {
        return decodeFS(self.wt.io, alloc, self.ro, self.snapshot.segment);
    }

    pub fn segment(self: Handle) wantfs.Segment {
        return self.snapshot.segment;
    }

    pub fn wo(self: Handle) stores.WO {
        return self.wt.blobs.wo();
    }

    /// rw returns a read-write handle over the store holding the snapshot's
    /// transitive data, so derived data (e.g. a filtered config tree) can be
    /// written alongside it and read back.
    pub fn rw(self: Handle) stores.RW {
        return self.wt.blobs;
    }
};

/// decodeFS decodes the wire entries of `seg` into a MemFS whose paths and
/// entry slice are allocated from `alloc` (caller-owned; paths are duplicated
/// because the iterator reuses its path buffer across entries).
fn decodeFS(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, seg: wantfs.Segment) !wantfs.MemFS {
    var entries = std.ArrayList(wantfs.Entry).empty;
    errdefer {
        for (entries.items) |entry| alloc.free(entry.key.path);
        entries.deinit(alloc);
    }

    var it = try wantfs.Iter.init(io, alloc, ro, seg, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        try entries.append(alloc, .{
            .key = .{ .path = try alloc.dupe(u8, entry.key.path), .end_at = entry.key.end_at },
            .value = entry.value,
        });
    }
    return .{ .entries = try entries.toOwnedSlice(alloc) };
}

fn isDirectOrDescendant(candidate: []const u8, parent: []const u8) bool {
    if (std.mem.eql(u8, candidate, parent)) return true;
    if (candidate.len <= parent.len) return false;
    if (!std.mem.startsWith(u8, candidate, parent)) return false;
    return candidate[parent.len] == '/';
}

fn removePathEntries(alloc: std.mem.Allocator, buffer: *Buffer, path: []const u8) !void {
    var to_remove = std.ArrayList(wantfs.Key).empty;
    defer to_remove.deinit(alloc);

    var it = try buffer.map.iterator();
    defer it.deinit();
    while (try it.next()) |entry| {
        if (!isDirectOrDescendant(entry.key.path, path)) continue;
        try to_remove.append(alloc, .{ .path = entry.key.path, .end_at = entry.key.end_at });
    }

    for (to_remove.items) |key| {
        _ = buffer.map.remove(key);
    }
}

fn buffersEqual(a: *const Buffer, b: *const Buffer) bool {
    var ita = a.map.iterator() catch return false;
    defer ita.deinit();
    var itb = b.map.iterator() catch return false;
    defer itb.deinit();

    while (true) {
        const ea = ita.next() catch return false;
        const eb = itb.next() catch return false;
        if (ea == null and eb == null) return true;
        if (ea == null or eb == null) return false;

        const aent = ea.?;
        const bent = eb.?;
        if (aent.key.end_at != bent.key.end_at) return false;
        if (!std.mem.eql(u8, aent.key.path, bent.key.path)) return false;
        if (!std.meta.eql(aent.value, bent.value)) return false;
    }
}

fn monoNowNs() i128 {
    var ts: std.os.linux.timespec = undefined;
    const rc = std.os.linux.clock_gettime(std.os.linux.CLOCK.MONOTONIC, &ts);
    if (@as(isize, @bitCast(rc)) < 0) return 0;
    return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
}

fn sleepMs(ms: u64) void {
    const ns_total = ms * std.time.ns_per_ms;
    const sec: isize = @intCast(ns_total / std.time.ns_per_s);
    const nsec: isize = @intCast(ns_total % std.time.ns_per_s);
    var ts = std.os.linux.timespec{ .sec = sec, .nsec = nsec };
    _ = std.os.linux.nanosleep(&ts, null);
}

test "txnfs snapshot lookup works" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "alpha.txt", .data = "alpha" });
    try tmp.dir.createDirPath(std.testing.io, "sub");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/beta.txt", .data = "beta" });

    var blob_store = stores.Mem.init(std.testing.allocator);
    defer blob_store.deinit();

    var txnfs = try WorkTree.createLocal(std.testing.allocator, std.testing.io, tmp.dir, blob_store.rw(), null);
    defer txnfs.destroy(std.testing.allocator);

    var snap = try txnfs.view(std.testing.io, null);
    defer snap.deinit();

    try std.testing.expect((try snap.lookup(std.testing.io, "alpha.txt")) != null);
    try std.testing.expect((try snap.lookup(std.testing.io, "sub")) != null);
    try std.testing.expect((try snap.lookup(std.testing.io, "sub/beta.txt")) != null);
    try std.testing.expect((try snap.lookup(std.testing.io, "missing")) == null);
}

test "background watcher stages and view compacts" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "a" });

    var blob_store = stores.Mem.init(std.testing.allocator);
    defer blob_store.deinit();

    var txnfs = try WorkTree.createLocal(std.testing.allocator, std.testing.io, tmp.dir, blob_store.rw(), null);
    defer txnfs.destroy(std.testing.allocator);

    var snap1 = try txnfs.view(std.testing.io, null);
    const g1 = snap1.gen;
    snap1.deinit();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "b" });

    var changed = false;
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        sleepMs(20);
        var snap = try txnfs.view(std.testing.io, null);
        defer snap.deinit();
        if (snap.gen != g1) {
            changed = true;
            break;
        }
    }

    try std.testing.expect(changed);
}

test "view waits for next generation when after_gen is set" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var blob_store = stores.Mem.init(std.testing.allocator);
    defer blob_store.deinit();

    var txnfs = try WorkTree.createLocal(std.testing.allocator, std.testing.io, tmp.dir, blob_store.rw(), null);
    defer txnfs.destroy(std.testing.allocator);

    const start_gen = txnfs.generation();

    const WriterCtx = struct {
        dir: std.Io.Dir,
    };

    const writer = struct {
        fn run(ctx: WriterCtx) void {
            sleepMs(50);
            ctx.dir.writeFile(std.testing.io, .{ .sub_path = "later.txt", .data = "x" }) catch {};
        }
    };

    var writer_future = std.Io.async(std.testing.io, writer.run, .{WriterCtx{ .dir = tmp.dir }});
    defer writer_future.await(std.testing.io);

    var snap = try txnfs.view(std.testing.io, start_gen);
    defer snap.deinit();

    try std.testing.expect(snap.gen > start_gen);
    try std.testing.expect((try snap.lookup(std.testing.io, "later.txt")) != null);
}

test "large files are split into multiple extents" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const oversized = try std.testing.allocator.alloc(u8, max_blob_size + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 'x');

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "big.bin", .data = oversized });

    var blob_store = stores.Mem.init(std.testing.allocator);
    defer blob_store.deinit();

    var txnfs = try WorkTree.createLocal(std.testing.allocator, std.testing.io, tmp.dir, blob_store.rw(), null);
    defer txnfs.destroy(std.testing.allocator);

    var snap = try txnfs.view(std.testing.io, null);
    defer snap.deinit();

    const fs = try snap.exportFS(std.testing.allocator);
    defer {
        for (fs.entries) |entry| std.testing.allocator.free(entry.key.path);
        std.testing.allocator.free(fs.entries);
    }

    var extent_count: usize = 0;
    var last_end_at: u64 = 0;
    for (fs.entries) |entry| {
        if (!std.mem.eql(u8, entry.key.path, "big.bin")) continue;
        switch (entry.value) {
            .info => {},
            .extent => |extent| {
                extent_count += 1;
                try std.testing.expect(extent.len <= max_blob_size);
                try std.testing.expect(entry.key.end_at > last_end_at);
                last_end_at = entry.key.end_at;
            },
        }
    }

    try std.testing.expectEqual(@as(usize, 2), extent_count);
    try std.testing.expectEqual(@as(u64, oversized.len), last_end_at);
}

test "wantignore filters the worktree snapshot" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".wantignore", .data = "ignored/\n*.tmp\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "keep.txt", .data = "keep" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scratch.tmp", .data = "x" });
    try tmp.dir.createDirPath(std.testing.io, "ignored");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ignored/big.bin", .data = "big" });

    var blob_store = stores.Mem.init(std.testing.allocator);
    defer blob_store.deinit();

    var txnfs = try WorkTree.createLocal(std.testing.allocator, std.testing.io, tmp.dir, blob_store.rw(), null);
    defer txnfs.destroy(std.testing.allocator);

    var snap = try txnfs.view(std.testing.io, null);
    defer snap.deinit();

    try std.testing.expect((try snap.lookup(std.testing.io, "keep.txt")) != null);
    try std.testing.expect((try snap.lookup(std.testing.io, "scratch.tmp")) == null);
    try std.testing.expect((try snap.lookup(std.testing.io, "ignored")) == null);
    try std.testing.expect((try snap.lookup(std.testing.io, "ignored/big.bin")) == null);
}

test "worktree importer writes extents to the shared cache by absolute path" {
    const lmdb = @import("lmdb");
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "alpha" });

    // An LMDB environment and importer cache under the worktree.
    try tmp.dir.createDirPath(io, "lmdb");
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = try std.Io.Dir.realPath(tmp.dir, io, &real_buf);
    var db_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const db_path = try std.fmt.bufPrint(&db_buf, "{s}/lmdb", .{real_buf[0..real_len]});
    db_buf[db_path.len] = 0;
    const env = try lmdb.Environment.init(@ptrCast(db_path.ptr), .{ .max_dbs = 2 });
    defer env.deinit();
    var cache = try wantfs.Importer.Cache.init(env);
    defer cache.deinit();

    var blob_store = stores.Mem.init(alloc);
    defer blob_store.deinit();

    var txnfs = try WorkTree.createLocal(alloc, io, tmp.dir, blob_store.rw(), &cache);
    defer txnfs.destroy(std.testing.allocator);

    const st = try tmp.dir.statFile(io, "a.txt", .{});
    var key_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buf, "{s}/a.txt", .{real_buf[0..real_len]});
    const got = (try cache.lookup(alloc, key, st.size, st.mtime.nanoseconds)).?;
    defer alloc.free(got);
    try std.testing.expect(got.len >= 1);
}
