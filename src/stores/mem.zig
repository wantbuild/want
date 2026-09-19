const std = @import("std");
const stores = @import("stores.zig");

// Mem is an in-memory store backed by a hash map.
pub const Mem = struct {
    blobs: std.AutoHashMap(stores.CID, []u8),
    allocator: std.mem.Allocator,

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
        _ = io;
        if (self.blobs.get(cid)) |blob| {
            const n = @min(buf.len, blob.len);
            @memcpy(buf[0..n], blob[0..n]);
            return @intCast(n);
        }
        return error.BlobNotFound;
    }

    /// put stores `data` under `cid` as-is, without hashing. It exists for
    /// the read-through cache's fast layer, which warms blobs read from the
    /// slow layer at their existing CIDs; the CID is trusted, not derived.
    pub fn put(self: *Mem, cid: stores.CID, data: []const u8) !void {
        const gop = try self.blobs.getOrPut(cid);
        if (!gop.found_existing) {
            gop.value_ptr.* = try self.allocator.dupe(u8, data);
        }
    }

    pub fn exists(self: *Mem, io: std.Io, cids: []const stores.CID) anyerror!bool {
        _ = io;
        for (cids) |cid| {
            if (!self.blobs.contains(cid)) return false;
        }
        return true;
    }

    pub fn delete(self: *Mem, io: std.Io, cids: []const stores.CID) anyerror!void {
        _ = io;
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

    fn postFn(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const u8) anyerror!stores.CID {
        _ = io;
        const self: *Mem = @ptrCast(@alignCast(ptr));
        const cid = stores.hash(key, data);
        try self.put(cid, data);
        return cid;
    }

    fn existsFn(ptr: *anyopaque, io: std.Io, cids: []const stores.CID) anyerror!bool {
        const self: *Mem = @ptrCast(@alignCast(ptr));
        return self.exists(io, cids);
    }

    fn deleteFn(ptr: *anyopaque, io: std.Io, cids: []const stores.CID) anyerror!void {
        const self: *Mem = @ptrCast(@alignCast(ptr));
        return self.delete(io, cids);
    }
};
