const std = @import("std");
const stores = @import("stores.zig");

// Mem is an in-memory store backed by a hash map.
pub const Mem = struct {
    blobs: std.AutoHashMap(stores.CID, []u8),
    allocator: std.mem.Allocator,
    /// lock guards `blobs`. Mem may be posted to and read from concurrently
    /// (e.g. parallel import tasks), and AutoHashMap is not thread-safe.
    lock: std.Io.Mutex = .init,

    pub fn init(allocator: std.mem.Allocator) Mem {
        return .{
            .blobs = std.AutoHashMap(stores.CID, []u8).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Mem) void {
        var it = self.blobs.valueIterator();
        while (it.next()) |blob| {
            self.allocator.free(blob.*);
        }
        self.blobs.deinit();
    }

    pub fn rw(self: *Mem) stores.RW {
        return stores.RW{
            .ptr = self,
            .getFn = getFn,
            .postFn = postFn,
            .hashFn = stores.hash,
            .existsFn = existsFn,
        };
    }

    pub fn ro(self: *Mem) stores.RO {
        return stores.RO{
            .ptr = self,
            .getFn = getFn,
            .hashFn = stores.hash,
            .existsFn = existsFn,
        };
    }

    pub fn wo(self: *Mem) stores.WO {
        return stores.WO{
            .ptr = self,
            .postFn = postFn,
            .hashFn = stores.hash,
            .existsFn = existsFn,
        };
    }

    pub fn rwd(self: *Mem) stores.RWD {
        return stores.RWD{
            .ptr = self,
            .getFn = getFn,
            .postFn = postFn,
            .hashFn = stores.hash,
            .existsFn = existsFn,
            .deleteFn = deleteFn,
        };
    }

    pub fn get(self: *Mem, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        if (self.blobs.get(cid)) |blob| {
            // Enforce the read contract: a blob larger than `buf` is an error,
            // not a silent truncation.
            if (blob.len > buf.len) return error.ShortBuffer;
            // Copy under the lock: a concurrent delete frees the blob's bytes.
            @memcpy(buf[0..blob.len], blob);
            return @intCast(blob.len);
        }
        return error.BlobNotFound;
    }

    /// put stores `data` under `cid` as-is, without hashing. It exists for
    /// the read-through cache's fast layer, which warms blobs read from the
    /// slow layer at their existing CIDs; the CID is trusted, not derived.
    pub fn put(self: *Mem, io: std.Io, cid: stores.CID, data: []const u8) !void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const gop = try self.blobs.getOrPut(cid);
        if (!gop.found_existing) {
            // dupe is the only fallible step once the entry exists. On failure
            // the entry must be rolled back: its value would otherwise stay
            // undefined, and every later get/deinit walks it (a segfault when
            // the allocator is out of memory).
            const copy = self.allocator.dupe(u8, data) catch |err| {
                _ = self.blobs.remove(cid);
                return err;
            };
            gop.value_ptr.* = copy;
        }
    }

    pub fn exists(self: *Mem, io: std.Io, cids: []const stores.CID) anyerror!bool {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        for (cids) |cid| {
            if (!self.blobs.contains(cid)) return false;
        }
        return true;
    }

    pub fn delete(self: *Mem, io: std.Io, cids: []const stores.CID) anyerror!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        for (cids) |cid| {
            if (self.blobs.fetchRemove(cid)) |kv| {
                self.allocator.free(kv.value);
            }
        }
    }

    fn getFn(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        const self: *Mem = @ptrCast(@alignCast(ptr));
        return self.get(io, cid, buf);
    }

    fn postFn(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const []const u8) anyerror!stores.CID {
        const self: *Mem = @ptrCast(@alignCast(ptr));
        // Hash outside the lock so parallel posts don't serialize on it.
        const cid = stores.hashv(key, data);
        if (data.len == 1) {
            try self.put(io, cid, data[0]);
        } else {
            const buf = try stores.join(self.allocator, data);
            defer self.allocator.free(buf);
            try self.put(io, cid, buf);
        }
        return cid;
    }

    fn existsFn(ptr: *anyopaque, io: std.Io, cids: []const stores.CID, dst: *stores.BitSet) anyerror!void {
        const self: *Mem = @ptrCast(@alignCast(ptr));
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        for (cids, 0..) |cid, i| {
            dst.setValue(i, self.blobs.contains(cid));
        }
    }

    fn deleteFn(ptr: *anyopaque, io: std.Io, cids: []const stores.CID) anyerror!void {
        const self: *Mem = @ptrCast(@alignCast(ptr));
        return self.delete(io, cids);
    }
};
