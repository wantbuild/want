const std = @import("std");
const builtin = @import("builtin");
const stores = @import("stores");
const myc = @import("mycelium");
const lmdb = @import("lmdb");

/// default_blob_lmdb_cutoff is the default maximum size (exclusive) of a blob
/// stored inline in the LMDB blob table. Blobs strictly smaller than the
/// cutoff go to LMDB; larger blobs go to the filesystem. See Store.cutoff and
/// Store.setCutoff.
pub const default_blob_lmdb_cutoff: usize = 1 << 16;

/// default_max_cache_bytes bounds the in-memory LRU cache. It matches the
/// mycelium post cache's ceiling so the two caches together stay a modest
/// fraction of a build machine's memory.
pub const default_max_cache_bytes: usize = 64 << 20;

/// Store is the System's content-addressed blob store. It composes three
/// tiers:
///
///   * an in-memory LRU cache (the read-through fast path),
///   * a new named LMDB table `blobs` (small blobs stored inline), and
///   * FSStore, a filesystem store (large blobs).
///
/// A blob is content-addressed and immutable, so its CID is the same no matter
/// which tier holds it. Each blob is stored in exactly one tier (LMDB xor FS):
/// a post chooses a tier by size (`cutoff`), but if the blob already lives in
/// the other tier it is left there rather than duplicated. Reads cannot know
/// which tier a CID landed in without a lookup: `get` therefore probes the
/// tiers and returns the first hit. Reads warm the LRU cache.
///
/// Store must be heap-allocated (or otherwise reach a stable address) before
/// link() is called, since the cached views point into the struct.
///
/// Lookup order and concurrency are selectable so they can be measured, but
/// the production default is `.lmdb_first`, chosen by src/sys/store_bench.zig
/// (`zig build store-bench -Doptimize=ReleaseFast`). Over the cutoff range it
/// measured, per get:
///
///   tier           lmdb_first   fs_first    concurrent
///   LMDB hit       ~0.1-4 us    ~1-2 us     ~9-17 us
///   FS hit         ~29-58 us    ~32-49 us   ~62-71 us
///   miss           ~1 us        ~1 us       ~22-30 us
///
/// LMDB-first wins the common LMDB-resident case by ~1-2 us over FS-first
/// (and by far more once FS would have to open/stat), and gives up only a few
/// microseconds on FS-resident blobs. The concurrent probe loses everywhere to
/// task-spawn overhead. FSStore on its own (printed by the benchmark) reads at
/// ~22-32 us for blobs up to 256 KiB and ~60 us at 1 MiB (warm page cache),
/// while a post -- two BLAKE3 hashes plus the atomic write -- runs ~60-90 us up
/// to 64 KiB and ~0.75 ms at 1 MiB. If the workload ever shifts toward
/// FS-resident blobs, re-run the benchmark and switch `strategy`; `get` probes
/// every tier plus the LRU cache regardless, so a blob is always found
/// wherever it landed.
pub const LookupStrategy = enum {
    /// mem -> LMDB -> FS (production default).
    lmdb_first,
    /// mem -> FS -> LMDB.
    fs_first,
    /// mem -> FS only, never probing LMDB. This isolates the filesystem tier
    /// for benchmarking; a blob that lives only in LMDB reads as BlobNotFound.
    fs_only,
    /// mem, then an FS read that runs concurrently with an LMDB probe.
    concurrent,
};

