const std = @import("std");
const stores = @import("stores.zig");

const CID = stores.CID;
const RO = stores.RO;
const RW = stores.RW;
const WO = stores.WO;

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
        if (self.a.get(io, cid, buf)) |n| return n else |err| switch (err) {
            error.BlobNotFound => {},
            else => return err,
        }
        return self.b.get(io, cid, buf);
    }

    pub fn exists(ptr: *anyopaque, io: std.Io, cids: []const CID, dst: *stores.BitSet) anyerror!void {
        const self: *OverlayRO = @ptrCast(@alignCast(ptr));
        for (cids, 0..) |cid, i| {
            const one = [_]CID{cid};
            if (try self.a.existsAll(io, &one)) {
                dst.setValue(i, true);
            } else {
                dst.setValue(i, try self.b.existsAll(io, &one));
            }
        }
    }
};

/// OverlayRW is a writable store split over two stores: posts go to `a`, while
/// reads (get/exists) consult `a` first and fall back to `b`. It is the
/// writable counterpart to OverlayRO, used where writes must be captured
/// locally (a VM's scratch store) but values already visible through the
/// fallback need not be copied before they can be read back through the same
/// view. In particular, syncing a value into this store is a no-op for every
/// blob `b` already holds, so a host result need only be copied when the
/// fallback genuinely cannot see it.
pub const OverlayRW = struct {
    a: RW,
    b: RO,

    pub fn ro(self: *OverlayRW) RO {
        return .{
            .ptr = self,
            .getFn = get,
            .hashFn = self.a.hashFn,
            .existsFn = exists,
        };
    }

    pub fn wo(self: *OverlayRW) WO {
        return .{
            .ptr = self,
            .postFn = post,
            .hashFn = self.a.hashFn,
            .existsFn = exists,
        };
    }

    pub fn rw(self: *OverlayRW) RW {
        return .{
            .ptr = self,
            .getFn = get,
            .postFn = post,
            .hashFn = self.a.hashFn,
            .existsFn = exists,
        };
    }

    pub fn get(ptr: *anyopaque, io: std.Io, cid: CID, buf: []u8) anyerror!u32 {
        const self: *OverlayRW = @ptrCast(@alignCast(ptr));
        if (self.a.get(io, cid, buf)) |n| return n else |err| switch (err) {
            error.BlobNotFound => {},
            else => return err,
        }
        return self.b.get(io, cid, buf);
    }

    pub fn post(ptr: *anyopaque, io: std.Io, key: CID, data: []const []const u8) anyerror!CID {
        const self: *OverlayRW = @ptrCast(@alignCast(ptr));
        return self.a.postv(io, key, data);
    }

    pub fn exists(ptr: *anyopaque, io: std.Io, cids: []const CID, dst: *stores.BitSet) anyerror!void {
        const self: *OverlayRW = @ptrCast(@alignCast(ptr));
        for (cids, 0..) |cid, i| {
            const one = [_]CID{cid};
            if (try self.a.existsAll(io, &one)) {
                dst.setValue(i, true);
            } else {
                dst.setValue(i, try self.b.existsAll(io, &one));
            }
        }
    }
};

/// OverlayROWO is a writable store that reads from src and posts to dst. It is the
/// VM's store for a top-level apply: the program and its inputs come from src,
/// and every blob minted while running (descriptors, runtime refs) lands in
/// dst, including the result's blobs.
pub const OverlayROWO = struct {
    src: stores.RO,
    dst: stores.WO,

    pub fn rw(self: *OverlayROWO) stores.RW {
        return .{
            .ptr = self,
            .getFn = get,
            .postFn = post,
            .hashFn = stores.hash,
            .existsFn = exists,
        };
    }

    fn get(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        const self: *OverlayROWO = @ptrCast(@alignCast(ptr));
        return self.src.get(io, cid, buf);
    }

    fn post(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const []const u8) anyerror!stores.CID {
        const self: *OverlayROWO = @ptrCast(@alignCast(ptr));
        return self.dst.postv(io, key, data);
    }

    fn exists(ptr: *anyopaque, io: std.Io, cids: []const stores.CID, dst: *stores.BitSet) anyerror!void {
        const self: *OverlayROWO = @ptrCast(@alignCast(ptr));
        for (cids, 0..) |cid, i| {
            const one = [_]stores.CID{cid};
            dst.setValue(i, try self.src.existsAll(io, &one));
        }
    }
};
