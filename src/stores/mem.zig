const std = @import("std");
const stores = @import("stores.zig");
const hasher = @import("hasher");

// Mem is an in-memory store backed by a hash map.
pub const Mem = struct {
    blobs: std.AutoHashMap(stores.CID, []u8),
    allocator: std.mem.Allocator,
    hasher: ?*hasher.Hasher,

    pub fn init(allocator: std.mem.Allocator) Mem {
        return .{
            .blobs = std.AutoHashMap(stores.CID, []u8).init(allocator),
            .allocator = allocator,
            .hasher = null,
        };
    }

    pub fn initHasher(allocator: std.mem.Allocator, hasher_: *hasher.Hasher) Mem {
        return .{
            .blobs = std.AutoHashMap(stores.CID, []u8).init(allocator),
            .allocator = allocator,
            .hasher = hasher_,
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
            .getFn = get,
            .postFn = post,
            .hashFn = stores.hash,
            .existsFn = exists,
        };
    }

    pub fn ro(self: *Mem) stores.RO {
        return stores.RO{
            .ptr = self,
            .getFn = get,
            .hashFn = stores.hash,
            .existsFn = exists,
        };
    }

    pub fn wo(self: *Mem) stores.WO {
        return stores.WO{
            .ptr = self,
            .postFn = post,
            .hashFn = stores.hash,
            .existsFn = exists,
        };
    }

    pub fn rwd(self: *Mem) stores.RWD {
        return stores.RWD{
            .ptr = self,
            .getFn = get,
            .postFn = post,
            .hashFn = stores.hash,
            .existsFn = exists,
            .deleteFn = delete,
        };
    }

    fn get(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        _ = io;
        const self: *Mem = @ptrCast(@alignCast(ptr));
        if (self.blobs.get(cid)) |blob| {
            const n = @min(buf.len, blob.len);
            @memcpy(buf[0..n], blob[0..n]);
            return @intCast(n);
        }
        return error.NotFound;
    }

    fn post(ptr: *anyopaque, io: std.Io, data: []const u8) anyerror!stores.CID {
        const self: *Mem = @ptrCast(@alignCast(ptr));
        const cid = if (self.hasher) |h| blk: {
            var f = h.hash(io, data);
            break :blk f.await(io);
        } else stores.hash(data);
        const gop = try self.blobs.getOrPut(cid);
        if (!gop.found_existing) {
            gop.value_ptr.* = try self.allocator.dupe(u8, data);
        }
        return cid;
    }

    fn exists(ptr: *anyopaque, io: std.Io, cids: []stores.CID) anyerror!bool {
        _ = io;
        const self: *Mem = @ptrCast(@alignCast(ptr));
        for (cids) |cid| {
            if (!self.blobs.contains(cid)) return false;
        }
        return true;
    }

    fn delete(ptr: *anyopaque, io: std.Io, cids: []const stores.CID) anyerror!void {
        _ = io;
        const self: *Mem = @ptrCast(@alignCast(ptr));
        for (cids) |cid| {
            if (self.blobs.fetchRemove(cid)) |kv| {
                self.allocator.free(kv.value);
            }
        }
    }
};