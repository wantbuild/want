const std = @import("std");

// CID is a content identifier.
pub const CID = u256;

pub const MAX_BLOB_SIZE = 1 << 22;

/// BlobNotFound is the error a store's `get` returns when the blob is
/// absent. Multi-store views (unionRO, OverlayRO) fall through to the next
/// store on this error only; any other error is surfaced to the caller.
pub const BlobNotFound = error.BlobNotFound;

pub fn hash(salt: CID, data: []const u8) CID {
    @setEvalBranchQuota(1_000_000);
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(data, &digest, .{ .key = @bitCast(salt) });
    return @bitCast(digest);
}

/// hashv hashes the concatenation of `data` with a streaming Blake3, so the
/// parts never need to be flattened.
pub fn hashv(salt: CID, data: []const []const u8) CID {
    @setEvalBranchQuota(1_000_000);
    var h = std.crypto.hash.Blake3.init(.{ .key = @bitCast(salt) });
    for (data) |part| h.update(part);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return @bitCast(digest);
}

/// join allocates and returns the concatenation of `data`.
pub fn join(a: std.mem.Allocator, data: []const []const u8) ![]u8 {
    var total: usize = 0;
    for (data) |part| total += part.len;
    const buf = try a.alloc(u8, total);
    errdefer a.free(buf);
    var off: usize = 0;
    for (data) |part| {
        @memcpy(buf[off..][0..part.len], part);
        off += part.len;
    }
    return buf;
}

pub const HashFn = *const fn (salt: CID, data: []const u8) CID;
pub const GetFn = *const fn (ptr: *anyopaque, io: std.Io, cid: CID, buf: []u8) anyerror!u32;
pub const ExistsFn = *const fn (ptr: *anyopaque, io: std.Io, cids: []const CID) anyerror!bool;
pub const PostFn = *const fn (ptr: *anyopaque, io: std.Io, key: CID, data: []const []const u8) anyerror!CID;
pub const DeleteFn = *const fn (ptr: *anyopaque, io: std.Io, cids: []const CID) anyerror!void;

pub const RO = struct {
    ptr: *anyopaque,
    getFn: GetFn,
    hashFn: HashFn,
    existsFn: ExistsFn,

    /// get returns the blob's bytes into `buf`. On success it returns the
    /// blob's length, which is at most `buf.len`; a blob larger than `buf`
    /// is error.ShortBuffer rather than a silent truncation. Implementations
    /// must return BlobNotFound when the blob is absent (see
    /// stores.BlobNotFound).
    pub fn get(self: RO, io: std.Io, cid: CID, buf: []u8) !u32 {
        return self.getFn(self.ptr, io, cid, buf);
    }

    pub fn hash(self: RO, key: CID, data: []const u8) CID {
        return self.hashFn(key, data);
    }

    pub fn exists(self: RO, io: std.Io, cids: []const CID) !bool {
        return self.existsFn(self.ptr, io, cids);
    }
};

pub const RW = struct {
    ptr: *anyopaque,
    getFn: GetFn,
    postFn: PostFn,
    hashFn: HashFn,
    existsFn: ExistsFn,

    pub fn post(self: RW, io: std.Io, key: CID, data: []const u8) !CID {
        return self.postFn(self.ptr, io, key, &.{data});
    }

    pub fn postv(self: RW, io: std.Io, key: CID, data: []const []const u8) !CID {
        return self.postFn(self.ptr, io, key, data);
    }

    pub fn get(self: RW, io: std.Io, cid: CID, buf: []u8) !u32 {
        return self.getFn(self.ptr, io, cid, buf);
    }

    pub fn hash(self: RO, key: CID, data: []const u8) CID {
        return self.hashFn(key, data);
    }

    pub fn exists(self: RW, io: std.Io, cids: []const CID) !bool {
        return self.existsFn(self.ptr, io, cids);
    }

    pub fn ro(self: RW) RO {
        return RO{
            .ptr = self.ptr,
            .getFn = self.getFn,
            .hashFn = self.hashFn,
            .existsFn = self.existsFn,
        };
    }

    pub fn wo(self: RW) WO {
        return WO{
            .ptr = self.ptr,
            .postFn = self.postFn,
            .hashFn = self.hashFn,
            .existsFn = self.existsFn,
        };
    }
};

pub const WO = struct {
    ptr: *anyopaque,
    postFn: PostFn,
    hashFn: HashFn,
    existsFn: ExistsFn,

    pub fn post(self: WO, io: std.Io, key: CID, data: []const u8) !CID {
        return self.postFn(self.ptr, io, key, &.{data});
    }

    /// postv posts `data` (which may be split across several slices) without
    /// flattening it; the implementation hashes the parts incrementally.
    pub fn postv(self: WO, io: std.Io, key: CID, data: []const []const u8) !CID {
        return self.postFn(self.ptr, io, key, data);
    }

    pub fn hash(self: WO, key: CID, data: []const u8) CID {
        return self.hashFn(key, data);
    }

    pub fn exists(self: WO, io: std.Io, cids: []const CID) anyerror!bool {
        return self.existsFn(self.ptr, io, cids);
    }

    pub fn existsUnit(self: WO, io: std.Io, cid: CID) anyerror!bool {
        const cids = [_]CID{cid};
        return self.existsFn(self.ptr, io, &cids);
    }
};

