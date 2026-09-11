const std = @import("std");
const stores = @import("stores.zig");

pub const CachedRO = Cached(stores.RO);
pub const CachedRW = Cached(stores.RW);

// Cached wraps a slow store with a fast store, using the fast store as a
// read-through cache. Reads consult the fast store first and warm it on a
// miss; writes go to the slow store only (the fast side is purely a read
// cache), and delete evicts from the fast store.
pub fn Cached(comptime Slow: type) type {
    return struct {
        slow: Slow,
        fast: stores.RWD,
        lock: std.Io.Mutex = .init,

        const Self = @This();

        pub fn init(slow: Slow, fast: stores.RWD) Self {
            return .{
                .slow = slow,
                .fast = fast,
                .lock = .init,
            };
        }

        pub fn get(self: *Self, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
            {
                self.lock.lockUncancelable(io);
                defer self.lock.unlock(io);
                var cids = [_]stores.CID{cid};
                if (try self.fast.exists(io, &cids)) {
                    return self.fast.get(io, cid, buf);
                }
            }
            const n = try self.slow.get(io, cid, buf);
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            if (n > 0) {
                const bytes = buf[0..@intCast(n)];
                const posted = try self.fast.post(io, bytes);
                if (posted != cid) {
                    var cids = [_]stores.CID{cid};
                    try self.fast.delete(io, &cids);
                }
            }
            return n;
        }

        pub fn exists(self: *Self, io: std.Io, cids: []const stores.CID) anyerror!bool {
            {
                self.lock.lockUncancelable(io);
                defer self.lock.unlock(io);
                if (try self.fast.exists(io, cids)) return true;
            }
            return self.slow.exists(io, cids);
        }

        pub fn hash(self: *Self, data: []const u8) stores.CID {
            return self.fast.hash(data);
        }

        pub fn post(self: *Self, io: std.Io, data: []const u8) anyerror!stores.CID {
            if (comptime Slow == stores.RO) @compileError("read-only cache cannot post");
            return self.slow.post(io, data);
        }

        pub fn delete(self: *Self, io: std.Io, cids: []const stores.CID) anyerror!void {
            if (comptime Slow == stores.RO) @compileError("read-only cache cannot delete");
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            return self.fast.delete(io, cids);
        }

        fn getImpl(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
            const self: *Self = @ptrCast(@alignCast(ptr));
            return self.get(io, cid, buf);
        }

        fn postImpl(ptr: *anyopaque, io: std.Io, data: []const u8) anyerror!stores.CID {
            const self: *Self = @ptrCast(@alignCast(ptr));
            return self.post(io, data);
        }

        fn existsImpl(ptr: *anyopaque, io: std.Io, cids: []const stores.CID) anyerror!bool {
            const self: *Self = @ptrCast(@alignCast(ptr));
            return self.exists(io, cids);
        }

        fn deleteImpl(ptr: *anyopaque, io: std.Io, cids: []const stores.CID) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            return self.delete(io, cids);
        }

        pub fn ro(self: *Self) stores.RO {
            return .{
                .ptr = self,
                .getFn = getImpl,
                .hashFn = self.fast.hashFn,
                .existsFn = existsImpl,
            };
        }

        pub fn wo(self: *Self) stores.WO {
            if (comptime Slow == stores.RO) @compileError("read-only cache cannot write");
            return .{
                .ptr = self,
                .postFn = postImpl,
                .hashFn = self.fast.hashFn,
                .existsFn = existsImpl,
            };
        }

        pub fn rw(self: *Self) stores.RW {
            if (comptime Slow == stores.RO) @compileError("read-only cache cannot write");
            return .{
                .ptr = self,
                .getFn = getImpl,
                .postFn = postImpl,
                .hashFn = self.fast.hashFn,
                .existsFn = existsImpl,
            };
        }

        pub fn rwd(self: *Self) stores.RWD {
            if (comptime Slow == stores.RO) @compileError("read-only cache cannot write");
            return .{
                .ptr = self,
                .getFn = getImpl,
                .postFn = postImpl,
                .hashFn = self.fast.hashFn,
                .existsFn = existsImpl,
                .deleteFn = deleteImpl,
            };
        }
    };
}

test "CachedRW post writes only to slow; read warms fast" {
    const alloc = std.testing.allocator;
    var slow = stores.Mem.init(alloc);
    defer slow.deinit();
    var fast = stores.Mem.init(alloc);
    defer fast.deinit();

    var cached = stores.CachedRW.init(slow.rw(), fast.rwd());

    const cid = try cached.post(std.testing.io, "hello");
    var cids = [_]stores.CID{cid};
    try std.testing.expect(try fast.rwd().exists(std.testing.io, &cids) == false);
    try std.testing.expect(try slow.rw().exists(std.testing.io, &cids));

    var buf: [16]u8 = undefined;
    const n = try cached.ro().get(std.testing.io, cid, &buf);
    try std.testing.expectEqual(@as(u32, 5), n);
    try std.testing.expectEqualStrings("hello", buf[0..n]);
    try std.testing.expect(try fast.rwd().exists(std.testing.io, &cids));
}

test "CachedRW delete evicts fast only" {
    const alloc = std.testing.allocator;
    var slow = stores.Mem.init(alloc);
    defer slow.deinit();
    var fast = stores.Mem.init(alloc);
    defer fast.deinit();

    var cached = stores.CachedRW.init(slow.rw(), fast.rwd());

    const cid = try slow.rw().post(std.testing.io, "hello");
    var cids = [_]stores.CID{cid};
    var buf: [16]u8 = undefined;
    _ = try cached.ro().get(std.testing.io, cid, &buf);
    try std.testing.expect(try fast.rwd().exists(std.testing.io, &cids));

    try cached.rwd().delete(std.testing.io, &cids);
    try std.testing.expect(try fast.rwd().exists(std.testing.io, &cids) == false);
    try std.testing.expect(try slow.rw().exists(std.testing.io, &cids));
}

test "CachedRO reads through and warms" {
    const alloc = std.testing.allocator;
    var slow = stores.Mem.init(alloc);
    defer slow.deinit();
    var fast = stores.Mem.init(alloc);
    defer fast.deinit();

    const cid = try slow.rw().post(std.testing.io, "data");
    var cached = stores.CachedRO.init(slow.ro(), fast.rwd());

    var cids = [_]stores.CID{cid};
    try std.testing.expect(try fast.rwd().exists(std.testing.io, &cids) == false);
    var buf: [16]u8 = undefined;
    const n = try cached.ro().get(std.testing.io, cid, &buf);
    try std.testing.expectEqual(@as(u32, 4), n);
    try std.testing.expect(try fast.rwd().exists(std.testing.io, &cids));
}

test "CachedRW partial-read does not cache truncated blob" {
    const alloc = std.testing.allocator;
    var slow = stores.Mem.init(alloc);
    defer slow.deinit();
    var fast = stores.Mem.init(alloc);
    defer fast.deinit();

    var cached = stores.CachedRW.init(slow.rw(), fast.rwd());

    const cid = try slow.rw().post(std.testing.io, "hello world this is a long blob");
    var cids = [_]stores.CID{cid};
    var buf: [4]u8 = undefined;
    const n = try cached.ro().get(std.testing.io, cid, &buf);
    try std.testing.expectEqual(@as(u32, 4), n);
    try std.testing.expect(try fast.rwd().exists(std.testing.io, &cids) == false);
}
