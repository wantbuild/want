const std = @import("std");
const stores = @import("stores");
const values = @import("values.zig");
const myc = @import("mycelium.zig");

/// Ctx is a Mycelium context. It protects a `trusted` store: values from an
/// untrusted source are `pull`ed in with `sync`, which copies the value's
/// reference closure into the trusted store and skips every part it already
/// holds. Values minted locally are `post`ed, and `push` copies a value back
/// out to another store.
///
/// Posting is content-addressed but stateless, so `post`/`postT` memoize the
/// (key, bytes) -> CID mapping: a repeated post is answered by a cheap
/// fingerprint plus an exact byte compare instead of a keyed BLAKE3.
pub const Ctx = struct {
    pub const Store = union(enum) {
        wo: stores.WO,
        ro: stores.RO,
        rw: stores.RW,

        pub fn getro(self: Store) !stores.RO {
            return switch (self) {
                .ro => self.ro,
                .rw => |s| s.ro(),
                .wo => error.NotReader,
            };
        }

        pub fn getwo(self: Store) !stores.WO {
            return switch (self) {
                .ro => error.NotWriter,
                .rw => |s| s.wo(),
                .wo => self.wo,
            };
        }

        pub fn exists(self: Store, io: std.Io, cids: []const stores.CID) !bool {
            return switch (self) {
                .ro => |s| s.existsAll(io, cids),
                .rw => |s| s.existsAll(io, cids),
                .wo => |s| s.existsAll(io, cids),
            };
        }
    };

    trusted: Store,
    alloc: std.mem.Allocator,

    /// cache maps a fingerprint of (key, bytes) to a memo entry. The
    /// fingerprint only selects a candidate; `cacheGet` compares the key and
    /// bytes exactly, so a collision can never return the wrong CID, and an
    /// entry only exists after a successful post.
    cache: std.AutoHashMapUnmanaged(u64, Entry) = .{},
    cache_bytes: usize = 0,
    /// lock guards `cache`; it is never held across the underlying post.
    lock: std.Io.Mutex = .init,

    /// max_cache_bytes bounds the bytes the cache copies; blobs larger than
    /// max_cache_blob are not cached. A full cache just stops accepting.
    const max_cache_bytes = 64 << 20;
    const max_cache_blob = 1 << 20;

    const Entry = struct {
        key: stores.CID,
        cid: stores.CID,
        data: []u8,
    };

    pub fn init(s: Store, a: std.mem.Allocator) Ctx {
        return .{
            .trusted = s,
            .alloc = a,
        };
    }

    pub fn deinit(self: *Ctx) void {
        var it = self.cache.valueIterator();
        while (it.next()) |e| self.alloc.free(e.data);
        self.cache.deinit(self.alloc);
    }

    /// post writes `data` under `key` to the trusted store and returns its
    /// CID, reusing a cached CID when the same (key, bytes) was posted before.
    pub fn post(self: *Ctx, io: std.Io, key: stores.CID, data: []const u8) !stores.CID {
        const fp = fingerprint(key, data);
        if (self.cacheGet(io, fp, key, data)) |cid| return cid;
        const cid = try (try self.trusted.getwo()).post(io, key, data);
        self.cachePut(io, fp, key, cid, data);
        return cid;
    }

    /// postv posts `data`, which may be split across slices. It joins the
    /// parts and delegates to post so the fingerprint sees the same bytes.
    pub fn postv(self: *Ctx, io: std.Io, key: stores.CID, data: []const []const u8) !stores.CID {
        if (data.len == 1) return self.post(io, key, data[0]);
        const buf = try stores.join(self.alloc, data);
        defer self.alloc.free(buf);
        return self.post(io, key, buf);
    }

    /// pull syncs from an untrusted source into the trusted Store.
    pub fn pull(self: *Ctx, io: std.Io, src: stores.RO, T: type, x: T) !void {
        return myc.sync(T, io, self.alloc, src, try self.trusted.getwo(), x);
    }

    /// check verifies a value's reference closure against the trusted Store
    /// without copying anything.
    pub fn check(self: *Ctx, io: std.Io, comptime T: type, x: T) !void {
        return myc.check(T, io, self.alloc, try self.trusted.getro(), x);
    }

    /// push syncs a value out of the trusted Store into `dst`.
    pub fn push(self: *Ctx, io: std.Io, dst: stores.WO, T: type, x: T) !void {
        return myc.sync(T, io, self.alloc, try self.trusted.getro(), dst, x);
    }

    /// postT writes a value to the trusted store through the post cache.
    pub fn postT(self: *Ctx, io: std.Io, comptime T: type, x: T) !values.Ref(T) {
        if (!values.isValue(T)) return error.NotAMyceliumValue;
        var x2 = x;
        const trusted_wo = try self.trusted.getwo();
        const sk = try values.storeKey(T, io, trusted_wo);
        const cid = try self.post(io, sk, values.asBytes(T, &x2));
        return .{ .cid = cid };
    }

    /// loadT reads a value from the trusted store.
    pub fn loadT(self: *Ctx, io: std.Io, comptime T: type, ref: values.Ref(T)) !T {
        return values.load(T, io, try self.trusted.getro(), ref);
    }

    /// bind points the Ctx at a new trusted store and clears the cache: a
    /// cached CID names a blob that was posted to the old store, and a new
    /// store may not have it. (CIDs are store-independent; presence is not.)
    pub fn bind(self: *Ctx, s: Store) void {
        self.trusted = s;
        var it = self.cache.valueIterator();
        while (it.next()) |e| self.alloc.free(e.data);
        self.cache.clearRetainingCapacity();
        self.cache_bytes = 0;
    }

    /// ro/rw/wo return store views backed by this Ctx, so posts made through
    /// them share the cache. The views borrow `self`, which must outlive them.
    pub fn ro(self: *Ctx) stores.RO {
        return .{ .ptr = self, .getFn = getImpl, .hashFn = stores.hash, .existsFn = existsImpl };
    }

    pub fn rw(self: *Ctx) stores.RW {
        return .{
            .ptr = self,
            .getFn = getImpl,
            .postFn = postImpl,
            .hashFn = stores.hash,
            .existsFn = existsImpl,
        };
    }

    pub fn wo(self: *Ctx) stores.WO {
        return .{ .ptr = self, .postFn = postImpl, .hashFn = stores.hash, .existsFn = existsImpl };
    }

    fn postImpl(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const []const u8) anyerror!stores.CID {
        const self: *Ctx = @ptrCast(@alignCast(ptr));
        return self.postv(io, key, data);
    }

    fn getImpl(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        const self: *Ctx = @ptrCast(@alignCast(ptr));
        return (try self.trusted.getro()).get(io, cid, buf);
    }

    fn existsImpl(ptr: *anyopaque, io: std.Io, cids: []const stores.CID, dst: *stores.BitSet) anyerror!void {
        const self: *Ctx = @ptrCast(@alignCast(ptr));
        for (cids, 0..) |cid, i| {
            const one = [_]stores.CID{cid};
            dst.setValue(i, try self.trusted.exists(io, &one));
        }
    }

    /// fingerprint selects a candidate cache entry; it is never trusted for
    /// correctness.
    fn fingerprint(key: stores.CID, data: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&key));
        h.update(data);
        return h.final();
    }

    fn cacheGet(self: *Ctx, io: std.Io, fp: u64, key: stores.CID, data: []const u8) ?stores.CID {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const e = self.cache.get(fp) orelse return null;
        if (e.key != key or e.data.len != data.len) return null;
        if (!std.mem.eql(u8, e.data, data)) return null;
        return e.cid;
    }

    fn cachePut(self: *Ctx, io: std.Io, fp: u64, key: stores.CID, cid: stores.CID, data: []const u8) void {
        if (data.len > max_cache_blob) return;
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        if (self.cache.getPtr(fp)) |e| {
            if (e.key == key and e.data.len == data.len and std.mem.eql(u8, e.data, data)) {
                e.cid = cid;
                return;
            }
        }
        if (self.cache.fetchRemove(fp)) |old| {
            self.cache_bytes -= old.value.data.len;
            self.alloc.free(old.value.data);
        }
        if (self.cache_bytes + data.len > max_cache_bytes) return;
        const owned = self.alloc.dupe(u8, data) catch return;
        self.cache.put(self.alloc, fp, .{ .key = key, .cid = cid, .data = owned }) catch {
            self.alloc.free(owned);
            return;
        };
        self.cache_bytes += data.len;
    }
};

test {
    std.testing.refAllDecls(@This());
    _ = @import("ctx_test.zig");
}
