const std = @import("std");
const stores = @import("stores");
const BytecodeProg = @import("bytecode.zig").BytecodeProg;

/// CacheKey identifies one compiled program: the program blob plus the
/// declared input descriptor (compilation bakes INPUT node types from it;
/// a lazy compile has no input and uses 0).
pub const CacheKey = struct {
    prog: stores.CID,
    in: stores.CID,
};

pub const TranslationCache = struct {
    map: std.AutoHashMap(CacheKey, *BytecodeProg),
    mem: stores.Mem,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) TranslationCache {
        return .{
            .map = std.AutoHashMap(CacheKey, *BytecodeProg).init(allocator),
            .mem = stores.Mem.init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *TranslationCache) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            const prog = entry.value_ptr.*;
            prog.deinit();
            self.allocator.destroy(prog);
        }
        self.map.deinit();
        self.mem.deinit();
    }

    pub fn get(self: *TranslationCache, key: CacheKey) ?*BytecodeProg {
        return self.map.get(key);
    }

    // put stores a heap-allocated copy of the program so that pointers
    // returned by get stay valid across map growth: rehashing an AutoHashMap
    // relocates its buckets, and frames hold *const BytecodeProg pointers that
    // must outlive any subsequent put.
    pub fn put(self: *TranslationCache, key: CacheKey, prog: BytecodeProg) !*BytecodeProg {
        const ptr = try self.allocator.create(BytecodeProg);
        ptr.* = prog;
        try self.map.put(key, ptr);
        return ptr;
    }
};
