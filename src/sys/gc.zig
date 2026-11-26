//! gc.zig is the store's mark-and-sweep garbage collector: it removes the
//! content-addressed blobs no surviving root can reach.
//!
//! Reachability is defined by the Mycelium reference graph, not by a blob
//! inventory. The roots are the values that outlive a purge:
//!
//!   * every surviving task-cache entry (its Task input and cached result),
//!   * every surviving JobDB record (its task input and recorded outcome),
//!   * the git importer cache (each cached blob extent and each cached
//!     imported root's segment closure).
//!
//! A job record keeps its input and output alive because live jobs may still
//! read them; `want prune` removes the old, uncached records first, and then
//! the collector can reclaim what only they held.
//!
//! A root value's closure is walked with `myc.sync` into an in-memory marker
//! instead of a real store: the marker's `post` records the CID it computes
//! and its `exists` reports whether a CID is already recorded, so shared
//! subgraphs are walked once. Opaque refs (`Ref(Opaque)`, which in this tree
//! is only `wantfs.Segment`) are not descended into by Mycelium: when the walk
//! hits one, `Ref(Opaque).sync` raises `OpaqueNotSynced`. The walker catches
//! that, marks the segment's node/extent closure with the segment's own
//! `myceliumSync`, and resumes. The marker prunes what the aborted attempt
//! already marked, so each resume makes monotonic progress.
//!
//! The mark phase runs roots on several workers; the marker is sharded across
//! mutexes so posts and probes do not serialize. The sweep then enumerates
//! every persistent blob, keeps the marked ones, and deletes the rest from
//! both tiers, in parallel chunks.
//!
//! This collector is for store data blobs only. It has nothing to do with the
//! mvm translator's `gc`, which reclaims compiled functions.
const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs");
const myc = @import("mycelium");

const sys = @import("sys.zig");
const jobs = @import("job.zig");
const Cache = @import("cache.zig").Cache;
const JobRecord = @import("jobdb.zig").JobRecord;

const System = sys.System;
const Store = @import("store.zig").Store;

/// Stats reports what one `collect` removed.
pub const Stats = struct {
    /// marked is the number of distinct blobs the roots reach.
    marked: usize,
    /// deleted is the number of persistent blobs that were unreachable and
    /// removed.
    deleted: usize,
};

/// Marker is a thread-safe set of CIDs. It is sharded so concurrent mark
/// workers rarely contend: the shard is chosen from the CID itself.
const Marker = struct {
    const shard_count = 64;

    const Shard = struct {
        map: std.AutoHashMapUnmanaged(stores.CID, void) = .{},
        lock: std.Io.Mutex = .init,
    };

    alloc: std.mem.Allocator,
    shards: [shard_count]Shard = @splat(.{}),

    fn init(alloc: std.mem.Allocator) Marker {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *Marker, io: std.Io) void {
        for (&self.shards) |*s| {
            s.lock.lockUncancelable(io);
            defer s.lock.unlock(io);
            s.map.deinit(self.alloc);
        }
    }

    fn shard(self: *Marker, cid: stores.CID) *Shard {
        return &self.shards[@intCast(cid % shard_count)];
    }

    /// insert records `cid`, returning true when it was newly added.
    fn insert(self: *Marker, io: std.Io, cid: stores.CID) !bool {
        const s = self.shard(cid);
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        const gop = try s.map.getOrPut(self.alloc, cid);
        return !gop.found_existing;
    }

    /// insertBlob records a blob CID in both forms the sweep looks for: the
    /// full 256-bit CID (the LMDB tier's key) and its low 128 bits (the
    /// filesystem tier's on-disk name, which discards the high bits). The
    /// truncated form is a conservative extra mark: an unrelated full CID
    /// that happens to equal it only keeps a blob that could be collected,
    /// never drops one that is reachable.
    fn insertBlob(self: *Marker, io: std.Io, cid: stores.CID) !void {
        _ = try self.insert(io, cid);
        const low: u128 = @truncate(cid);
        _ = try self.insert(io, @as(stores.CID, low));
    }

    fn contains(self: *Marker, io: std.Io, cid: stores.CID) bool {
        const s = self.shard(cid);
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        return s.map.contains(cid);
    }
};