pub const Store = struct {
    alloc: std.mem.Allocator,
    fs: FSStore,
    cache: LruCache,
    /// db is the inline LMDB tier: the named "blobs" table plus its write
    /// lock. Store only borrows the environment; System owns its lifetime.
    db: LmdbStore,
    /// cutoff is the exclusive size bound for the LMDB tier, adjustable at
    /// runtime with setCutoff. Read on the post path; atomic so an adjustment
    /// never tears relative to a concurrent post.
    cutoff: std.atomic.Value(usize),
    /// strategy selects the tier-probe order/concurrency used by get. See
    /// LookupStrategy and store_bench.zig.
    strategy: LookupStrategy = .lmdb_first,
    /// mctx is the System's trusted Mycelium context. It wraps the raw store
    /// with a shared post cache, so a blob posted repeatedly by any job
    /// (descriptors, task values, FS bytes) is hashed once. `rw()` hands out
    /// the cached views; `mycelium()` exposes the context itself for
    /// `pull`/`push`/`postT`.
    mctx: myc.Ctx,

    /// init opens (creating if needed) the blob table and builds the store.
    /// `dir` is the filesystem tier's directory and is owned by the returned
    /// Store (deinit closes it). `env` is borrowed.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        env: lmdb.Environment,
        cutoff: usize,
    ) !Store {
        var fs = FSStore.init(allocator, dir);
        // Until the function returns, `dir` is not yet owned by a caller-held
        // Store, so close it on any early return.
        errdefer fs.deinit(io);
        const db = try LmdbStore.init(env);
        return .{
            .alloc = allocator,
            .fs = fs,
            .cache = LruCache.init(allocator, default_max_cache_bytes),
            .db = db,
            .cutoff = .init(cutoff),
            .mctx = myc.Ctx.init(.{ .ro = undefined }, allocator),
        };
    }

    /// link wires the mycelium context to this store's final address. It must
    /// only be called once the Store no longer moves in memory.
    pub fn link(self: *Store) void {
        self.mctx.bind(.{ .rw = self.rawRw() });
    }

    pub fn deinit(self: *Store, io: std.Io) void {
        self.mctx.deinit();
        self.cache.deinit();
        self.fs.deinit(io);
    }

    /// setCutoff adjusts the exclusive LMDB size bound for future posts.
    /// Blobs already stored keep their tier; reads probe every tier, so they
    /// remain readable.
    pub fn setCutoff(self: *Store, n: usize) void {
        self.cutoff.store(n, .monotonic);
    }

    pub fn getCutoff(self: *Store) usize {
        return self.cutoff.load(.monotonic);
    }

    /// setMaxCacheBytes adjusts the in-memory LRU budget. Zero disables the
    /// read cache (a useful benchmark setting).
    pub fn setMaxCacheBytes(self: *Store, io: std.Io, n: usize) void {
        self.cache.setMaxBytes(io, n);
    }

    /// clearCache drops every cached blob, so the next read probes the
    /// persistent tiers.
    pub fn clearCache(self: *Store, io: std.Io) void {
        self.cache.clear(io);
    }

    /// rw returns the System's store with the shared post cache in front of
    /// it, so every poster that goes through the System shares the cache.
    pub fn rw(self: *Store) stores.RW {
        return self.mctx.rw();
    }

    /// mycelium returns the trusted context itself, for callers that need
    /// `pull`/`push`/`postT` rather than a raw store view.
    pub fn mycelium(self: *Store) *myc.Ctx {
        return &self.mctx;
    }

    /// rawRw is the uncached view over this Store. The mycelium context wraps
    /// it with the post cache; it must not route back through mctx.
    fn rawRw(self: *Store) stores.RW {
        return .{
            .ptr = self,
            .getFn = getFn,
            .postFn = postFn,
            .hashFn = stores.hash,
            .existsFn = existsFn,
        };
    }

    /// get probes the tiers in `strategy` order and returns the first hit,
    /// warming the LRU cache on a miss. Only BlobNotFound falls through; any
    /// other error (notably ShortBuffer) surfaces immediately.
    pub fn get(self: *Store, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        return switch (self.strategy) {
            .lmdb_first => self.getLmdbFirst(io, cid, buf),
            .fs_first => self.getFsFirst(io, cid, buf),
            .fs_only => self.getFsOnly(io, cid, buf),
            .concurrent => self.getConcurrent(io, cid, buf),
        };
    }

    /// getFsOnly probes the LRU and the filesystem tier only. It exists so the
    /// benchmark can isolate FSStore; production uses lmdb_first.
    fn getFsOnly(self: *Store, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        if (try self.cache.get(io, cid, buf)) |n| return n;
        const n = try self.fs.get(io, cid, buf);
        self.warm(io, cid, buf, n);
        return n;
    }

    fn getLmdbFirst(self: *Store, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        if (try self.cache.get(io, cid, buf)) |n| return n;

        if (try self.db.get(cid, buf)) |n| {
            self.warm(io, cid, buf, n);
            return n;
        }

        const n = try self.fs.get(io, cid, buf);
        self.warm(io, cid, buf, n);
        return n;
    }

    fn getFsFirst(self: *Store, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        if (try self.cache.get(io, cid, buf)) |n| return n;

        const n = self.fs.get(io, cid, buf) catch |err| switch (err) {
            stores.BlobNotFound => {
                const dbn = (try self.db.get(cid, buf)) orelse return stores.BlobNotFound;
                self.warm(io, cid, buf, dbn);
                return dbn;
            },
            else => return err,
        };
        self.warm(io, cid, buf, n);
        return n;
    }

    /// warm records a just-read blob in the LRU cache. A zero-length caller
    /// buffer is never warmed: FSStore's zero-buffer path returns 0 without
    /// reading, so warming it could store an empty blob under a nonempty CID.
    fn warm(self: *Store, io: std.Io, cid: stores.CID, buf: []const u8, n: u32) void {
        if (buf.len == 0) return;
        self.cache.put(io, cid, buf[0..@intCast(n)]) catch {};
    }

    /// getConcurrent starts the FS read into `buf` on another unit of
    /// concurrency while probing LMDB on this one. The LMDB probe holds its
    /// read transaction open until it knows hit/miss: on a hit it cancels the
    /// FS read (which may already have been writing `buf`) before copying the
    /// LMDB bytes in, so the two never touch `buf` at once; on a miss it
    /// awaits the FS read. If the Io cannot provide concurrency it falls back
    /// to the sequential LMDB-first order.
    fn getConcurrent(self: *Store, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        if (try self.cache.get(io, cid, buf)) |n| return n;

        var fs_fut = std.Io.concurrent(io, fsGet, .{ &self.fs, io, cid, buf }) catch {
            return self.getLmdbFirst(io, cid, buf);
        };

        var key: [32]u8 = @bitCast(cid);
        const txn = lmdb.Transaction.init(self.db.env, .{ .mode = .ReadOnly }) catch |err| {
            _ = fs_fut.cancel(io) catch {};
            return err;
        };
        defer txn.abort();
        const db = lmdb.Database{ .txn = txn, .dbi = self.db.dbi };
        const raw = (db.get(&key) catch |err| {
            _ = fs_fut.cancel(io) catch {};
            return err;
        }) orelse {
            const n = try fs_fut.await(io);
            self.warm(io, cid, buf, n);
            return n;
        };

        // Reap the FS read before touching `buf`; it writes into the same
        // buffer and may have run concurrently.
        _ = fs_fut.cancel(io) catch {};
        if (raw.len > buf.len) return error.ShortBuffer;
        @memcpy(buf[0..raw.len], raw);
        self.warm(io, cid, buf, @intCast(raw.len));
        return @intCast(raw.len);
    }

    pub fn exists(self: *Store, io: std.Io, cids: []const stores.CID) anyerror!bool {
        for (cids) |cid| {
            if (self.cache.exists(io, cid)) continue;
            if (try self.db.exists(cid)) continue;
            const one = [_]stores.CID{cid};
            if (try self.fs.exists(io, &one)) continue;
            return false;
        }
        return true;
    }

    /// listPersistentCids returns every blob CID held by the persistent tiers
    /// (the inline LMDB table and the filesystem). The in-memory LRU cache is
    /// deliberately excluded: it only mirrors blobs that also live in a
    /// persistent tier. A blob lives in exactly one tier (see the Store
    /// comment), so the result has no duplicates. The caller owns the slice.
    pub fn listPersistentCids(self: *Store, io: std.Io, alloc: std.mem.Allocator) ![]stores.CID {
        var out: std.ArrayList(stores.CID) = .empty;
        errdefer out.deinit(alloc);
        try self.db.listCids(alloc, &out);
        try self.fs.listCids(io, alloc, &out);
        return out.toOwnedSlice(alloc);
    }

    /// delete removes each CID from both persistent tiers and the in-memory
    /// read cache. A blob present in only one tier is removed from that tier;
    /// a CID present in neither is ignored, so double deletion is safe. The
    /// caller must ensure no concurrent reader needs the blobs being removed
    /// (the GC runs when no job is in flight).
    pub fn delete(self: *Store, io: std.Io, cids: []const stores.CID) !void {
        try self.db.deleteCids(io, cids);
        for (cids) |cid| {
            try self.fs.delete(io, cid);
            self.cache.remove(io, cid);
        }
    }

    /// clearMemory drops every in-memory cache: the LRU read cache, the
    /// filesystem tier's presence set, and the mycelium post cache. After a GC
    /// sweep those caches may name blobs that no longer exist, and a re-post
    /// must rewrite the blob instead of answering from the post cache.
    pub fn clearMemory(self: *Store, io: std.Io) void {
        self.cache.clear(io);
        self.fs.forgetAll(io);
        self.mctx.bind(.{ .rw = self.rawRw() });
    }

    pub fn post(self: *Store, io: std.Io, key: stores.CID, data: []const u8) anyerror!stores.CID {
        const cid = stores.hash(key, data);
        // Enforce the storage invariant: a blob lives in exactly one tier
        // (LMDB xor FS), never both. A blob may already be in the tier the
        // current cutoff would not pick (the cutoff changed, or it was stored
        // in an earlier session), so before writing the chosen tier, check the
        // other one. A content-addressed blob is immutable, so the existing
        // copy is already correct and the post is a no-op.
        if (data.len < self.getCutoff()) {
            const one = [_]stores.CID{cid};
            if (try self.fs.exists(io, &one)) return cid;
            try self.db.put(io, cid, data);
        } else {
            if (try self.db.exists(cid)) return cid;
            try self.fs.put(io, cid, data);
        }
        return cid;
    }

    pub fn postv(self: *Store, io: std.Io, key: stores.CID, data: []const []const u8) anyerror!stores.CID {
        if (data.len == 1) return self.post(io, key, data[0]);
        const cid = stores.hashv(key, data);
        var total: usize = 0;
        for (data) |part| total += part.len;
        const buf = try stores.join(self.alloc, data);
        defer self.alloc.free(buf);
        if (total < self.getCutoff()) {
            const one = [_]stores.CID{cid};
            if (try self.fs.exists(io, &one)) return cid;
            try self.db.put(io, cid, buf);
        } else {
            if (try self.db.exists(cid)) return cid;
            try self.fs.put(io, cid, buf);
        }
        return cid;
    }

    fn getFn(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        const self: *Store = @ptrCast(@alignCast(ptr));
        return self.get(io, cid, buf);
    }

    fn postFn(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const []const u8) anyerror!stores.CID {
        const self: *Store = @ptrCast(@alignCast(ptr));
        return self.postv(io, key, data);
    }

    fn existsFn(ptr: *anyopaque, io: std.Io, cids: []const stores.CID, dst: *stores.BitSet) anyerror!void {
        const self: *Store = @ptrCast(@alignCast(ptr));
        for (cids, 0..) |cid, i| {
            const one = [_]stores.CID{cid};
            dst.setValue(i, try self.exists(io, &one));
        }
    }
};

