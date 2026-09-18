const std = @import("std");
const ordered = @import("ordered");
const livefs = @import("livefs.zig");
const mycelium = @import("mycelium");
const stores = @import("stores");
const wantfs = @import("wantfs");
const zigcelium = @import("zigcelium");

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
/// It is deliberately minimal: just the encoded Root plus the read handle of
/// the store holding its transitive data (the entry wire blobs and every
/// file extent). Snapshots share one backing store — the WorkTree's blob
/// store, which for a System-managed worktree is the persistent FSStore — so
/// publishing a new generation posts only the new wire entries and changed
/// file blobs, and a Snapshot is a cheap, allocation-light value to keep
/// alive. Old snapshots whose blobs were pruned elsewhere are content-
/// addressed and remain valid as long as their blobs exist.
pub const Snapshot = struct {
    root: wantfs.Root,
    store: stores.RO,
    handle_count: usize,

    fn create(alloc: std.mem.Allocator, root: wantfs.Root, store: stores.RO) !*Snapshot {
        const snapshot = try alloc.create(Snapshot);
        errdefer alloc.destroy(snapshot);
        snapshot.* = .{ .root = root, .store = store, .handle_count = 0 };
        return snapshot;
    }

    fn createFromBuffer(alloc: std.mem.Allocator, io: std.Io, src: *const Buffer, blobs: stores.RW) !*Snapshot {
        // Temporary work (entry decode, wire encoding) runs on an arena; the
        // resulting Root references only blobs posted to the backing store.
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const tmp = arena.allocator();

        var entries = std.ArrayList(wantfs.Entry).empty;
        defer entries.deinit(tmp);

        var it = try src.map.iterator();
        defer it.deinit();
        while (try it.next()) |entry| {
            try entries.append(tmp, .{
                .key = .{
                    .path = try tmp.dupe(u8, entry.key.path),
                    .end_at = entry.key.end_at,
                },
                .value = entry.value,
            });
        }

        const root = try rootFromEntries(tmp, io, entries.items, blobs.wo());
        return Snapshot.create(alloc, root, blobs.ro());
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

pub const WorkTree = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    fs: livefs.LiveFS,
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
    /// anything derived through Handle.wo()/rw(). System-managed worktrees
    /// share the persistent FSStore; tests back it with a Mem store.
    blobs: stores.RW,
    /// import_cache backs the Importer: host path -> extents of the file as
    /// previously imported into blobs. Reusing it across scans skips
    /// re-reading files whose size and mtime are unchanged.
    import_cache: wantfs.Importer.Cache,
    importer: wantfs.Importer,

    pub fn init(self: *WorkTree, alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, blobs: stores.RW) !void {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path_len = try std.Io.Dir.realPath(dir, io, &path_buf);
        const own_dir = try std.Io.Dir.openDirAbsolute(io, path_buf[0..path_len], .{ .iterate = true });

        const watcher = livefs.LiveFS.init(alloc, io, own_dir) catch |err| {
            own_dir.close(io);
            return err;
        };

        self.* = .{
            .alloc = alloc,
            .io = io,
            .dir = own_dir,
            .fs = watcher,
            .worker = null,
            .stop = .init(false),
            .lock = .init,
            .gen_cond = .init,
            .staging = .{},
            .buffer = undefined,
            .snapshots = .{},
            .latest_gen = 0,
            .last_compact_ns = monoNowNs(),
            .cancel_views = false,
            .blobs = blobs,
            .import_cache = wantfs.Importer.Cache.init(alloc),
            .importer = undefined,
        };
        self.buffer = try Buffer.create(self.alloc);
        self.importer = wantfs.Importer.init(&self.import_cache, self.blobs.wo());

        self.scanDirIntoBuffer(self.dir, "", self.buffer) catch |err| {
            self.deinit();
            return err;
        };

        const initial = try Snapshot.createFromBuffer(self.alloc, self.io, self.buffer, self.blobs);
        errdefer initial.destroy(self.alloc);

        self.latest_gen = 1;
        try self.snapshots.put(self.alloc, self.latest_gen, initial);

        self.worker = std.Io.async(self.io, workerMainAsync, .{self});
    }

    pub fn deinit(self: *WorkTree) void {
        self.stop.store(true, .release);
        if (self.worker) |*worker| {
            worker.cancel(self.io);
            worker.await(self.io);
            self.worker = null;
        }
        self.fs.deinit();

        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        self.clearStagingLocked();

        var gen_it = self.snapshots.valueIterator();
        while (gen_it.next()) |gen_ptr| {
            gen_ptr.*.destroy(self.alloc);
        }
        self.snapshots.deinit(self.alloc);
        self.buffer.destroy(self.alloc);
        wantfs.Importer.clearCache(&self.import_cache);

        self.dir.close(self.io);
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
        return decodeFS(self.io, alloc, latest.store, latest.root);
    }

    fn workerMain(self: *WorkTree) void {
        var event_buf: [std.fs.max_path_bytes]u8 = undefined;

        while (!self.stop.load(.acquire)) {
            var saw_event = false;
            while (self.fs.poll(&event_buf)) |path| {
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

    fn workerMainAsync(self: *WorkTree) void {
        workerMain(self);
    }

    fn stageEvent(self: *WorkTree, path: []const u8) !void {
        if (path.len == 0 or shouldIgnorePath(path)) return;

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
            try self.scanPathIntoBuffer(path, self.buffer);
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

    fn scanPathIntoBuffer(self: *WorkTree, path: []const u8, buffer: *Buffer) !void {
        if (path.len == 0 or shouldIgnorePath(path)) return;

        const stat = self.dir.statFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => return err,
        };

        switch (stat.kind) {
            .directory => {
                try buffer.put(path, 0, .{ .info = .{ .mode = dir_mode } });
                var sub = try self.dir.openDir(self.io, path, .{ .iterate = true });
                defer sub.close(self.io);
                try self.scanDirIntoBuffer(sub, path, buffer);
            },
            .file => {
                var f = try self.dir.openFile(self.io, path, .{});
                defer f.close(self.io);
                // The Importer caches extents per path: a file whose size
                // and mtime are unchanged is not re-read or re-posted across
                // scans.
                const exts = try self.importer.fileExtents(self.io, path, f);
                try buffer.put(path, 0, .{ .info = .{ .mode = file_mode } });
                var end_at: usize = 0;
                for (exts) |ext| {
                    end_at += ext.len;
                    try buffer.put(path, end_at, .{ .extent = ext });
                }
            },
            else => {},
        }
    }

    fn scanDirIntoBuffer(self: *WorkTree, dir: std.Io.Dir, rel_prefix: []const u8, buffer: *Buffer) !void {
        var iter = dir.iterate();
        while (try iter.next(self.io)) |entry| {
            const rel_path = try joinPath(self.alloc, rel_prefix, entry.name);
            defer self.alloc.free(rel_path);
            if (shouldIgnorePath(rel_path)) continue;

            switch (entry.kind) {
                .directory => {
                    try buffer.put(rel_path, 0, .{ .info = .{ .mode = dir_mode } });
                    var sub = try dir.openDir(self.io, entry.name, .{ .iterate = true });
                    defer sub.close(self.io);
                    try self.scanDirIntoBuffer(sub, rel_path, buffer);
                },
                .file => {
                    var f = try dir.openFile(self.io, entry.name, .{});
                    defer f.close(self.io);
                    // The Importer caches extents per path: a file whose
                    // size and mtime are unchanged is not re-read or
                    // re-posted across scans.
                    const exts = try self.importer.fileExtents(self.io, rel_path, f);
                    try buffer.put(rel_path, 0, .{ .info = .{ .mode = file_mode } });
                    var end_at: usize = 0;
                    for (exts) |ext| {
                        end_at += ext.len;
                        try buffer.put(rel_path, end_at, .{ .extent = ext });
                    }
                },
                else => {},
            }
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
        errdefer fresh.destroy(self.alloc);
        try self.scanDirIntoBuffer(self.dir, "", fresh);

        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        if (buffersEqual(self.buffer, fresh)) {
            fresh.destroy(self.alloc);
            self.last_compact_ns = monoNowNs();
            return;
        }

        self.buffer.destroy(self.alloc);
        self.buffer = fresh;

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

        // The snapshot Root is wire-encoded, so lookup decodes entries via
        // Iter. Entries are sorted by (path, end_at), so an exact match
        // returns immediately (the info entry precedes the path's extents);
        // otherwise an entry strictly beneath `path` makes it a directory.
        var it = try wantfs.Iter.init(io, std.heap.page_allocator, self.ro, self.snapshot.root, .{});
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
        return decodeFS(self.wt.io, alloc, self.ro, self.snapshot.root);
    }

    pub fn root(self: Handle) wantfs.Root {
        return self.snapshot.root;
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

/// decodeFS decodes the wire entries of `root` into a MemFS whose paths and
/// entry slice are allocated from `alloc` (caller-owned; paths are duplicated
/// because the iterator reuses its path buffer across entries).
fn decodeFS(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, root: wantfs.Root) !wantfs.MemFS {
    var entries = std.ArrayList(wantfs.Entry).empty;
    errdefer {
        for (entries.items) |entry| alloc.free(entry.key.path);
        entries.deinit(alloc);
    }

    var it = try wantfs.Iter.init(io, alloc, ro, root, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        try entries.append(alloc, .{
            .key = .{ .path = try alloc.dupe(u8, entry.key.path), .end_at = entry.key.end_at },
            .value = entry.value,
        });
    }
    return .{ .entries = try entries.toOwnedSlice(alloc) };
}

fn rootFromEntries(alloc: std.mem.Allocator, io: std.Io, entries: []const wantfs.Entry, wo: stores.WO) !wantfs.Root {
    // Convert entries to wire format, posting each key's append bytes so the
    // MEntry keys reference them in the store (the same shape Writer.push
    // produces).
    var mentries = std.ArrayList(wantfs.MEntry).empty;
    defer mentries.deinit(alloc);

    var prev = wantfs.Key{ .path = "", .end_at = 0 };
    for (entries) |entry| {
        const went = entry.to_wire(prev);
        const append = try zigcelium.marshal([]const u8, io, wo, went.key.append);
        try mentries.append(alloc, .{
            .key = .{
                .append = append,
                .backup = went.key.backup,
                .padding = went.key.padding,
                .end_at_delta = went.key.end_at_delta,
            },
            .value = entry.value,
        });
        prev = entry.key;
    }

    const entries_list = try zigcelium.marshal([]wantfs.MEntry, io, wo, mentries.items);

    const first_mkey = if (entries.len > 0) blk: {
        const k = entries[0].key;
        break :blk wantfs.MKey{
            .append = try zigcelium.marshal([]const u8, io, wo, k.path),
            .backup = 0,
            .padding = 0,
            .end_at_delta = @intCast(k.end_at),
        };
    } else wantfs.MKey{
        .append = try zigcelium.marshal([]const u8, io, wo, ""),
        .backup = 0,
        .padding = 0,
        .end_at_delta = 0,
    };

    var byte_count: u32 = 0;
    for (entries) |entry| byte_count +%= @intCast(entry.key.path.len);

    return .{
        .idx = .{
            .entries = entries_list,
            .first = first_mkey,
            .item_count = @intCast(entries.len),
            .byte_count = byte_count,
        },
    };
}

fn shouldIgnorePath(path: wantfs.Path) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        if (std.mem.eql(u8, part, ".git")) return true;
        if (std.mem.eql(u8, part, "zig-out")) return true;
        if (std.mem.eql(u8, part, "zig-pkg")) return true;
        if (std.mem.eql(u8, part, "zig-cache")) return true;
        if (part[0] == '.') return true;
    }
    return false;
}

fn joinPath(alloc: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    if (prefix.len == 0) return alloc.dupe(u8, name);
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix, name });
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

    var txnfs: WorkTree = undefined;
    try txnfs.init(std.testing.allocator, std.testing.io, tmp.dir, blob_store.rw());
    defer txnfs.deinit();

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

    var txnfs: WorkTree = undefined;
    try txnfs.init(std.testing.allocator, std.testing.io, tmp.dir, blob_store.rw());
    defer txnfs.deinit();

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

    var txnfs: WorkTree = undefined;
    try txnfs.init(std.testing.allocator, std.testing.io, tmp.dir, blob_store.rw());
    defer txnfs.deinit();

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

    var txnfs: WorkTree = undefined;
    try txnfs.init(std.testing.allocator, std.testing.io, tmp.dir, blob_store.rw());
    defer txnfs.deinit();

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
