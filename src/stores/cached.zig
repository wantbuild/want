const std = @import("std");
const stores = @import("stores.zig");

// Cached wraps a slow store with a fast store, using the fast store as a
// read-through cache. Reads consult the fast store first and warm it on a
// miss; writes go to the slow store only (the fast side is purely a read
// cache), and delete evicts from the fast store.
//
// Warming uses the fast layer's `put`, which stores a blob under a given
// CID as-is, without deriving the keyed hash. The CID is whatever the slow
// layer served the blob under, so the fast layer is trusted rather than
// validated.
//
// The fast layer is duck-typed: it must expose
//   get(io, cid, buf) !u32
//   exists(io, cids) !bool
//   put(io, cid, data) !void
// and, when used through a delete-supporting view,
//   delete(io, cids) !void
pub fn Cached(comptime Slow: type, comptime Fast: type) type {
    return struct {
        slow: Slow,
        fast: Fast,
        lock: std.Io.Mutex = .init,

        const Self = @This();

        pub fn init(slow: Slow, fast: Fast) Self {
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
            // Warm the fast layer only when the read was complete. A get whose
            // buffer filled up may have read just a prefix of the blob: caching
            // that prefix under the blob's CID would then serve short reads to
            // every later caller (a full-buffer read silently truncated). The
            // one caller that reads prefixes is the compiler loading a prog's
            // data prefix (mycelium AnyProg.sync), and a truncated warm turned
            // its subsequent full read into a bogus CID (error.CIDChanged).
            if (n > 0 and n < buf.len) {
                try self.fast.put(io, cid, buf[0..@intCast(n)]);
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

        pub fn post(self: *Self, io: std.Io, key: stores.CID, data: []const u8) anyerror!stores.CID {
            if (comptime Slow == stores.RO) @compileError("read-only cache cannot post");
            return self.slow.post(io, key, data);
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

        fn postImpl(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const u8) anyerror!stores.CID {
            const self: *Self = @ptrCast(@alignCast(ptr));
            return self.post(io, key, data);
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
                .hashFn = stores.hash,
                .existsFn = existsImpl,
            };
        }

        pub fn wo(self: *Self) stores.WO {
            if (comptime Slow == stores.RO) @compileError("read-only cache cannot write");
            return .{
                .ptr = self,
                .postFn = postImpl,
                .hashFn = stores.hash,
                .existsFn = existsImpl,
            };
        }

        pub fn rw(self: *Self) stores.RW {
            if (comptime Slow == stores.RO) @compileError("read-only cache cannot write");
            return .{
                .ptr = self,
                .getFn = getImpl,
                .postFn = postImpl,
                .hashFn = stores.hash,
                .existsFn = existsImpl,
            };
        }

        pub fn rwd(self: *Self) stores.RWD {
            if (comptime Slow == stores.RO) @compileError("read-only cache cannot write");
            return .{
                .ptr = self,
                .getFn = getImpl,
                .postFn = postImpl,
                .hashFn = stores.hash,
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

    var cached = stores.Cached(stores.RW, *stores.Mem).init(slow.rw(), &fast);

    const cid = try cached.post(std.testing.io, 0, "hello");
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

    var cached = stores.Cached(stores.RW, *stores.Mem).init(slow.rw(), &fast);

    const cid = try slow.rw().post(std.testing.io, 0, "hello");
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

    const cid = try slow.rw().post(std.testing.io, 0, "data");
    var cached = stores.Cached(stores.RO, *stores.Mem).init(slow.ro(), &fast);

    var cids = [_]stores.CID{cid};
    try std.testing.expect(try fast.rwd().exists(std.testing.io, &cids) == false);
    var buf: [16]u8 = undefined;
    const n = try cached.ro().get(std.testing.io, cid, &buf);
    try std.testing.expectEqual(@as(u32, 4), n);
    try std.testing.expect(try fast.rwd().exists(std.testing.io, &cids));
}

test "fast put stores a blob at an arbitrary CID without hash validation" {
    const alloc = std.testing.allocator;
    var fast = stores.Mem.init(alloc);
    defer fast.deinit();

    // put trusts the caller's CID: the blob lands there even though it does
    // not match the keyed hash of its contents.
    try fast.put(std.testing.io, 0xDEAD, "hello");
    var cids = [_]stores.CID{0xDEAD};
    try std.testing.expect(try fast.exists(std.testing.io, &cids));

    var buf: [8]u8 = undefined;
    const n = try fast.get(std.testing.io, 0xDEAD, &buf);
    try std.testing.expectEqual(@as(u32, 5), n);
    try std.testing.expectEqualStrings("hello", buf[0..n]);
}

test "a partial read does not warm the fast layer with a truncated blob" {
    const alloc = std.testing.allocator;
    var slow = stores.Mem.init(alloc);
    defer slow.deinit();
    var fast = stores.Mem.init(alloc);
    defer fast.deinit();

    var cached = stores.Cached(stores.RW, *stores.Mem).init(slow.rw(), &fast);
    const cid = try cached.post(std.testing.io, 0, "0123456789");

    // A read whose buffer fills up may have seen only the blob's prefix; the
    // fast layer must not cache that prefix under the full CID, or every later
    // full-buffer read of the blob would be silently truncated.
    var small: [4]u8 = undefined;
    try std.testing.expectEqual(@as(u32, 4), try cached.get(std.testing.io, cid, &small));
    try std.testing.expectEqualStrings("0123", small[0..]);
    var cids = [_]stores.CID{cid};
    try std.testing.expect(!try fast.exists(std.testing.io, &cids));

    var full: [16]u8 = undefined;
    const n = try cached.get(std.testing.io, cid, &full);
    try std.testing.expectEqual(@as(u32, 10), n);
    try std.testing.expectEqualStrings("0123456789", full[0..n]);
    // The complete read warms it, so a later partial read is served the same
    // prefix (this time a true prefix of the cached blob).
    try std.testing.expect(try fast.exists(std.testing.io, &cids));
    try std.testing.expectEqual(@as(u32, 4), try cached.get(std.testing.io, cid, &small));
}