/// LmdbStore is the inline LMDB tier: the named "blobs" table in the shared
/// environment. Like FSStore it is private to this file, because its `put`
/// takes a caller-supplied CID and so bypasses the content-addressing the
/// public Store vtable provides.
const LmdbStore = struct {
    env: lmdb.Environment,
    dbi: lmdb.Database.DBI,
    /// lock serializes writes to `dbi`. LMDB permits only one writer at a time
    /// across the whole environment, and the importer caches write to the same
    /// environment.
    lock: std.Io.Mutex = .init,

    /// database is the named LMDB table holding inline blobs.
    const database = "blobs";

    /// init opens (creating if needed) the blob table and commits its handle
    /// into `env`, which is borrowed and must outlive the returned store.
    fn init(env: lmdb.Environment) !LmdbStore {
        const txn = try lmdb.Transaction.init(env, .{ .mode = .ReadWrite });
        var dbi: lmdb.Database.DBI = undefined;
        {
            errdefer txn.abort();
            const db = try txn.database(database, .{ .create = true });
            dbi = db.dbi;
        }
        // A failed commit already aborted the txn; aborting again would end
        // the shared write txn twice, freeing it while the environment still
        // points at it.
        try txn.commit();
        return .{ .env = env, .dbi = dbi };
    }

    /// get copies an inline blob into `buf`, returning null on a miss. The
    /// LMDB read is in-process; there is no io to await.
    fn get(self: *LmdbStore, cid: stores.CID, buf: []u8) anyerror!?u32 {
        var key: [32]u8 = @bitCast(cid);
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
        defer txn.abort();
        const db = lmdb.Database{ .txn = txn, .dbi = self.dbi };
        const raw = (try db.get(&key)) orelse return null;
        if (raw.len > buf.len) return error.ShortBuffer;
        @memcpy(buf[0..raw.len], raw);
        return @intCast(raw.len);
    }

    fn exists(self: *LmdbStore, cid: stores.CID) anyerror!bool {
        var key: [32]u8 = @bitCast(cid);
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
        defer txn.abort();
        const db = lmdb.Database{ .txn = txn, .dbi = self.dbi };
        return (try db.get(&key)) != null;
    }

    /// listCids appends every CID in the inline table to `out`. Keys are the
    /// raw 32-byte CID (see put); a malformed key is skipped.
    fn listCids(self: *LmdbStore, alloc: std.mem.Allocator, out: *std.ArrayList(stores.CID)) !void {
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
        defer txn.abort();
        const db = lmdb.Database{ .txn = txn, .dbi = self.dbi };
        var cursor = try db.cursor();
        defer cursor.deinit();
        var key = (try cursor.goToFirst()) orelse return;
        while (true) {
            if (key.len == @sizeOf(stores.CID)) {
                try out.append(alloc, @as(stores.CID, @bitCast(key[0..@sizeOf(stores.CID)].*)));
            }
            key = (try cursor.goToNext()) orelse break;
        }
    }

    /// deleteCids removes each CID's key from the inline table in one write
    /// transaction. A key that is not present is ignored.
    fn deleteCids(self: *LmdbStore, io: std.Io, cids: []const stores.CID) !void {
        if (cids.len == 0) return;
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadWrite });
        {
            errdefer txn.abort();
            const db = lmdb.Database{ .txn = txn, .dbi = self.dbi };
            for (cids) |cid| {
                var key: [32]u8 = @bitCast(cid);
                db.delete(&key) catch |err| switch (err) {
                    error.MDB_NOTFOUND => {},
                    else => return err,
                };
            }
        }
        // A failed commit already aborted the txn; aborting again would end
        // the shared write txn twice.
        try txn.commit();
    }

    /// put stores `data` under the caller-provided `cid` without hashing. Only
    /// Store, which computed the CID, may call this.
    fn put(self: *LmdbStore, io: std.Io, cid: stores.CID, data: []const u8) anyerror!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var key: [32]u8 = @bitCast(cid);
        const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadWrite });
        {
            errdefer txn.abort();
            const db = lmdb.Database{ .txn = txn, .dbi = self.dbi };
            try db.set(&key, data);
        }
        // A failed commit already aborted the txn; aborting again would end
        // the shared write txn twice.
        try txn.commit();
    }
};

