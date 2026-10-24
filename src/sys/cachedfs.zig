const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");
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
    cached: stores.Cached(stores.RW, *stores.Mem),
    /// mycelium is the system's trusted Mycelium context. It wraps the read
    /// -through `cached` store with a shared post cache, so a blob posted
    /// repeatedly by any job (descriptors, task values, FS bytes) is hashed
    /// once. `rw()` below hands out the cached views; `mycelium()` exposes the
    /// context itself for `pull`/`push`/`postT`. link() binds it once the
    /// struct is at its final address.
    mctx: myc.Ctx,

    pub fn init(allocator: std.mem.Allocator, dir: std.Io.Dir) CachedFS {
        return .{
            .fsstore = FSStore.init(allocator, dir),
            .cache = stores.Mem.init(allocator),
            .cached = undefined,
            .mctx = myc.Ctx.init(.{ .ro = undefined }, allocator),
        };
    }

    // link wires the cached views at the struct's final address. It must
    // only be called once the CachedFS no longer moves in memory.
    pub fn link(self: *CachedFS) void {
        self.cached = stores.Cached(stores.RW, *stores.Mem).init(self.fsstore.rw(), &self.cache);
        self.mctx.bind(.{ .rw = self.cached.rw() });
    }

    pub fn deinit(self: *CachedFS, io: std.Io) void {
        self.mctx.deinit();
        self.cache.deinit();
        self.fsstore.deinit(io);
    }

    /// rw returns the system's store with the shared post cache in front of
    /// it, so every poster that goes through the system shares the cache.
    pub fn rw(self: *CachedFS) stores.RW {
        return self.mctx.rw();
    }

    /// mycelium returns the trusted context itself, for callers that need
    /// `pull`/`push`/`postT` rather than a raw store view.
    pub fn mycelium(self: *CachedFS) *myc.Ctx {
        return &self.mctx;
    }
};