/// MarkStore adapts a Marker to the `stores.WO` vtable, so a Mycelium sync
/// can walk a value's closure into it. `last_missing` remembers the most
/// recent CID an `exists` probe found absent; the walker reads it to recover
/// the opaque ref that aborted a traversal.
const MarkStore = struct {
    marker: *Marker,
    last_missing: ?stores.CID = null,

    fn wo(self: *MarkStore) stores.WO {
        return .{
            .ptr = self,
            .postFn = postFn,
            .hashFn = stores.hash,
            .existsFn = existsFn,
        };
    }

    fn postFn(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const []const u8) anyerror!stores.CID {
        const self: *MarkStore = @ptrCast(@alignCast(ptr));
        const cid = stores.hashv(key, data);
        try self.marker.insertBlob(io, cid);
        return cid;
    }

    fn existsFn(ptr: *anyopaque, io: std.Io, cids: []const stores.CID) anyerror!bool {
        const self: *MarkStore = @ptrCast(@alignCast(ptr));
        var all = true;
        for (cids) |cid| {
            if (!self.marker.contains(io, cid)) {
                self.last_missing = cid;
                all = false;
            }
        }
        return all;
    }
};

/// markAnyValue marks every blob reachable from `av`. It retries around the
/// opaque refs Mycelium refuses to descend into (see the file comment).
fn markAnyValue(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, store: *MarkStore, av: myc.AnyValue) anyerror!void {
    while (true) {
        store.last_missing = null;
        myc.sync(myc.AnyValue, io, alloc, src, store.wo(), av) catch |err| switch (err) {
            error.OpaqueNotSynced => {
                const cid = store.last_missing orelse return err;
                try markSegment(io, alloc, src, store, cid);
                continue;
            },
            else => return err,
        };
        return;
    }
}

/// markSegment marks the closure of the Segment whose opaque ref is `cid`.
/// `cid` names the segment's Wire blob; `myceliumUnmarshal` recovers the
/// index, then `myceliumSync` copies the node/extent blobs and posts the Wire.
fn markSegment(io: std.Io, alloc: std.mem.Allocator, src: stores.RO, store: *MarkStore, cid: stores.CID) anyerror!void {
    const seg = try wantfs.Segment.myceliumUnmarshal(io, alloc, src, .{ .cid = cid });
    defer seg.deinit(alloc);
    try seg.myceliumSync(io, alloc, src, store.wo());
}

/// GitCtx carries the state the git-cache callbacks need.
const GitCtx = struct {
    io: std.Io,
    marker: *Marker,
    segments: *std.ArrayList(wantfs.Segment),
};

/// gitMarkCid records one cached blob extent. It runs inside forEachBlobCid's
/// read transaction, so it must not touch the store.
fn gitMarkCid(ctx: *GitCtx, cid: stores.CID) anyerror!void {
    try ctx.marker.insertBlob(ctx.io, cid);
}

/// gitCollectSegment buffers one cached import root. Syncing it opens store
/// read transactions, which LMDB forbids while forEachRootSegment's
/// transaction is open, so the caller syncs the buffered segments after it
/// returns.
fn gitCollectSegment(ctx: *GitCtx, seg: wantfs.Segment) anyerror!void {
    try ctx.segments.append(ctx.marker.alloc, seg);
}

/// JobRoots collects the input and result AnyValues of every surviving job
/// record into a flat root list.
const JobRoots = struct {
    alloc: std.mem.Allocator,
    roots: *std.ArrayList(myc.AnyValue),
};

fn collectJobRoot(ctx: *JobRoots, id: sys.FQJobID, rec: JobRecord) anyerror!void {
    _ = id;
    try ctx.roots.append(ctx.alloc, rec.task.input);
    if (rec.done) |done| switch (done.outcome) {
        .ok => |ok| try ctx.roots.append(ctx.alloc, ok.value),
        .err => |err_val| try ctx.roots.append(ctx.alloc, err_val),
        .sys_error => {},
    };
}

const MarkWorker = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    src: stores.RO,
    marker: *Marker,
    roots: []const myc.AnyValue,
    next: *std.atomic.Value(usize),

    fn run(self: MarkWorker) anyerror!void {
        var store = MarkStore{ .marker = self.marker };
        while (true) {
            const i = self.next.fetchAdd(1, .acq_rel);
            if (i >= self.roots.len) return;
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            try markAnyValue(self.io, arena.allocator(), self.src, &store, self.roots[i]);
        }
    }
};

const DeleteWorker = struct {
    io: std.Io,
    store: *Store,
    cids: []const stores.CID,

    fn run(self: DeleteWorker) anyerror!void {
        try self.store.delete(self.io, self.cids);
    }
};