/// fsGet is the FS tier as a free function, so getConcurrent can hand it to
/// std.Io.concurrent (which needs a plain function, not a method).
fn fsGet(fs: *FSStore, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
    return fs.get(io, cid, buf);
}

/// LruCache is a byte-bounded, map + intrusive doubly-linked-list LRU. It is
/// the Store's in-memory read cache; it is not a vtable store of its own.
///
/// Every mutation happens under `lock`. A `get` copies the blob out while
/// holding the lock, so it never hands the caller a pointer that a concurrent
/// `put`/eviction could free.
const LruCache = struct {
    alloc: std.mem.Allocator,
    map: std.AutoHashMapUnmanaged(stores.CID, *Node) = .{},
    head: ?*Node = null,
    tail: ?*Node = null,
    bytes: usize = 0,
    max_bytes: usize,
    lock: std.Io.Mutex = .init,

    const Node = struct {
        cid: stores.CID,
        data: []u8,
        prev: ?*Node = null,
        next: ?*Node = null,
    };

    fn init(alloc: std.mem.Allocator, max_bytes: usize) LruCache {
        return .{ .alloc = alloc, .max_bytes = max_bytes };
    }

    fn deinit(self: *LruCache) void {
        self.clearLocked();
        self.map.deinit(self.alloc);
    }

    fn unlink(self: *LruCache, n: *Node) void {
        if (n.prev) |p| p.next = n.next else self.head = n.next;
        if (n.next) |x| x.prev = n.prev else self.tail = n.prev;
        n.prev = null;
        n.next = null;
    }

    fn pushFront(self: *LruCache, n: *Node) void {
        n.prev = null;
        n.next = self.head;
        if (self.head) |h| h.prev = n;
        self.head = n;
        if (self.tail == null) self.tail = n;
    }

    fn touch(self: *LruCache, n: *Node) void {
        self.unlink(n);
        self.pushFront(n);
    }

    fn evictOne(self: *LruCache) void {
        const t = self.tail orelse return;
        self.unlink(t);
        _ = self.map.remove(t.cid);
        self.bytes -= t.data.len;
        self.alloc.free(t.data);
        self.alloc.destroy(t);
    }

    fn clearLocked(self: *LruCache) void {
        var node = self.head;
        while (node) |n| {
            const next = n.next;
            self.alloc.free(n.data);
            self.alloc.destroy(n);
            node = next;
        }
        self.head = null;
        self.tail = null;
        self.bytes = 0;
        self.map.clearRetainingCapacity();
    }

    fn clear(self: *LruCache, io: std.Io) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.clearLocked();
    }

    fn setMaxBytes(self: *LruCache, io: std.Io, n: usize) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.max_bytes = n;
        while (self.bytes > self.max_bytes) self.evictOne();
    }

    /// get returns the cached blob's length, or null on a miss. A cached blob
    /// larger than `buf` is ShortBuffer (and is left cached).
    fn get(self: *LruCache, io: std.Io, cid: stores.CID, buf: []u8) anyerror!?u32 {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        if (self.map.get(cid)) |n| {
            if (n.data.len > buf.len) return error.ShortBuffer;
            @memcpy(buf[0..n.data.len], n.data);
            self.touch(n);
            return @intCast(n.data.len);
        }
        return null;
    }

    fn exists(self: *LruCache, io: std.Io, cid: stores.CID) bool {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.map.contains(cid);
    }

    /// remove drops `cid` from the cache if present, freeing its node. A
    /// missing CID is a no-op.
    fn remove(self: *LruCache, io: std.Io, cid: stores.CID) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const removed = self.map.fetchRemove(cid) orelse return;
        const n = removed.value;
        self.unlink(n);
        self.bytes -= n.data.len;
        self.alloc.free(n.data);
        self.alloc.destroy(n);
    }

    /// put inserts or refreshes `cid` and evicts least-recently-used entries
    /// until the byte limit is met. A blob larger than the whole limit is
    /// not cached. A duplicate insert only refreshes recency: blobs are
    /// immutable, so the stored copy is already correct.
    fn put(self: *LruCache, io: std.Io, cid: stores.CID, data: []const u8) anyerror!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        if (self.map.get(cid)) |n| {
            self.touch(n);
            return;
        }
        if (data.len > self.max_bytes) return;
        const copy = try self.alloc.dupe(u8, data);
        errdefer self.alloc.free(copy);
        const n = try self.alloc.create(Node);
        n.* = .{ .cid = cid, .data = copy };
        errdefer self.alloc.destroy(n);
        try self.map.put(self.alloc, cid, n);
        self.pushFront(n);
        self.bytes += copy.len;
        while (self.bytes > self.max_bytes) self.evictOne();
    }
};

