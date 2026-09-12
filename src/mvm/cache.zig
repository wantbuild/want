const std = @import("std");
const stores = @import("stores");
const BytecodeProg = @import("bytecode.zig").BytecodeProg;

pub const TranslationCache = struct {
    map: std.AutoHashMap(stores.CID, BytecodeProg),
    mem: stores.Mem,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) TranslationCache {
        return .{
            .map = std.AutoHashMap(stores.CID, BytecodeProg).init(allocator),
            .mem = stores.Mem.init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *TranslationCache) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            var prog = entry.value_ptr.*;
            prog.deinit();
        }
        self.map.deinit();
        self.mem.deinit();
    }

    pub fn get(self: *TranslationCache, cid: stores.CID) ?*BytecodeProg {
        return self.map.getPtr(cid);
    }

    pub fn put(self: *TranslationCache, cid: stores.CID, prog: BytecodeProg) !void {
        try self.map.put(cid, prog);
    }
};
