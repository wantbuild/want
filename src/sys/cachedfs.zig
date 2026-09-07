const std = @import("std");
const stores = @import("stores");
const hasher = @import("hasher");
const FSStore = @import("fsstore.zig").FSStore;

// CachedFS composes an on-disk FSStore with an in-memory read cache. Reads
// are served from the cache and warmed on miss; writes go straight to the
// FSStore.
//
// CachedFS must be heap-allocated (or otherwise reach a stable address)
// before link() is called, since the cached views point into the struct.
pub const CachedFS = struct {
    fsstore: FSStore,
    cache: stores.Mem,
    cached: stores.CachedRW,

    pub fn init(allocator: std.mem.Allocator, dir: std.Io.Dir) CachedFS {
        return .{
            .fsstore = FSStore.init(dir),
            .cache = stores.Mem.init(allocator),
            .cached = undefined,
        };
    }

    pub fn initHasher(allocator: std.mem.Allocator, dir: std.Io.Dir, hasher_: *hasher.Hasher) CachedFS {
        return .{
            .fsstore = FSStore.initHasher(dir, hasher_),
            .cache = stores.Mem.init(allocator),
            .cached = undefined,
        };
    }

    // link wires the cached views at the struct's final address. It must
    // only be called once the CachedFS no longer moves in memory.
    pub fn link(self: *CachedFS) void {
        self.cached = stores.CachedRW.init(self.fsstore.rw(), self.cache.rwd());
    }

    pub fn deinit(self: *CachedFS, io: std.Io) void {
        self.cache.deinit();
        self.fsstore.dir.close(io);
    }

    pub fn rw(self: *CachedFS) stores.RW {
        return self.cached.rw();
    }
};