/// FSStore is the filesystem tier: content-addressed blobs under a directory.
const FSStore = struct {
    dir: std.Io.Dir,
    alloc: std.mem.Allocator,
    /// known holds every blob this process has confirmed present in `dir`:
    /// posted, written, or stat'ed. It shortcuts `post`/`exists`, which
    /// otherwise `statFile` the blob on every call. A blob enters the set only
    /// after a successful post or a successful stat, so a truncated or absent
    /// file is never trusted. Content-addressed blobs are immutable, so an
    /// entry never goes stale while the process lives.
    known: std.AutoHashMapUnmanaged(stores.CID, void) = .{},
    /// lock guards `known`. It is held only for map operations, never across
    /// file I/O, so posts and exists checks do not serialize.
    lock: std.Io.Mutex = .init,

    fn init(alloc: std.mem.Allocator, dir: std.Io.Dir) FSStore {
        return .{ .dir = dir, .alloc = alloc };
    }

    fn deinit(self: *FSStore, io: std.Io) void {
        self.known.deinit(self.alloc);
        self.dir.close(io);
    }

    fn get(self: *FSStore, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        // A zero-length request (e.g. an empty descriptor blob like Bit's)
        // cannot read anyway; readStreaming asserts on an empty read buffer.
        if (buf.len == 0) return 0;
        const name = fileName(cid);
        const file = self.dir.openFile(io, name[0..], .{}) catch |err| {
            if (err == error.FileNotFound) return stores.BlobNotFound;
            return err;
        };
        defer file.close(io);

        // Enforce the read contract: a blob larger than `buf` is
        // error.ShortBuffer, not a silent truncation. The size probe is issued
        // alongside the read so the check adds no round trip.
        var stat_fut = std.Io.async(io, std.Io.File.stat, .{ file, io });
        const bufs: []const []u8 = &.{buf};
        var read_fut = std.Io.async(io, std.Io.File.readStreaming, .{ file, io, bufs });
        const st = stat_fut.await(io) catch |err| {
            // The read is already in flight into `buf`; cancellation (or any
            // stat failure) must reap it before returning or the future leaks
            // with a live io_uring read writing into a buffer the caller is
            // free to reuse, and the runtime has a task that never completes.
            _ = read_fut.cancel(io) catch {};
            return err;
        };
        // readStreaming signals end-of-stream with error.EndOfStream, including
        // on the first read of a zero-length blob. A blob that is present but
        // empty is a successful 0-byte read, not a miss: get's contract is to
        // return the byte count, and callers distinguish absence by
        // error.BlobNotFound (from the open above). Without this an empty blob
        // (an empty list's data, Bit's descriptor, a data-less prog) reads as
        // missing.
        const n = read_fut.await(io) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return err,
        };
        if (st.size > buf.len) return error.ShortBuffer;
        self.remember(io, cid);
        return @intCast(n);
    }

    fn exists(self: *FSStore, io: std.Io, cids: []const stores.CID) anyerror!bool {
        for (cids) |cid| {
            if (self.isKnown(io, cid)) continue;
            const name = fileName(cid);
            _ = self.dir.statFile(io, name[0..], .{}) catch |err| {
                if (err == error.FileNotFound) return false;
                return err;
            };
            self.remember(io, cid);
        }
        return true;
    }

    /// put stores `data` under the caller-provided `cid` without hashing. Only
    /// Store, which computed the CID, may call this; the raw write would break
    /// the content-addressed abstraction, which is why FSStore is private.
    fn put(self: *FSStore, io: std.Io, cid: stores.CID, data: []const u8) anyerror!void {
        if (self.isKnown(io, cid)) return;
        const name = fileName(cid);

        // Blobs are content-addressed and immutable, so an already-present
        // blob of the expected size already holds exactly `data`; never
        // rewrite it. `writeFile` would truncate the destination first,
        // letting a concurrent reader observe a short or empty read of a blob
        // it depends on. A size mismatch means a stale truncated blob (e.g.
        // left by an interrupted writer), which the atomic write below heals.
        if (self.dir.statFile(io, name[0..], .{})) |st| {
            if (st.size == data.len) {
                self.remember(io, cid);
                return;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        // Create the blob out-of-place and atomically rename it, so a reader
        // sees either the previous complete blob or the new one, never a
        // partially-written file.
        var af = try self.dir.createFileAtomic(io, name[0..], .{ .replace = true });
        errdefer af.deinit(io);
        try af.file.writeStreamingAll(io, data);
        try af.replace(io);
        self.remember(io, cid);
    }

    /// fileName is the on-disk name of a blob: the low 128 bits of its CID as
    /// 32 lowercase hex digits. It runs on every store get/post/exists, so it
    /// encodes with vector bytes rather than the generic formatter.
    fn fileName(cid: stores.CID) [32]u8 {
        const v: u128 = @truncate(cid);
        const b: @Vector(16, u8) = @bitCast(v);
        // Most-significant byte first. On little-endian the u128's low byte is
        // element 0, so reverse; big-endian memory order is already MSB-first.
        const rev = if (comptime builtin.cpu.arch.endian() == .little)
            @shuffle(u8, b, undefined, reverse_mask)
        else
            b;
        const hi = hexChars((rev >> @as(@Vector(16, u3), @splat(4))) & @as(@Vector(16, u8), @splat(0x0f)));
        const lo = hexChars(rev & @as(@Vector(16, u8), @splat(0x0f)));
        return @bitCast(@shuffle(u8, hi, lo, interleave_mask));
    }

    inline fn hexChars(n: @Vector(16, u8)) @Vector(16, u8) {
        const gt9 = n > @as(@Vector(16, u8), @splat(9));
        const add = @select(u8, gt9, @as(@Vector(16, u8), @splat(39)), @as(@Vector(16, u8), @splat(0)));
        return n + @as(@Vector(16, u8), @splat('0')) + add;
    }

    const reverse_mask = blk: {
        var m: [16]i32 = undefined;
        for (0..16) |i| m[i] = @intCast(15 - i);
        break :blk m;
    };

    const interleave_mask = blk: {
        var m: [32]i32 = undefined;
        for (0..16) |j| {
            m[2 * j] = @intCast(j);
            m[2 * j + 1] = ~@as(i32, @intCast(j));
        }
        break :blk m;
    };

    /// isKnown reports whether this process has confirmed `cid` present.
    fn isKnown(self: *FSStore, io: std.Io, cid: stores.CID) bool {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.known.contains(cid);
    }

    /// remember marks `cid` present. A duplicate insert is a no-op.
    fn remember(self: *FSStore, io: std.Io, cid: stores.CID) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.known.put(self.alloc, cid, {}) catch {};
    }

    /// forget drops `cid` from the presence set after its file is removed.
    fn forget(self: *FSStore, io: std.Io, cid: stores.CID) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        _ = self.known.remove(cid);
    }

    /// forgetAll empties the presence set. Called after a GC sweep, when the
    /// set's entries may name blobs that no longer exist.
    fn forgetAll(self: *FSStore, io: std.Io) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.known.clearRetainingCapacity();
    }

    /// listCids appends the CID of every blob file in the directory to `out`.
    /// A name that is not 32 lowercase hex digits (or not a file) is skipped;
    /// only Store writes here, so such entries are foreign and ignored.
    fn listCids(self: *FSStore, io: std.Io, alloc: std.mem.Allocator, out: *std.ArrayList(stores.CID)) !void {
        var it = self.dir.iterate();
        while (try it.next(io)) |ent| {
            if (ent.kind != .file) continue;
            if (ent.name.len != 32) continue;
            const low = std.fmt.parseInt(u128, ent.name, 16) catch continue;
            try out.append(alloc, @as(stores.CID, low));
        }
    }

    /// delete removes `cid`'s blob file. A missing file is not an error: the
    /// caller may be sweeping a CID that lived only in the LMDB tier.
    fn delete(self: *FSStore, io: std.Io, cid: stores.CID) !void {
        const name = fileName(cid);
        self.dir.deleteFile(io, name[0..]) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        self.forget(io, cid);
    }
};

