const std = @import("std");
const hasher = @import("hasher");

// CID is a content identifier.
pub const CID = u256;

pub const MAX_BLOB_SIZE = 1 << 22;

pub fn hash(data: []const u8) CID {
    @setEvalBranchQuota(1_000_000);
    const salt: [32]u8 = @splat(0);
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(data, &digest, .{ .key = salt });
    return @bitCast(digest);
}

pub const HashFn = *const fn (data: []const u8) CID;
pub const GetFn = *const fn (ptr: *anyopaque, io: std.Io, cid: CID, buf: []u8) anyerror!u32;
pub const ExistsFn = *const fn (ptr: *anyopaque, io: std.Io, cids: []CID) anyerror!bool;
pub const PostFn = *const fn (ptr: *anyopaque, io: std.Io, buf: []const u8) anyerror!CID;
pub const DeleteFn = *const fn (ptr: *anyopaque, io: std.Io, cids: []const CID) anyerror!void;

pub const RO = struct {
    ptr: *anyopaque,
    getFn: GetFn,
    hashFn: HashFn,
    existsFn: ExistsFn,

    pub fn get(self: RO, io: std.Io, cid: CID, buf: []u8) !u32 {
        return self.getFn(self.ptr, io, cid, buf);
    }

    pub fn hash(self: RO, data: []const u8) CID {
        return self.hashFn(data);
    }

    pub fn exists(self: RO, io: std.Io, cids: []CID) !bool {
        return self.existsFn(self.ptr, io, cids);
    }
};

pub const RW = struct {
    ptr: *anyopaque,
    getFn: GetFn,
    postFn: PostFn,
    hashFn: HashFn,
    existsFn: ExistsFn,

    pub fn post(self: RW, io: std.Io, data: []const u8) !CID {
        return self.postFn(self.ptr, io, data);
    }

    pub fn get(self: RW, io: std.Io, cid: CID, buf: []u8) !u32 {
        return self.getFn(self.ptr, io, cid, buf);
    }

    pub fn hash(self: RW, data: []const u8) CID {
        return self.hashFn(data);
    }

    pub fn exists(self: RW, io: std.Io, cids: []CID) !bool {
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

    pub fn post(self: WO, io: std.Io, data: []const u8) !CID {
        return self.postFn(self.ptr, io, data);
    }

    pub fn hash(self: WO, data: []const u8) CID {
        return self.hashFn(data);
    }

    pub fn exists(self: WO, io: std.Io, cids: []CID) anyerror!bool {
        return self.existsFn(self.ptr, io, cids);
    }
};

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

    pub fn post(self: RWD, io: std.Io, data: []const u8) !CID {
        return self.postFn(self.ptr, io, data);
    }

    pub fn hash(self: RWD, data: []const u8) CID {
        return self.hashFn(data);
    }

    pub fn exists(self: RWD, io: std.Io, cids: []CID) !bool {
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
pub fn copy(io: std.Io, ro: RO, wo: WO, cid: CID) anyerror!void {
    var cids = [_]CID{cid};
    if (!try wo.exists(io, &cids)) {
        var buf: [MAX_BLOB_SIZE]u8 = undefined;
        const n = try ro.get(io, cid, &buf);
        _ = try wo.post(io, buf[0..n]);
    }
}

pub const Mem = @import("mem.zig").Mem;
pub const CachedRO = @import("cached.zig").CachedRO;
pub const CachedRW = @import("cached.zig").CachedRW;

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

    fn post(ptr: *anyopaque, io: std.Io, data: []const u8) anyerror!CID {
        _ = ptr;
        _ = io;
        return hash(data);
    }

    fn exists(ptr: *anyopaque, io: std.Io, cids: []CID) anyerror!bool {
        _ = ptr;
        _ = io;
        _ = cids;
        return true;
    }
};

/// OverlayRO is a read-only store that tries `a` first and falls back to `b`,
/// letting the mvm interact handler read value blobs from the VM's writable
/// store and their type descriptors from the shared system store as one view.
pub const OverlayRO = struct {
    a: RO,
    b: RO,

    pub fn ro(self: *OverlayRO) RO {
        return .{
            .ptr = self,
            .getFn = get,
            .hashFn = self.a.hashFn,
            .existsFn = exists,
        };
    }

    pub fn get(ptr: *anyopaque, io: std.Io, cid: CID, buf: []u8) anyerror!u32 {
        const self: *OverlayRO = @ptrCast(@alignCast(ptr));
        if (self.a.get(io, cid, buf)) |n| return n else |_| {}
        return self.b.get(io, cid, buf);
    }

    pub fn exists(ptr: *anyopaque, io: std.Io, cids: []CID) anyerror!bool {
        const self: *OverlayRO = @ptrCast(@alignCast(ptr));
        if (try self.a.exists(io, cids)) return true;
        return self.b.exists(io, cids);
    }
};

test {
    std.testing.refAllDecls(@This());
    _ = @import("mem.zig");
    _ = @import("cached.zig");
}

test "Null wo is comptime-usable: post computes hash, exists is always true" {
    const wo = Null.wo();

    const expected = comptime hash("hello");
    const got = try wo.post(std.testing.io, "hello");
    try std.testing.expectEqual(expected, got);

    const cid = try wo.post(std.testing.io, "world");
    var cids = [_]CID{ cid, 0, std.math.maxInt(CID) };
    try std.testing.expect(try wo.exists(std.testing.io, &cids));

    try std.testing.expectEqual(expected, wo.hash("hello"));

    const ct = comptime blk: {
        const n = Null.wo();
        const c = try n.post(std.testing.io, "hello");
        var cs = [_]CID{ c, 0 };
        break :blk .{ c, try n.exists(std.testing.io, &cs) };
    };
    try std.testing.expectEqual(expected, ct[0]);
    try std.testing.expect(ct[1]);
}