// Value returns a type for representing a Value stored in a store.
pub fn Value(comptime T: type) type {
    return struct {
        root: T,
        store: RO,
    };
}

// RWD is RW with delete support.
pub const RWD = struct {
    ptr: *anyopaque,
    getFn: GetFn,
    postFn: PostFn,
    hashFn: HashFn,
    existsFn: ExistsFn,
    deleteFn: DeleteFn,

    pub fn get(self: RWD, io: std.Io, cid: CID, buf: []u8) !u32 {
        return self.getFn(self.ptr, io, cid, buf);
    }

    pub fn post(self: RWD, io: std.Io, key: CID, data: []const u8) !CID {
        return self.postFn(self.ptr, io, key, &.{data});
    }

    pub fn postv(self: RWD, io: std.Io, key: CID, data: []const []const u8) !CID {
        return self.postFn(self.ptr, io, key, data);
    }

    pub fn hash(self: RO, key: CID, data: []const u8) CID {
        return self.hashFn(key, data);
    }

    pub fn exists(self: RWD, io: std.Io, cids: []const CID) !bool {
        return self.existsFn(self.ptr, io, cids);
    }

    pub fn delete(self: RWD, io: std.Io, cids: []const CID) !void {
        return self.deleteFn(self.ptr, io, cids);
    }

    pub fn ro(self: RWD) RO {
        return RO{
            .ptr = self.ptr,
            .getFn = self.getFn,
            .hashFn = self.hashFn,
            .existsFn = self.existsFn,
        };
    }

    pub fn wo(self: RWD) WO {
        return WO{
            .ptr = self.ptr,
            .postFn = self.postFn,
            .hashFn = self.hashFn,
            .existsFn = self.existsFn,
        };
    }
};

// copy copies a single blob from ro to wo.
// copy uses a for scratch memory during the call
pub fn copy(io: std.Io, a: std.mem.Allocator, src: RO, dst: WO, cid: CID, key: CID) anyerror!void {
    var cids = [_]CID{cid};
    if (!try dst.exists(io, &cids)) {
        // Heap-allocated so recursive sync descents do not stack-overflow on
        // MAX_BLOB_SIZE frames.
        const buf = try a.alloc(u8, MAX_BLOB_SIZE);
        defer a.free(buf);
        const n = try src.get(io, cid, buf);
        const cid2 = try dst.post(io, key, buf[0..n]);
        if (cid != cid2) {
            return error.CIDChanged;
        }
    }
}

pub const Mem = @import("mem.zig").Mem;
pub const Cached = @import("cached.zig").Cached;

// Null is a stateless, comptime-usable write-only store. `post` only computes
// the content hash (discarding the data) and `exists` always reports the blob
// as present, so it can be used at comptime to derive CIDs without storage.
pub const Null = struct {
    pub fn wo() WO {
        return .{
            .ptr = undefined,
            .postFn = post,
            .hashFn = hash,
            .existsFn = exists,
        };
    }

    fn post(ptr: *anyopaque, io: std.Io, key: CID, data: []const []const u8) anyerror!CID {
        _ = ptr;
        _ = io;
        return hashv(key, data);
    }

    fn exists(ptr: *anyopaque, io: std.Io, cids: []const CID) anyerror!bool {
        _ = ptr;
        _ = io;
        _ = cids;
        return true;
    }
};

pub fn unionRO(chain: *const []const RO) RO {
    const Union = struct {
        fn exists(self: *anyopaque, io: std.Io, cids: []const CID) !bool {
            const ros: *const []const RO = @ptrCast(@alignCast(self));
            for (ros.*) |ro| {
                const yes = try ro.exists(io, cids);
                if (yes) return true;
            }
            return false;
        }

        fn get(self: *anyopaque, io: std.Io, cid: CID, buf: []u8) !u32 {
            const ros: *const []const RO = @ptrCast(@alignCast(self));
            for (ros.*) |ro| {
                // if the blob is missing, continue to the next store;
                // otherwise surface the error.
                return ro.get(io, cid, buf) catch |err| switch (err) {
                    error.BlobNotFound => continue,
                    else => return err,
                };
            }
            return error.BlobNotFound;
        }
    };

    return .{
        .ptr = @constCast(@as(*const anyopaque, @ptrCast(chain))),
        .getFn = Union.get,
        .existsFn = Union.exists,
        .hashFn = hash,
    };
}