/// max_workers is the compile-time ceiling for the mark/sweep worker arrays.
const max_workers = 8;

/// workerCount is how many mark/sweep workers to run. It is capped so a
/// machine with many cores does not multiply the transient per-value buffers
/// past a useful point.
fn workerCount() usize {
    const cpus = std.Thread.getCpuCount() catch 4;
    return @max(1, @min(cpus, max_workers));
}

/// collect runs one full GC over the system's store. It must not run while
/// jobs hold references into the store.
pub fn collect(system: *System, io: std.Io, alloc: std.mem.Allocator) !Stats {
    const src = system.store.rw().ro();

    var marker = Marker.init(alloc);
    defer marker.deinit(io);
    var store = MarkStore{ .marker = &marker };

    // Git importer cache roots: every cached blob extent, and every cached
    // imported root's segment closure. The roots are buffered first because
    // syncing a segment opens its own store read transactions.
    var git_segments: std.ArrayList(wantfs.Segment) = .empty;
    defer git_segments.deinit(alloc);
    var git_ctx = GitCtx{ .io = io, .marker = &marker, .segments = &git_segments };
    try system.git_import_cache.forEachBlobCid(io, &git_ctx, gitMarkCid);
    try system.git_import_cache.forEachRootSegment(io, &git_ctx, gitCollectSegment);
    for (git_segments.items) |seg| {
        try seg.myceliumSync(io, alloc, src, store.wo());
    }

    // Surviving roots: every task-cache entry (its input and its cached
    // result) and every job record (its input and its recorded outcome).
    // Roots are flattened to AnyValues so the workers need only one list.
    var roots: std.ArrayList(myc.AnyValue) = .empty;
    defer roots.deinit(alloc);

    const rows = try system.execs.cache.listRows(io, alloc);
    defer alloc.free(rows);
    for (rows) |row| {
        try roots.append(alloc, row.task.input);
        try roots.append(alloc, row.entry.result);
    }

    var job_roots = JobRoots{ .alloc = alloc, .roots = &roots };
    try system.jobdb.forEachJob(io, &job_roots, collectJobRoot);

    const n_workers = @min(workerCount(), @max(roots.items.len, 1));
    var next = std.atomic.Value(usize).init(0);
    const worker = MarkWorker{
        .io = io,
        .alloc = alloc,
        .src = src,
        .marker = &marker,
        .roots = roots.items,
        .next = &next,
    };
    var futures: [max_workers]std.Io.Future(anyerror!void) = undefined;
    for (0..n_workers) |i| futures[i] = std.Io.async(io, MarkWorker.run, .{worker});
    var first_err: ?anyerror = null;
    for (futures[0..n_workers]) |*f| {
        f.await(io) catch |err| {
            if (first_err == null) first_err = err;
        };
    }
    if (first_err) |err| return err;

    // Sweep: enumerate every persistent blob, keep the marked ones.
    const all = try system.store.listPersistentCids(io, alloc);
    defer alloc.free(all);
    var doomed: std.ArrayList(stores.CID) = .empty;
    defer doomed.deinit(alloc);
    var marked: usize = 0;
    for (all) |cid| {
        if (marker.contains(io, cid)) {
            marked += 1;
        } else {
            try doomed.append(alloc, cid);
        }
    }

    // Drop the in-memory caches before deleting: the FS presence set may name
    // blobs that are about to disappear.
    system.store.clearMemory(io);

    if (doomed.items.len > 0) {
        const d_workers = @min(workerCount(), doomed.items.len);
        const chunk = (doomed.items.len + d_workers - 1) / d_workers;
        var d_futures: [max_workers]std.Io.Future(anyerror!void) = undefined;
        var started: usize = 0;
        var w: usize = 0;
        while (w < d_workers and started < doomed.items.len) : (w += 1) {
            const end = @min(started + chunk, doomed.items.len);
            d_futures[w] = std.Io.async(io, DeleteWorker.run, .{DeleteWorker{
                .io = io,
                .store = system.store,
                .cids = doomed.items[started..end],
            }});
            started = end;
        }
        first_err = null;
        for (d_futures[0..w]) |*f| {
            f.await(io) catch |err| {
                if (first_err == null) first_err = err;
            };
        }
        if (first_err) |err| return err;
    }

    return .{ .marked = marked, .deleted = doomed.items.len };
}

test {
    std.testing.refAllDecls(@This());
}