test "fileName encodes the low 128 bits as 32 hex digits" {
    const cases = [_]struct { cid: stores.CID, want: []const u8 }{
        .{ .cid = 0, .want = "00000000000000000000000000000000" },
        .{ .cid = 0x00112233445566778899aabbccddeeff, .want = "00112233445566778899aabbccddeeff" },
        .{ .cid = std.math.maxInt(u256), .want = "ffffffffffffffffffffffffffffffff" },
        .{ .cid = 0xdeadbeefcafebabe_deadbeefcafebabe_1122334455667788, .want = "deadbeefcafebabe1122334455667788" },
    };
    for (cases) |c| {
        const got = FSStore.fileName(c.cid);
        try std.testing.expectEqualStrings(c.want, &got);
    }
}

test "LruCache evicts least-recently-used entries" {
    const io = std.testing.io;
    var c = LruCache.init(std.testing.allocator, 12);
    defer c.deinit();

    // Insert a (4), b (4), c (4): 12 bytes exactly.
    try c.put(io, 1, "aaaa");
    try c.put(io, 2, "bbbb");
    try c.put(io, 3, "cccc");

    // Touch a so b is now least-recently-used, then insert d, which must evict b.
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(u32, 4), (try c.get(io, 1, &buf)).?);
    try c.put(io, 4, "dddd");

    try std.testing.expect((try c.get(io, 1, &buf)) != null);
    try std.testing.expect((try c.get(io, 2, &buf)) == null);
    try std.testing.expect((try c.get(io, 3, &buf)) != null);
    try std.testing.expect((try c.get(io, 4, &buf)) != null);
}