const overlay = @import("overlay.zig");
pub const OverlayRO = overlay.OverlayRO;
pub const OverlayRW = overlay.OverlayRW;
pub const OverlayROWO = overlay.OverlayROWO;

test {
    std.testing.refAllDecls(@This());
    _ = @import("mem.zig");
    _ = @import("cached.zig");
}

test "Null wo is comptime-usable: post computes hash, exists is always true" {
    const wo = Null.wo();

    const expected = comptime hash(0, "hello");
    const got = try wo.post(std.testing.io, 0, "hello");
    try std.testing.expectEqual(expected, got);

    const cid = try wo.post(std.testing.io, 0, "world");
    var cids = [_]CID{ cid, 0, std.math.maxInt(CID) };
    try std.testing.expect(try wo.exists(std.testing.io, &cids));

    try std.testing.expectEqual(expected, wo.hash(0, "hello"));

    const ct = comptime blk: {
        const n = Null.wo();
        const c = try n.post(std.testing.io, 0, "hello");
        var cs = [_]CID{ c, 0 };
        break :blk .{ c, try n.exists(std.testing.io, &cs) };
    };
    try std.testing.expectEqual(expected, ct[0]);
    try std.testing.expect(ct[1]);
}

// Test stubs whose get always fails with a specific error.
const MissStore = struct {
    fn get(_: *anyopaque, _: std.Io, _: CID, _: []u8) anyerror!u32 {
        return error.BlobNotFound;
    }
    fn exists(_: *anyopaque, _: std.Io, _: []const CID) anyerror!bool {
        return false;
    }
    fn ro() RO {
        return .{ .ptr = undefined, .getFn = get, .hashFn = hash, .existsFn = exists };
    }
};

const BoomStore = struct {
    fn get(_: *anyopaque, _: std.Io, _: CID, _: []u8) anyerror!u32 {
        return error.Boom;
    }
    fn exists(_: *anyopaque, _: std.Io, _: []const CID) anyerror!bool {
        return false;
    }
    fn ro() RO {
        return .{ .ptr = undefined, .getFn = get, .hashFn = hash, .existsFn = exists };
    }
};

test "get returns BlobNotFound for an absent blob" {
    var mem = Mem.init(std.testing.allocator);
    defer mem.deinit();
    var buf: [8]u8 = undefined;
    try std.testing.expectError(BlobNotFound, mem.ro().get(std.testing.io, 0xDEAD, &buf));
}

test "multi-store views fall through on BlobNotFound and surface other errors" {
    const io = std.testing.io;
    var mem = Mem.init(std.testing.allocator);
    defer mem.deinit();
    const cid = try mem.rw().post(io, 0, "hello");
    var buf: [8]u8 = undefined;

    // A miss in the first store falls through to the second.
    const miss_chain = [_]RO{ MissStore.ro(), mem.ro() };
    const union_miss = unionRO(&miss_chain[0..]);
    const n = try union_miss.get(io, cid, &buf);
    try std.testing.expectEqualStrings("hello", buf[0..n]);

    // Any other error surfaces immediately.
    const boom_chain = [_]RO{ BoomStore.ro(), mem.ro() };
    const union_boom = unionRO(&boom_chain[0..]);
    try std.testing.expectError(error.Boom, union_boom.get(io, cid, &buf));

    var overlay_miss = OverlayRO{ .a = MissStore.ro(), .b = mem.ro() };
    const n2 = try overlay_miss.ro().get(io, cid, &buf);
    try std.testing.expectEqualStrings("hello", buf[0..n2]);

    var overlay_boom = OverlayRO{ .a = BoomStore.ro(), .b = mem.ro() };
    try std.testing.expectError(error.Boom, overlay_boom.ro().get(io, cid, &buf));
}

test "OverlayRW writes to a, reads fall through to b" {
    const io = std.testing.io;
    var a = Mem.init(std.testing.allocator);
    defer a.deinit();
    var b = Mem.init(std.testing.allocator);
    defer b.deinit();

    // A blob that lives only in the fallback: exists is satisfied by b and
    // get reads it through.
    const in_b = try b.rw().post(io, 0, "fallback");
    var ov = OverlayRW{ .a = a.rw(), .b = b.ro() };
    var cids = [_]CID{in_b};
    try std.testing.expect(try ov.rw().exists(io, &cids));
    try std.testing.expect(!try a.ro().exists(io, &cids));
    var buf: [16]u8 = undefined;
    const n = try ov.ro().get(io, in_b, &buf);
    try std.testing.expectEqualStrings("fallback", buf[0..n]);

    // Posts land in a, not b.
    const posted = try ov.rw().post(io, 0, "local");
    var pcids = [_]CID{posted};
    try std.testing.expect(try a.ro().exists(io, &pcids));
    try std.testing.expect(!try b.ro().exists(io, &pcids));

    // A miss in both stores is still BlobNotFound.
    try std.testing.expectError(BlobNotFound, ov.ro().get(io, 0xDEAD, &buf));
}
