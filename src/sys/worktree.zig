const std = @import("std");
const ordered = @import("ordered");
const livefs = @import("livefs.zig");
const mycelium = @import("../mycelium.zig");
const stores = @import("../stores.zig");
const wantfs = @import("../wantfs.zig");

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

const Generation = struct {
    arena: std.heap.ArenaAllocator,
    map: EntryMap,

    fn create(alloc: std.mem.Allocator) !*Generation {
        const generation = try alloc.create(Generation);
        generation.arena = std.heap.ArenaAllocator.init(alloc);
        generation.map = EntryMap.init(generation.arena.allocator());
        return generation;
    }

    fn destroy(self: *Generation, alloc: std.mem.Allocator) void {
        self.map.deinit();
        self.arena.deinit();
        alloc.destroy(self);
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
    generations: std.AutoHashMapUnmanaged(u64, *Generation),
    snapshot_counts: std.AutoHashMapUnmanaged(u64, usize),
    latest_gen: u64,
    last_compact_ns: i128,
    cancel_views: bool,

    pub fn init(self: *WorkTree, alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !void {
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
            .generations = .{},
            .snapshot_counts = .{},
            .latest_gen = 0,
            .last_compact_ns = monoNowNs(),
            .cancel_views = false,
        };
        const initial = try Generation.create(self.alloc);
        self.scanDirIntoGeneration(self.dir, "", initial) catch |err| {
            initial.destroy(self.alloc);
            self.deinit();
            return err;
        };

        self.latest_gen = 1;
        try self.generations.put(self.alloc, self.latest_gen, initial);
        try self.snapshot_counts.put(self.alloc, self.latest_gen, 0);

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

        var gen_it = self.generations.valueIterator();
        while (gen_it.next()) |gen_ptr| {
            gen_ptr.*.destroy(self.alloc);
        }
        self.generations.deinit(self.alloc);
        self.snapshot_counts.deinit(self.alloc);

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

    pub fn view(self: *WorkTree, io: std.Io, after_gen: ?u64) !Snapshot {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        try self.compactLocked();

        if (after_gen) |gen| {
            while (self.latest_gen <= gen) {
                if (self.cancel_views) return error.Canceled;
                try self.gen_cond.wait(io, &self.lock);
            }
        }

        if (self.snapshot_counts.getPtr(self.latest_gen)) |count| {
            count.* += 1;
        } else {
            try self.snapshot_counts.put(self.alloc, self.latest_gen, 1);
        }

        return .{
            .txnfs = self,
            .gen = self.latest_gen,
            .generation = self.generations.get(self.latest_gen).?,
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

        const latest = self.generations.get(self.latest_gen) orelse return error.NoGeneration;
        return toWantFS(latest, alloc);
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
            } else if (self.staging.count() > 0 and now - self.last_compact_ns >= compact_interval_ns) {
                should_compact = true;
            }
            self.lock.unlock(self.io);

            if (should_compact) self.compact() catch {};
            if (!saw_event and !should_compact) sleepMs(10);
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

        const base = self.generations.get(self.latest_gen).?;
        const next = try Generation.create(self.alloc);
        errdefer next.destroy(self.alloc);

        var it = try base.map.iterator();
        defer it.deinit();
        while (try it.next()) |entry| {
            if (pathAffectedByAny(entry.key.path, staged_paths.items)) continue;
            try putInGeneration(next, entry.key.path, entry.key.end_at, entry.value);
        }

        for (staged_paths.items) |path| {
            try self.scanPathIntoGeneration(path, next);
        }

        const new_gen = self.latest_gen + 1;
        try self.generations.put(self.alloc, new_gen, next);
        try self.snapshot_counts.put(self.alloc, new_gen, 0);
        self.latest_gen = new_gen;

        self.clearStagingLocked();
        self.last_compact_ns = monoNowNs();
        self.gen_cond.broadcast(self.io);
        self.collectGarbageLocked();
    }

    fn collectGarbageLocked(self: *WorkTree) void {
        var to_drop = std.ArrayList(u64).empty;
        defer to_drop.deinit(self.alloc);

        var it = self.snapshot_counts.iterator();
        while (it.next()) |entry| {
            const gen = entry.key_ptr.*;
            if (gen == self.latest_gen) continue;
            if (entry.value_ptr.* == 0) {
                to_drop.append(self.alloc, gen) catch {};
            }
        }

        for (to_drop.items) |gen| {
            if (self.generations.fetchRemove(gen)) |kv| {
                kv.value.destroy(self.alloc);
            }
            _ = self.snapshot_counts.remove(gen);
        }
    }

    fn releaseSnapshot(self: *WorkTree, gen: u64) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        if (self.snapshot_counts.getPtr(gen)) |count| {
            if (count.* > 0) count.* -= 1;
        }
        self.collectGarbageLocked();
    }

    fn scanPathIntoGeneration(self: *WorkTree, path: []const u8, gen_ptr: *Generation) !void {
        if (path.len == 0 or shouldIgnorePath(path)) return;

        const stat = self.dir.statFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => return err,
        };

        switch (stat.kind) {
            .directory => {
                try putInGeneration(gen_ptr, path, 0, .{ .info = .{ .mode = dir_mode } });
                var sub = try self.dir.openDir(self.io, path, .{ .iterate = true });
                defer sub.close(self.io);
                try self.scanDirIntoGeneration(sub, path, gen_ptr);
            },
            .file => {
                const data = try self.dir.readFileAlloc(self.io, path, self.alloc, .unlimited);
                defer self.alloc.free(data);
                try putFileEntries(gen_ptr, path, data);
            },
            else => {},
        }
    }

    fn scanDirIntoGeneration(self: *WorkTree, dir: std.Io.Dir, rel_prefix: []const u8, gen_ptr: *Generation) !void {
        var iter = dir.iterate();
        while (try iter.next(self.io)) |entry| {
            const rel_path = try joinPath(self.alloc, rel_prefix, entry.name);
            defer self.alloc.free(rel_path);
            if (shouldIgnorePath(rel_path)) continue;

            switch (entry.kind) {
                .directory => {
                    try putInGeneration(gen_ptr, rel_path, 0, .{ .info = .{ .mode = dir_mode } });
                    var sub = try dir.openDir(self.io, entry.name, .{ .iterate = true });
                    defer sub.close(self.io);
                    try self.scanDirIntoGeneration(sub, rel_path, gen_ptr);
                },
                .file => {
                    const data = try dir.readFileAlloc(self.io, entry.name, self.alloc, .unlimited);
                    defer self.alloc.free(data);
                    try putFileEntries(gen_ptr, rel_path, data);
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
};

pub const Snapshot = struct {
    txnfs: *WorkTree,
    gen: u64,
    generation: *Generation,
    ro: stores.RO = undefined,

    pub fn deinit(self: *Snapshot) void {
        self.txnfs.releaseSnapshot(self.gen);
        self.* = undefined;
    }

    pub fn lookup(self: Snapshot, path: []const u8) !?wantfs.Info {
        if (path.len == 0) return .{ .mode = dir_mode };

        if (self.generation.map.get(.{ .path = path, .end_at = 0 })) |value| {
            switch (value.*) {
                .info => |info| return info,
                .extent => return .{ .mode = file_mode },
            }
        }

        var it = try self.generation.map.iterator();
        defer it.deinit();
        while (try it.next()) |entry| {
            if (std.mem.eql(u8, entry.key.path, path)) {
                return switch (entry.value) {
                    .info => |info| info,
                    .extent => .{ .mode = file_mode },
                };
            }
            if (isDirectOrDescendant(entry.key.path, path)) {
                return .{ .mode = dir_mode };
            }
        }

        return null;
    }

    pub fn exportFS(self: Snapshot, alloc: std.mem.Allocator) !wantfs.MemFS {
        return toWantFS(self.generation, alloc);
    }
};

fn toWantFS(generation: *Generation, alloc: std.mem.Allocator) !wantfs.MemFS {
    var entries = std.ArrayList(wantfs.Entry).empty;
    defer entries.deinit(alloc);

    var it = try generation.map.iterator();
    defer it.deinit();
    while (try it.next()) |entry| {
        const path_copy = try alloc.dupe(u8, entry.key.path);
        errdefer alloc.free(path_copy);
        try entries.append(alloc, .{
            .key = .{ .path = path_copy, .end_at = entry.key.end_at },
            .value = entry.value,
        });
    }

    return .{
        .entries = try entries.toOwnedSlice(alloc),
    };
}

fn putFileEntries(generation: *Generation, path: []const u8, data: []const u8) !void {
    try putInGeneration(generation, path, 0, .{ .info = .{ .mode = file_mode } });

    var offset: usize = 0;
    while (offset < data.len) {
        const chunk_len = @min(max_blob_size, data.len - offset);
        const chunk = data[offset .. offset + chunk_len];

        var h: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(chunk, &h, .{});
        const cid: mycelium.CID = @bitCast(h);

        const end_at = offset + chunk_len;
        try putInGeneration(generation, path, end_at, .{ .extent = .{
            .ref = .{ .cid = cid },
            .len = @intCast(chunk_len),
        } });

        offset = end_at;
    }
}

fn putInGeneration(generation: *Generation, path: []const u8, end_at: usize, value: wantfs.Value) !void {
    const owned_path = try generation.arena.allocator().dupe(u8, path);
    try generation.map.put(.{ .path = owned_path, .end_at = @intCast(end_at) }, value);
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

fn pathAffectedByAny(candidate: []const u8, staged_paths: []const []const u8) bool {
    for (staged_paths) |changed| {
        if (isDirectOrDescendant(candidate, changed)) return true;
    }
    return false;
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

    var txnfs: WorkTree = undefined;
    try txnfs.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer txnfs.deinit();

    var snap = try txnfs.view(std.testing.io, null);
    defer snap.deinit();

    try std.testing.expect((try snap.lookup("alpha.txt")) != null);
    try std.testing.expect((try snap.lookup("sub")) != null);
    try std.testing.expect((try snap.lookup("sub/beta.txt")) != null);
    try std.testing.expect((try snap.lookup("missing")) == null);
}

test "background watcher stages and view compacts" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "a" });

    var txnfs: WorkTree = undefined;
    try txnfs.init(std.testing.allocator, std.testing.io, tmp.dir);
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

    var txnfs: WorkTree = undefined;
    try txnfs.init(std.testing.allocator, std.testing.io, tmp.dir);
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
    try std.testing.expect((try snap.lookup("later.txt")) != null);
}

test "large files are split into multiple extents" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const oversized = try std.testing.allocator.alloc(u8, max_blob_size + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 'x');

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "big.bin", .data = oversized });

    var txnfs: WorkTree = undefined;
    try txnfs.init(std.testing.allocator, std.testing.io, tmp.dir);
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