test "LruCache skips blobs larger than the budget and copies on insert" {
    const io = std.testing.io;
    var c = LruCache.init(std.testing.allocator, 4);
    defer c.deinit();

    var big = [_]u8{ 'x', 'x', 'x', 'x', 'x' };
    try c.put(io, 1, &big);
    try std.testing.expect(!c.exists(io, 1));

    // The cache copies: mutating the caller's buffer after put must not change
    // what is served.
    var src = [_]u8{ 'o', 'k' };
    try c.put(io, 2, &src);
    src[0] = 'n';
    src[1] = 'o';
    var buf: [8]u8 = undefined;
    const n = (try c.get(io, 2, &buf)).?;
    try std.testing.expectEqualStrings("ok", buf[0..n]);
}

test "LruCache returns ShortBuffer without evicting the entry" {
    const io = std.testing.io;
    var c = LruCache.init(std.testing.allocator, 64);
    defer c.deinit();

    try c.put(io, 1, "hello");
    var small: [2]u8 = undefined;
    try std.testing.expectError(error.ShortBuffer, c.get(io, 1, &small));
    try std.testing.expect(c.exists(io, 1));
    var full: [8]u8 = undefined;
    try std.testing.expectEqual(@as(u32, 5), (try c.get(io, 1, &full)).?);
}

test "Store routes blobs by cutoff and reads from either tier" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "blob");
    const blob_dir = try tmp.dir.openDir(io, "blob", .{});

    try tmp.dir.createDirPath(io, "lmdb");
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = try std.Io.Dir.realPath(tmp.dir, io, &real_buf);
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/lmdb", .{real_buf[0..real_len]});
    path_buf[path.len] = 0;
    const env = try lmdb.Environment.init(@ptrCast(path.ptr), .{ .max_dbs = 4 });
    defer env.deinit();

    // cutoff 4: "tiny" (4 bytes) is not < 4, so it lands in FS; "hi" (2) lands
    // in LMDB.
    var store = try Store.init(alloc, io, blob_dir, env, 4);
    store.link();
    defer store.deinit(io);

    const rw = store.rawRw();
    const small = try rw.post(io, 0, "hi");
    const large = try rw.post(io, 0, "tiny");

    // The small blob is only in the LMDB table; the large one only on disk.
    try std.testing.expect(try store.db.exists(small));
    var missing_one = [_]stores.CID{small};
    try std.testing.expect(!try store.fs.exists(io, &missing_one));
    var large_one = [_]stores.CID{large};
    try std.testing.expect(!try store.db.exists(large));
    try std.testing.expect(try store.fs.exists(io, &large_one));

    // Both are readable through the Store, and each warms the LRU cache.
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(u32, 2), try store.get(io, small, &buf));
    try std.testing.expectEqualStrings("hi", buf[0..2]);
    try std.testing.expectEqual(@as(u32, 4), try store.get(io, large, &buf));
    try std.testing.expectEqualStrings("tiny", buf[0..4]);
    try std.testing.expect(store.cache.exists(io, small));
    try std.testing.expect(store.cache.exists(io, large));

    // exists is satisfied by any tier.
    var both = [_]stores.CID{ small, large };
    try std.testing.expect(try store.exists(io, &both));
    var absent = [_]stores.CID{0xDEAD};
    try std.testing.expect(!try store.exists(io, &absent));
}

