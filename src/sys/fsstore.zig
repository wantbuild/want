const std = @import("std");
const stores = @import("stores");
const hasher = @import("hasher");

pub const FSStore = struct {
    dir: std.Io.Dir,
    hasher: ?*hasher.Hasher,

    pub fn init(dir: std.Io.Dir) FSStore {
        return .{ .dir = dir, .hasher = null };
    }

    pub fn initHasher(dir: std.Io.Dir, hasher_: *hasher.Hasher) FSStore {
        return .{ .dir = dir, .hasher = hasher_ };
    }

    pub fn rw(self: *FSStore) stores.RW {
        return stores.RW{
            .ptr = self,
            .getFn = get,
            .postFn = post,
            .hashFn = hash,
            .existsFn = exists,
        };
    }

    fn fileName(cid: stores.CID) [32]u8 {
        const truncated: u128 = @truncate(cid);
        var buf: [33]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "{x:0>32}", .{truncated}) catch unreachable;
        var out: [32]u8 = undefined;
        @memcpy(&out, name);
        return out;
    }

    fn get(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        const self: *FSStore = @ptrCast(@alignCast(ptr));
        // A zero-length request (e.g. an empty descriptor blob like Bit's)
        // cannot read anyway; readStreaming asserts on an empty read buffer.
        if (buf.len == 0) return 0;
        const name = fileName(cid);
        const file = self.dir.openFile(io, name[0..], .{}) catch |err| {
            if (err == error.FileNotFound) return error.NotFound;
            return err;
        };
        defer file.close(io);
        const n = try file.readStreaming(io, &.{buf});
        return @intCast(n);
    }

    fn post(ptr: *anyopaque, io: std.Io, data: []const u8) anyerror!stores.CID {
        const self: *FSStore = @ptrCast(@alignCast(ptr));
        const cid = if (self.hasher) |h| blk: {
            var f = h.hash(io, data);
            break :blk f.await(io);
        } else stores.hash(data);
        const name = fileName(cid);
        self.dir.writeFile(io, .{ .sub_path = name[0..], .data = data }) catch |err| {
            if (err == error.PathAlreadyExists) return cid;
            return err;
        };
        return cid;
    }

    fn exists(ptr: *anyopaque, io: std.Io, cids: []stores.CID) anyerror!bool {
        const self: *FSStore = @ptrCast(@alignCast(ptr));
        for (cids) |cid| {
            const name = fileName(cid);
            _ = self.dir.statFile(io, name[0..], .{}) catch |err| {
                if (err == error.FileNotFound) return false;
                return err;
            };
        }
        return true;
    }

    fn hash(data: []const u8) stores.CID {
        return stores.hash(data);
    }
};