test "Store.setCutoff only affects new posts" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "blob");
    const blob_dir = try tmp.dir.openDir(io, "blob", .{});

    try tmp.dir.createDirPath(io, "lmdb");
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = try std.Io.Dir.realPath(tmp.dir, io, &real_buf);
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/lmdb", .{real_buf[0..real_len]});
    path_buf[path.len] = 0;
    const env = try lmdb.Environment.init(@ptrCast(path.ptr), .{ .max_dbs = 4 });
    defer env.deinit();

    var store = try Store.init(alloc, io, blob_dir, env, 0);
    store.link();
    defer store.deinit(io);

    // cutoff 0: everything goes to FS.
    const a = try store.post(io, 0, "one");
    var a_one = [_]stores.CID{a};
    try std.testing.expect(!try store.db.exists(a));
    try std.testing.expect(try store.fs.exists(io, &a_one));

    // Raise the cutoff; a new post now lands in LMDB, and the old blob is
    // still readable through the combined store.
    store.setCutoff(64);
    const b = try store.post(io, 0, "two");
    try std.testing.expect(try store.db.exists(b));

    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(u32, 3), try store.get(io, a, &buf));
    try std.testing.expectEqualStrings("one", buf[0..3]);
    try std.testing.expectEqual(@as(u32, 3), try store.get(io, b, &buf));
    try std.testing.expectEqualStrings("two", buf[0..3]);
}

test "Store.get returns correct bytes under every LookupStrategy" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "blob");
    const blob_dir = try tmp.dir.openDir(io, "blob", .{});

    try tmp.dir.createDirPath(io, "lmdb");
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = try std.Io.Dir.realPath(tmp.dir, io, &real_buf);
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/lmdb", .{real_buf[0..real_len]});
    path_buf[path.len] = 0;
    const env = try lmdb.Environment.init(@ptrCast(path.ptr), .{ .max_dbs = 4 });
    defer env.deinit();

    var store = try Store.init(alloc, io, blob_dir, env, 64);
    store.link();
    defer store.deinit(io);

    // One blob in each tier.
    const in_lmdb = try store.post(io, 0, "lmdb-resident");
    store.setCutoff(0);
    const in_fs = try store.post(io, 0, "fs-resident");

    var buf: [32]u8 = undefined;
    for ([_]LookupStrategy{ .lmdb_first, .fs_first, .concurrent }) |strat| {
        store.strategy = strat;
        store.clearCache(io);

        const n1 = try store.get(io, in_lmdb, &buf);
        try std.testing.expectEqualStrings("lmdb-resident", buf[0..n1]);
        const n2 = try store.get(io, in_fs, &buf);
        try std.testing.expectEqualStrings("fs-resident", buf[0..n2]);
        try std.testing.expectError(stores.BlobNotFound, store.get(io, 0xDEAD, &buf));
    }
}

test "Store.post never stores the same blob in both tiers" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "blob");
    const blob_dir = try tmp.dir.openDir(io, "blob", .{});

    try tmp.dir.createDirPath(io, "lmdb");
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = try std.Io.Dir.realPath(tmp.dir, io, &real_buf);
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/lmdb", .{real_buf[0..real_len]});
    path_buf[path.len] = 0;
    const env = try lmdb.Environment.init(@ptrCast(path.ptr), .{ .max_dbs = 4 });
    defer env.deinit();

    var store = try Store.init(alloc, io, blob_dir, env, 64);
    store.link();
    defer store.deinit(io);

    // First post: 5 bytes < 64, so LMDB.
    const alpha = try store.post(io, 0, "alpha");
    var a = [_]stores.CID{alpha};
    try std.testing.expect(try store.db.exists(alpha));
    try std.testing.expect(!try store.fs.exists(io, &a));

    // Lower the cutoff so a naive post would pick FS. The existing LMDB copy
    // must win; no FS copy may appear.
    store.setCutoff(0);
    try std.testing.expectEqual(alpha, try store.post(io, 0, "alpha"));
    try std.testing.expect(try store.db.exists(alpha));
    try std.testing.expect(!try store.fs.exists(io, &a));

    // New blob at cutoff 0 goes to FS.
    const beta = try store.post(io, 0, "beta");
    var b = [_]stores.CID{beta};
    try std.testing.expect(try store.fs.exists(io, &b));
    try std.testing.expect(!try store.db.exists(beta));

    // Raise the cutoff so a naive post would pick LMDB. The existing FS copy
    // must win; no LMDB copy may appear.
    store.setCutoff(64);
    try std.testing.expectEqual(beta, try store.post(io, 0, "beta"));
    try std.testing.expect(try store.fs.exists(io, &b));
    try std.testing.expect(!try store.db.exists(beta));
}
