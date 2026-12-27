const std = @import("std");
const builtin = @import("builtin");
const stores = @import("stores");
const wantfs = @import("wantfs.zig");

// The persistent importer cache needs LMDB, which is only available on hosted
// targets: wasm builds pull in wantfs for its pure filesystem paths and cannot
// link the LMDB C library. On wasm the import is never analyzed, so the C
// sources are not compiled.
const lmdb = if (builtin.cpu.arch == .wasm32 or builtin.cpu.arch == .wasm64)
    struct {}
else
    @import("lmdb");

const Extent = wantfs.Extent;
const Segment = wantfs.Segment;
const Writer = wantfs.Writer;
const Iter = wantfs.Iter;

// importPath opens the regular file or directory at the absolute path `p` on
// the host filesystem and imports it into the store, returning a Segment
// referencing it. A file yields a flat single-file Segment; a directory yields
// the whole subtree.
//
// Allocation is split in two. Every temporary allocation the import makes —
// the scratch extent cache, the directory walk, the wire-encoding buffers —
// comes from an arena created here over the caller's allocator `a`, and the
// arena is cleared when the call returns. The returned Segment's paths,
// however, are cloned into `a` (the arena is about to die), so the caller owns
// them and frees them with `Segment.deinit(a)`. The store retains the blobs
// the Segment references; the arena and cache retain nothing.
pub fn importPath(io: std.Io, a: std.mem.Allocator, dst: stores.WO, p: wantfs.Path) !Segment {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();

    // The Importer is rooted at a directory and imports by relative path, so
    // split the absolute path into its containing directory and final name.
    const dir_path = std.fs.path.dirname(p) orelse "/";
    const base = std.fs.path.basename(p);
    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var imp = try Importer.init(tmp, io, null, dst, dir, null);
    // The returned Segment's paths must outlive the arena, so take ownership
    // through the caller's allocator, not the import's scratch arena.
    return imp.importPath(io, a, base);
}

// importStream imports a single regular file into the store and returns
// a Segment referencing it, reading from `reader`. The first entry is an Info
// entry with an empty path. The stream is read in chunks of at most
// MAX_BLOB_SIZE bytes, each posted as an extent, until end of stream. This
// avoids materializing the whole file in memory or writing it out to disk
// before it is imported.
pub fn importStream(alloc: std.mem.Allocator, io: std.Io, dst: stores.WO, reader: *std.Io.Reader) !Segment {
    var w = try Writer.init(alloc, dst);
    defer w.deinit();

    // Info entry for the file path.
    try w.startFile(io, "", 0o100644);

    // Read the stream and post as one or more extents.
    var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
    while (true) {
        const n = try reader.readSliceShort(&buf);
        if (n == 0) break;
        try w.appendData(io, buf[0..n]);
    }
    return (try w.flush(io)).clone(alloc);
}

// validateMaterializePath checks that a stored path is a safe relative path:
// no leading slash, no NUL, no empty components except a single trailing slash,
// and no "." or ".." components. Every materialized path is interpreted relative
// to the caller's directory; it must never be able to address anything else.
fn validateMaterializePath(path: []const u8) !void {
    if (path.len == 0) return error.InvalidPath;
    if (path[0] == '/') return error.InvalidPath;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= path.len) : (i += 1) {
        const at_end = i == path.len;
        if (!at_end and path[i] != '/') {
            if (path[i] == 0) return error.InvalidPath;
            continue;
        }
        const comp = path[start..i];
        if (comp.len == 0) {
            // A single trailing slash is allowed for directory entries.
            if (at_end and i > 0 and path[i - 1] == '/') return;
            return error.InvalidPath;
        }
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return error.InvalidPath;
        start = i + 1;
    }
}

const MaterializeParent = struct {
    dir: std.Io.Dir,
    owned: bool,
    name: []const u8,

    fn close(self: MaterializeParent, io: std.Io) void {
        if (self.owned) self.dir.close(io);
    }
};

// openMaterializeParent walks the parent components of `path` relative to
// `root`, creating missing directories and refusing to traverse symlinks. The
// returned handle is rooted at the parent directory and `name` is the final
// basename within it.
fn openMaterializeParent(io: std.Io, root: std.Io.Dir, path: []const u8) !MaterializeParent {
    const trimmed = if (std.mem.endsWith(u8, path, "/")) path[0 .. path.len - 1] else path;
    const parent_path = std.fs.path.dirname(trimmed) orelse "";
    const name = std.fs.path.basename(trimmed);
    if (name.len == 0) return error.InvalidPath;

    var cur = root;
    var owned = false;
    errdefer if (owned) cur.close(io);
    var it = std.mem.splitScalar(u8, parent_path, '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        const next = cur.openDir(io, comp, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                cur.createDir(io, comp, .default_dir) catch |cerr| switch (cerr) {
                    error.PathAlreadyExists => {},
                    else => return cerr,
                };
                break :blk try cur.openDir(io, comp, .{ .follow_symlinks = false });
            },
            else => return err,
        };
        if (owned) cur.close(io);
        cur = next;
        owned = true;
    }
    return .{ .dir = cur, .owned = owned, .name = name };
}

// materialize reconstructs the filesystem tree described by `seg` into the
// host directory `dir`. Directories, regular files, and symlinks are created
// with the modes recorded in their Info entries; other special file types are
// skipped. A symlink is represented as a regular file whose contents are the
// link-target path and whose mode has the symlink type bits set (0o120000).
// Every entry path is validated as relative to `dir`; paths that would escape
// it or traverse through a symlink are rejected.
pub fn materialize(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, seg: Segment, dir: std.Io.Dir) !void {
    var it = try Iter.init(io, alloc, ro, seg, .{});
    defer it.deinit();

    var cur_file: ?std.Io.File = null;
    defer if (cur_file) |*f| f.close(io);
    var cur_end_at: u64 = 0;

    var cur_link_path: ?[]const u8 = null;
    defer if (cur_link_path) |p| alloc.free(p);
    var cur_link_target: std.ArrayList(u8) = .empty;
    defer cur_link_target.deinit(alloc);
    var last_symlink_path: ?[]u8 = null;
    defer if (last_symlink_path) |p| alloc.free(p);

    // Directory modes are applied only after the whole tree is written. A
    // directory recorded read-only (e.g. 0555 or 0000, common in distro
    // images) cannot receive its children if the mode is set early, so every
    // directory is created traversable (0755) and its exact recorded mode is
    // restored at the end, children before parents.
    var dir_modes: std.ArrayList(DirMode) = .empty;
    defer {
        for (dir_modes.items) |dm| alloc.free(dm.path);
        dir_modes.deinit(alloc);
    }

    while (try it.next(io)) |entry| {
        switch (entry.value) {
            .info => |info| {
                if (cur_file) |*f| {
                    f.close(io);
                    cur_file = null;
                }
                if (cur_link_path) |p| {
                    const parent = try openMaterializeParent(io, dir, p);
                    defer parent.close(io);
                    try parent.dir.symLink(io, cur_link_target.items, parent.name, .{});
                    if (last_symlink_path) |old| alloc.free(old);
                    last_symlink_path = @constCast(p);
                    cur_link_path = null;
                    cur_link_target.clearRetainingCapacity();
                }
                const path = entry.key.path;
                if (path.len == 0) continue; // the root itself is implicit.
                try validateMaterializePath(path);
                if (last_symlink_path) |sym| {
                    if (std.mem.eql(u8, path, sym) or
                        (std.mem.startsWith(u8, path, sym) and path.len > sym.len and path[sym.len] == '/'))
                    {
                        return error.MaterializeThroughSymlink;
                    }
                }
                // Directories are explicit dir entries (0o040000) or
                // tar-style entries whose name ends in '/' (an archive may
                // carry permission-only modes without file-type bits).
                const type_bits = info.mode & 0o170000;
                if (type_bits == 0o040000 or (type_bits == 0 and std.mem.endsWith(u8, path, "/"))) {
                    const parent = try openMaterializeParent(io, dir, path);
                    defer parent.close(io);
                    parent.dir.createDir(io, parent.name, .default_dir) catch |err| switch (err) {
                        error.PathAlreadyExists => {
                            const st = try parent.dir.statFile(io, parent.name, .{ .follow_symlinks = false });
                            if (st.kind != .directory) return error.NotDir;
                        },
                        else => return err,
                    };
                    // Keep the directory traversable while its children are
                    // created; the exact recorded mode is applied afterwards.
                    // Setting it now also makes the materialization independent
                    // of the process umask.
                    try parent.dir.setFilePermissions(io, parent.name, .fromMode(0o755), .{ .follow_symlinks = false });
                    try dir_modes.append(alloc, .{
                        .path = try alloc.dupe(u8, path),
                        .mode = info.mode & 0o7777,
                    });
                    continue;
                }
                if (type_bits == 0o120000) {
                    cur_link_path = try alloc.dupe(u8, path);
                    cur_end_at = 0;
                    continue;
                }
                // Everything else is a regular file. Modes from tar archives
                // carry only permission bits, and an archive may omit dir
                // entries entirely, so parents are created on demand.
                const parent = try openMaterializeParent(io, dir, path);
                defer parent.close(io);
                cur_file = try parent.dir.createFile(io, parent.name, .{
                    .permissions = .fromMode(info.mode & 0o7777),
                    .resolve_beneath = true,
                });
                // open(2) masks the creation mode with the process umask; set
                // the exact recorded mode so a cached materialization is
                // independent of which process created it.
                try cur_file.?.setPermissions(io, .fromMode(info.mode & 0o7777));
                cur_end_at = 0;
            },
            .extent => |ext| {
                if (entry.key.end_at != cur_end_at + ext.len) return error.InvalidExtentEndAt;
                var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
                const got = try ro.get(io, ext.ref, buf[0..ext.len]);
                if (got != ext.len) return error.InvalidLoadSize;
                if (cur_file) |*f| {
                    try f.writeStreamingAll(io, buf[0..got]);
                } else if (cur_link_path != null) {
                    try cur_link_target.appendSlice(alloc, buf[0..got]);
                } else {
                    return error.MaterializeExtentWithoutFile;
                }
                cur_end_at = entry.key.end_at;
            },
        }
    }
    if (cur_link_path) |p| {
        const parent = try openMaterializeParent(io, dir, p);
        defer parent.close(io);
        try parent.dir.symLink(io, cur_link_target.items, parent.name, .{});
        if (last_symlink_path) |old| alloc.free(old);
        last_symlink_path = @constCast(p);
        cur_link_path = null;
    }

    // Entries are emitted in strictly increasing path order, so a directory
    // precedes all of its descendants; applying the recorded modes in reverse
    // restores children before their parents, keeping every path reachable
    // until it has been chmodded.
    var i = dir_modes.items.len;
    while (i > 0) {
        i -= 1;
        const dm = dir_modes.items[i];
        try dir.setFilePermissions(io, dm.path, .fromMode(dm.mode), .{ .follow_symlinks = false });
    }
}

// DirMode is a directory path whose recorded mode is applied once the whole
// materialization is written.
const DirMode = struct {
    path: []const u8,
    mode: std.posix.mode_t,
};

// PathEntry is a host path collected by a walk, with the stat metadata the
// Importer needs to validate its cache.
const PathEntry = struct {
    path: []const u8,
    kind: std.Io.File.Kind,
    mode: std.posix.mode_t,
    size: u64,
    mtime_ns: i96,
};

fn lessPathEntry(_: void, a: PathEntry, b: PathEntry) bool {
    return compareEntryPaths(a, b) == .lt;
}

/// compareEntryPaths is wantfs.comparePaths over the stored form of two
/// collected entries: the path is taken as-is for files and with the trailing
/// slash it is stored with for directories. The sort must match the stored
/// paths exactly, not the raw walk paths, or the Writer rejects the order.
fn compareEntryPaths(a: PathEntry, b: PathEntry) std.math.Order {
    const a_len = a.path.len + @as(usize, @intFromBool(a.kind == .directory));
    const b_len = b.path.len + @as(usize, @intFromBool(b.kind == .directory));
    const n = @min(a_len, b_len);
    for (0..n) |i| {
        const ac = if (i < a.path.len) a.path[i] else '/';
        const bc = if (i < b.path.len) b.path[i] else '/';
        if (ac != bc) return if (ac < bc) .lt else .gt;
    }
    return std.math.order(a_len, b_len);
}

/// pathEntry builds a PathEntry for the already-stat'd entry at root-relative
/// `path`. The path is duplicated into `alloc`.
fn pathEntry(alloc: std.mem.Allocator, path: []const u8, st: std.Io.File.Stat) !PathEntry {
    return .{
        .path = try alloc.dupe(u8, path),
        .kind = st.kind,
        .mode = st.permissions.toMode(),
        .size = st.size,
        .mtime_ns = st.mtime.nanoseconds,
    };
}

/// freeEntries frees a []wantfs.Entry produced by Importer.importEntries:
/// every info entry owns its path; extent entries share their file's path.
pub fn freeEntries(alloc: std.mem.Allocator, entries: []wantfs.Entry) void {
    for (entries) |e| switch (e.value) {
        .info => alloc.free(e.key.path),
        .extent => {},
    };
    if (entries.len > 0) alloc.free(entries);
}

fn collectPathEntries(
    io: std.Io,
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    prefix: []const u8,
    out: *std.ArrayList(PathEntry),
    filter: ?Importer.Filter,
) !void {
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(alloc);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const name = try alloc.dupe(u8, entry.name);
        errdefer alloc.free(name);
        try names.append(alloc, name);
    }

    for (names.items) |name| {
        defer alloc.free(name);
        const path = try std.fs.path.join(alloc, &.{ prefix, name });
        errdefer alloc.free(path);

        const st = try dir.statFile(io, name, .{ .follow_symlinks = false });
        // Ignore matching paths before descending: an excluded directory's
        // whole subtree is skipped, so ignored files are never opened or read.
        if (filter) |f| {
            if (f.ignores(path, st.kind == .directory)) continue;
        }
        switch (st.kind) {
            .directory => {
                try out.append(alloc, .{ .path = path, .kind = st.kind, .mode = st.permissions.toMode(), .size = st.size, .mtime_ns = st.mtime.nanoseconds });
                var sub_dir = try dir.openDir(io, name, .{ .iterate = true });
                defer sub_dir.close(io);
                try collectPathEntries(io, alloc, sub_dir, path, out, filter);
            },
            .file, .sym_link => {
                try out.append(alloc, .{ .path = path, .kind = st.kind, .mode = st.permissions.toMode(), .size = st.size, .mtime_ns = st.mtime.nanoseconds });
            },
            else => {},
        }
    }
}

// Importer imports host files, directories, and paths into a store as
// wantfs.Segments, caching per-path extents in a caller-owned managed map.
//
// Allocation follows the caller's split: import methods take a `tmp` (arena)
// allocator which owns every temporary allocation of a single import call —
// the walk, staging lists, wire-encoding buffers — and is cleared by the
// caller when the call returns. Memory that outlives the call lives elsewhere
// by design: the Segment's entry and extent blobs are posted to `wo`
// (store-owned, content-addressed), and the cache entries handed out by
// fileExtents are owned by the cache (extents from the page allocator, keys
// from the cache's allocator), so callers copy nothing and free nothing.
//
// The cache maps a host path to the extents of its contents as previously
// imported into `wo`. A cached entry is reused when the file's size and mtime
// still match, so re-importing an unchanged tree skips the read, hash, and
// post of every file. The cache is only as valid as `wo`: the caller must
// keep the store (and its blobs) alive for as long as the cache, and clear it
// when the store goes away. Cached extent slices are owned by the cache;
// slices handed out are borrowed and valid until the entry is replaced or the
// cache is cleared.
//
// importDir's per-file work (open, read, hash, post) runs in parallel via
// io.async batches; the walk and the final emission into the Writer stay
// serial because the wire format requires strictly increasing path order.
// Posting is funneled through a mutex because a store's post is not
// guaranteed thread-safe (e.g. the Mem store's hash map).
pub const Importer = struct {
    /// Filter is an optional path predicate consulted during a walk. It is a
    /// closure: `ctx` is borrowed (not owned) and must outlive the Importer.
    /// `func` receives a root-relative path and whether the entry is a
    /// directory, and returns true when the path should be skipped.
    pub const Filter = struct {
        ctx: ?*anyopaque = null,
        func: ?*const fn (ctx: ?*anyopaque, path: []const u8, is_dir: bool) bool = null,

        pub fn ignores(self: Filter, path: []const u8, is_dir: bool) bool {
            return (self.func orelse return false)(self.ctx, path, is_dir);
        }
    };

    /// Cache is the persistent importer cache, backed by a named LMDB
    /// database (a second table in the runtime LMDB environment, separate from
    /// the executor cache's main table). It maps the absolute host path of a
    /// file to the extents of its contents as previously imported into a
    /// store. Construct one over the runtime environment and hand it to
    /// `init`; the environment is owned by the caller and must outlive the
    /// cache. Only file extents are cached, never directory entries.
    pub const Cache = struct {
        env: lmdb.Environment,
        dbi: lmdb.Database.DBI,
        /// lock serializes writes: LMDB permits only one writer at a time.
        lock: std.Io.Mutex = .init,

        /// database is the name of the named LMDB table holding importer
        /// entries. Opening it requires the environment to allow databases.
        pub const database = "importer";

        /// header_len is the fixed size of a cached value's header: the file
        /// size (u64), mtime (i128), and extent count (u32).
        const header_len = @sizeOf(u64) + @sizeOf(i128) + @sizeOf(u32);

        /// extent_len is the serialized size of one extent: its content id
        /// (u256) followed by its byte length (u32).
        const extent_len = @sizeOf(u256) + @sizeOf(u32);

        /// init opens (creating if necessary) the importer's named database in
        /// `env`. The handle is committed into the shared environment so later
        /// transactions can reuse it directly.
        pub fn init(env: lmdb.Environment) !Cache {
            const txn = try lmdb.Transaction.init(env, .{ .mode = .ReadWrite });
            var dbi: lmdb.Database.DBI = undefined;
            {
                errdefer txn.abort();
                const db = try txn.database(database, .{ .create = true });
                dbi = db.dbi;
            }
            // A failed commit already aborted the txn; aborting again would
            // end the shared write txn twice, freeing it while the
            // environment still points at it.
            try txn.commit();
            return .{ .env = env, .dbi = dbi };
        }

        /// deinit releases the cache. The LMDB environment is caller-owned and
        /// is not closed here.
        pub fn deinit(self: *Cache) void {
            _ = self;
        }

        /// lookup returns the extents cached under `key` when the recorded
        /// size and mtime still match, copying them into `alloc`. It returns
        /// null on a miss or a stale entry.
        pub fn lookup(self: *Cache, alloc: std.mem.Allocator, key: []const u8, size: u64, mtime_ns: i96) !?[]const Extent {
            const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
            defer txn.abort();
            const db = lmdb.Database{ .txn = txn, .dbi = self.dbi };
            const raw = (try db.get(key)) orelse return null;
            return try decode(alloc, raw, size, mtime_ns);
        }

        /// put records `extents` under `key` for a file of `size` bytes with
        /// the given `mtime_ns`. Writes are serialized because LMDB allows only
        /// one write transaction at a time.
        pub fn put(self: *Cache, alloc: std.mem.Allocator, io: std.Io, key: []const u8, size: u64, mtime_ns: i96, extents: []const Extent) !void {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);

            const total = header_len + extents.len * extent_len;
            const buf = try alloc.alloc(u8, total);
            defer alloc.free(buf);
            const value = encode(buf, size, mtime_ns, extents);

            const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadWrite });
            {
                errdefer txn.abort();
                const db = lmdb.Database{ .txn = txn, .dbi = self.dbi };
                try db.set(key, value);
            }
            // A failed commit already aborted the txn; aborting again would
            // end the shared write txn twice, freeing it while the
            // environment still points at it.
            try txn.commit();
        }

        /// decode validates `raw` and, when its size and mtime match, copies
        /// its extents into `alloc`.
        fn decode(alloc: std.mem.Allocator, raw: []const u8, size: u64, mtime_ns: i96) !?[]const Extent {
            if (raw.len < header_len) return error.InvalidImportCacheValue;
            const got_size = std.mem.readInt(u64, raw[0..@sizeOf(u64)], .little);
            const mtime_off = @sizeOf(u64);
            const got_mtime = std.mem.readInt(i128, raw[mtime_off..][0..@sizeOf(i128)], .little);
            const count_off = @sizeOf(u64) + @sizeOf(i128);
            const count = std.mem.readInt(u32, raw[count_off..][0..@sizeOf(u32)], .little);

            const expected = header_len + @as(usize, count) * extent_len;
            if (raw.len != expected) return error.InvalidImportCacheValue;
            if (got_size != size or got_mtime != @as(i128, mtime_ns)) return null;

            const exts = try alloc.alloc(Extent, count);
            var off: usize = header_len;
            for (exts) |*ext| {
                const cid: u256 = @bitCast(raw[off..][0..@sizeOf(u256)].*);
                const len = std.mem.readInt(u32, raw[off + @sizeOf(u256) ..][0..@sizeOf(u32)], .little);
                ext.* = .{ .ref = cid, .len = len };
                off += extent_len;
            }
            return exts;
        }

        /// encode writes the header and extents of an entry into `buf`, which
        /// must be at least `header_len + extents.len * extent_len` long, and
        /// returns the used slice.
        fn encode(buf: []u8, size: u64, mtime_ns: i96, extents: []const Extent) []const u8 {
            std.debug.assert(buf.len >= header_len + extents.len * extent_len);
            std.mem.writeInt(u64, buf[0..@sizeOf(u64)], size, .little);
            const mtime_off = @sizeOf(u64);
            std.mem.writeInt(i128, buf[mtime_off..][0..@sizeOf(i128)], @intCast(mtime_ns), .little);
            const count_off = @sizeOf(u64) + @sizeOf(i128);
            std.mem.writeInt(u32, buf[count_off..][0..@sizeOf(u32)], @intCast(extents.len), .little);

            var off: usize = header_len;
            for (extents) |ext| {
                const cid: [@sizeOf(u256)]u8 = @bitCast(ext.ref);
                @memcpy(buf[off..][0..@sizeOf(u256)], &cid);
                std.mem.writeInt(u32, buf[off + @sizeOf(u256) ..][0..@sizeOf(u32)], ext.len, .little);
                off += extent_len;
            }
            return buf[0 .. header_len + extents.len * extent_len];
        }
    };

    /// cache is the persistent per-file extent cache, or null for a one-shot
    /// import that has no environment to persist into.
    cache: ?*Cache,
    /// alloc backs the importer's transient buffers (extent lists and cache
    /// values). It must outlive the importer and its scans.
    alloc: std.mem.Allocator,
    wo: stores.WO,
    /// dir is the import root: import methods take paths relative to it.
    dir: std.Io.Dir,
    /// filter skips matched paths during walks. It is borrowed, not owned.
    filter: ?Filter,
    /// root is the absolute path of `dir`, captured by `init`. Cache keys are
    /// `root` joined with a root-relative path, so two importers rooted at
    /// different directories never collide in the shared cache.
    root: [std.fs.max_path_bytes]u8 = undefined,
    root_len: usize = 0,
    // post_lock serializes posts to `wo`; cache_lock guards import outcomes.
    post_lock: std.Io.Mutex = .init,
    cache_lock: std.Io.Mutex = .init,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, cache: ?*Cache, wo: stores.WO, dir: std.Io.Dir, filter: ?Filter) !Importer {
        var self = Importer{ .alloc = alloc, .cache = cache, .wo = wo, .dir = dir, .filter = filter };
        self.root_len = try std.Io.Dir.realPath(dir, io, &self.root);
        return self;
    }

    /// ignores reports whether `path` is filtered out, consulting `filter`.
    pub fn ignores(self: *const Importer, path: []const u8, is_dir: bool) bool {
        return if (self.filter) |f| f.ignores(path, is_dir) else false;
    }

    /// rootPath returns the absolute path of the importer's root directory.
    fn rootPath(self: *const Importer) []const u8 {
        return self.root[0..self.root_len];
    }

    /// cacheKey joins the importer's absolute root with a root-relative path
    /// into an allocation owned by `alloc`; this is the key written to the
    /// persistent cache.
    fn cacheKey(self: *const Importer, alloc: std.mem.Allocator, rel: []const u8) ![]u8 {
        return std.fs.path.join(alloc, &.{ self.rootPath(), rel });
    }

    /// importPath imports the regular file or directory at `rel`, relative to
    /// the Importer's root `dir`, returning a Segment. A file yields a flat
    /// single-file Segment; a directory yields its subtree rooted at "".
    /// The returned Segment's paths are allocated from `a`; the caller owns it
    /// and frees it with `Segment.deinit(a)`. Entry and extent blobs are posted
    /// to `wo` (the store owns those).
    pub fn importPath(self: *Importer, io: std.Io, a: std.mem.Allocator, rel: []const u8) !Segment {
        var f = try self.dir.openFile(io, rel, .{ .allow_directory = true });
        defer f.close(io);
        const stat = try f.stat(io);
        switch (stat.kind) {
            .file => return self.importFile(io, a, f),
            .directory => {
                var d = try self.dir.openDir(io, rel, .{ .iterate = true });
                defer d.close(io);
                return self.importTreeSegment(io, a, d);
            },
            else => return error.UnsupportedFileType,
        }
    }

    /// importFile imports a single open regular file into the store and
    /// returns a flat Segment referencing it. The first entry is an Info entry
    /// with an empty path. The contents are split into extents of at most
    /// MAX_BLOB_SIZE bytes each. importFile has no path to cache under, so it
    /// always reads. `alloc` backs the writer's staging and the returned
    /// Segment's paths; the caller owns the Segment and frees it with
    /// `Segment.deinit(alloc)`.
    fn importFile(self: *Importer, io: std.Io, alloc: std.mem.Allocator, f: std.Io.File) !Segment {
        const stat = try f.stat(io);
        const exts = try self.fileExtents(io, f);
        defer self.alloc.free(exts);

        var w = try Writer.init(alloc, self.wo);
        defer w.deinit();

        // Info entry for the file path.
        try w.startFile(io, "", stat.permissions.toMode());

        var end_at: u64 = 0;
        for (exts) |ext| {
            end_at += ext.len;
            try w.push(io, .{
                .key = .{ .path = "", .end_at = end_at },
                .value = .{ .extent = ext },
            });
        }
        return (try w.flush(io)).clone(alloc);
    }

    /// importDir imports the Importer's whole root subtree into the store,
    /// skipping paths matched by the filter. The returned Segment's paths are
    /// allocated from `alloc`; the caller owns it and frees it with
    /// `Segment.deinit(alloc)`.
    pub fn importDir(self: *Importer, io: std.Io, alloc: std.mem.Allocator) !Segment {
        const entries = try self.importEntries(io, alloc, "");
        defer freeEntries(alloc, entries);
        var w = try Writer.init(alloc, self.wo);
        defer w.deinit();
        for (entries) |e| try w.push(io, e);
        return (try w.flush(io)).clone(alloc);
    }

    /// importEntries walks the subtree at `rel` (relative to the root `dir`)
    /// and returns its entries — an info entry per directory and per file,
    /// followed by each file's extents — keyed by full root-relative path
    /// (directories with their trailing slash; see wantfs.comparePaths), in
    /// strictly increasing order. A file yields one info entry plus its
    /// extents; a directory yields its own info entry plus its descendants.
    /// Paths matched by the filter are skipped and not descended into, so an
    /// excluded directory's files are never opened or read. The returned paths
    /// are allocated from `alloc`; free the result with freeEntries.
    pub fn importEntries(self: *Importer, io: std.Io, alloc: std.mem.Allocator, rel: []const u8) ![]wantfs.Entry {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const tmp = arena.allocator();

        var collected = std.ArrayList(PathEntry).empty;
        if (rel.len == 0) {
            try collectPathEntries(io, tmp, self.dir, "", &collected, self.filter);
        } else {
            const st = self.dir.statFile(io, rel, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return alloc.alloc(wantfs.Entry, 0),
                else => return err,
            };
            switch (st.kind) {
                .directory => {
                    try collected.append(tmp, try pathEntry(tmp, rel, st));
                    var d = try self.dir.openDir(io, rel, .{ .iterate = true });
                    defer d.close(io);
                    try collectPathEntries(io, tmp, d, rel, &collected, self.filter);
                },
                .file, .sym_link => try collected.append(tmp, try pathEntry(tmp, rel, st)),
                else => return alloc.alloc(wantfs.Entry, 0),
            }
        }

        std.mem.sort(PathEntry, collected.items, {}, lessPathEntry);
        var scan = Scan{ .alloc = self.alloc };
        defer scan.deinit();
        try self.importFiles(io, tmp, self.dir, collected.items, &scan);
        return self.buildEntries(alloc, collected.items, &scan);
    }

    /// importTreeSegment walks an already-open root `dir` (whose entries are
    /// stored relative to it) and encodes them into a Segment. Used by
    /// importPath for the directory case; it does not apply a filter because
    /// its paths are relative to `dir`, not to the Importer's root.
    fn importTreeSegment(self: *Importer, io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) !Segment {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const tmp = arena.allocator();

        var collected = std.ArrayList(PathEntry).empty;
        try collectPathEntries(io, tmp, dir, "", &collected, null);
        std.mem.sort(PathEntry, collected.items, {}, lessPathEntry);
        var scan = Scan{ .alloc = self.alloc };
        defer scan.deinit();
        try self.importFiles(io, tmp, dir, collected.items, &scan);

        const entries = try self.buildEntries(tmp, collected.items, &scan);
        var w = try Writer.init(alloc, self.wo);
        defer w.deinit();
        for (entries) |e| try w.push(io, e);
        return (try w.flush(io)).clone(alloc);
    }

    /// importFiles imports the contents of every file/symlink in `collected`
    /// into the store, concurrently and in bounded batches. `dir` is the root
    /// the entries' paths are relative to. Entries already present in the
    /// persistent cache (same size and mtime) are loaded instead of read.
    /// Results land in `scan`, from which buildEntries reads them back.
    fn importFiles(self: *Importer, io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, collected: []const PathEntry, scan: *Scan) !void {
        var first_err: ?anyerror = null;
        var batch: usize = 0;
        var group: std.Io.Group = .init;
        for (collected) |e| {
            switch (e.kind) {
                .file, .sym_link => {
                    var cache_key: ?[]const u8 = null;
                    if (self.cache) |c| {
                        cache_key = try self.cacheKey(alloc, e.path);
                        // The scan frees every extent with the importer's
                        // allocator, so a cache hit must allocate there too.
                        if (try c.lookup(self.alloc, cache_key.?, e.size, e.mtime_ns)) |exts| {
                            // A GC may have swept the cached extents' blobs
                            // since the entry was written (the worktree import
                            // cache is not a store root). A stale entry is a
                            // miss: free it and re-read the file below, which
                            // reposts the blobs under the same key.
                            if (try extentsPosted(self.wo, io, exts)) {
                                try scan.put(io, e.path, exts);
                                continue;
                            }
                            self.alloc.free(exts);
                        }
                    }
                    group.async(io, importPathTask, .{ImportCtx{
                        .imp = self,
                        .io = io,
                        .dir = dir,
                        .open_path = e.path,
                        .cache_key = cache_key,
                        .size = e.size,
                        .mtime_ns = e.mtime_ns,
                        .mode = e.mode,
                        .is_link = e.kind == .sym_link,
                        .scan = scan,
                        .first_err = &first_err,
                    }});
                    batch += 1;
                    if (batch == max_in_flight_files) {
                        try group.await(io);
                        group = .init;
                        batch = 0;
                        if (first_err) |err| return err;
                    }
                },
                else => {},
            }
        }
        try group.await(io);
        if (first_err) |err| return err;
    }

    /// extentsPosted reports whether every extent's blob is still present in
    /// `dst`. It guards the import cache against a store GC: a cached entry
    /// whose blobs were swept must not be handed out as if it were live.
    fn extentsPosted(dst: stores.WO, io: std.Io, exts: []const Extent) !bool {
        for (exts) |ext| {
            if (!try dst.existsUnit(io, ext.ref)) return false;
        }
        return true;
    }

    /// buildEntries converts the imported `collected` entries into
    /// `wantfs.Entry` values (info entries and extent entries) with paths
    /// duplicated into `alloc`. File extents come from `scan`, which holds the
    /// result of every file in this scan (freshly read or loaded from the
    /// persistent cache). Directory entries carry no extents, are never
    /// cached, and are stored with a trailing slash (see wantfs.comparePaths)
    /// so a directory's entry sorts immediately before its children.
    fn buildEntries(self: *Importer, alloc: std.mem.Allocator, collected: []const PathEntry, scan: *Scan) ![]wantfs.Entry {
        _ = self;
        var count: usize = 0;
        for (collected) |e| switch (e.kind) {
            .directory => count += 1,
            .file, .sym_link => count += 1 + (scan.get(e.path) orelse return error.ImportFailed).len,
            else => {},
        };

        const out = try alloc.alloc(wantfs.Entry, count);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |e| switch (e.value) {
                .info => alloc.free(e.key.path),
                .extent => {},
            };
            alloc.free(out);
        }

        for (collected) |e| switch (e.kind) {
            .directory => {
                out[n] = .{
                    .key = .{ .path = try std.fmt.allocPrint(alloc, "{s}/", .{e.path}), .end_at = 0 },
                    .value = .{ .info = .{ .mode = 0o040000 | (e.mode & 0o7777) } },
                };
                n += 1;
            },
            .file, .sym_link => {
                const exts = scan.get(e.path) orelse return error.ImportFailed;
                const type_bits: u32 = if (e.kind == .sym_link) 0o120000 else 0o100000;
                const path = try alloc.dupe(u8, e.path);
                out[n] = .{
                    .key = .{ .path = path, .end_at = 0 },
                    .value = .{ .info = .{ .mode = type_bits | (e.mode & 0o7777) } },
                };
                n += 1;
                var end_at: u64 = 0;
                for (exts) |ext| {
                    end_at += ext.len;
                    out[n] = .{
                        .key = .{ .path = path, .end_at = end_at },
                        .value = .{ .extent = ext },
                    };
                    n += 1;
                }
            },
            else => {},
        };
        return out;
    }

    /// fileExtents returns the extents of the contents of the open file `f`,
    /// reading and posting them. The returned slice is page-allocated; the
    /// caller owns it and frees it with the importer allocator.
    pub fn fileExtents(self: *Importer, io: std.Io, f: std.Io.File) ![]const Extent {
        const st = try f.stat(io);
        return self.readAndPost(io, f, st.size);
    }

    /// max_in_flight_files bounds how many file imports run concurrently per
    /// batch, capping the peak memory used by the tasks' read buffers.
    const max_in_flight_files = 32;

    /// post serializes posts to the wrapped store: parallel import tasks all
    /// post into the same store, whose post (e.g. the Mem store's hash map)
    /// is not thread-safe.
    fn post(self: *Importer, io: std.Io, data: []const u8) !stores.CID {
        self.post_lock.lockUncancelable(io);
        defer self.post_lock.unlock(io);
        return wantfs.postBytes(io, self.wo, data);
    }

    /// readAndPost reads the open file `f` (expected to hold `total_size`
    /// bytes) and posts its contents to the store as extents, in chunks of at
    /// most MAX_BLOB_SIZE bytes. The returned slice is allocated from the importer allocator.
    fn readAndPost(self: *Importer, io: std.Io, f: std.Io.File, total_size: u64) ![]const Extent {
        const alloc = self.alloc;
        var extents: std.ArrayList(Extent) = .empty;
        errdefer extents.deinit(alloc);

        // Size the chunk buffer to the file (bounded by MAX_BLOB_SIZE) so
        // parallel tasks do not each pin a full 4 MiB for small files.
        const chunk_len: usize = @intCast(@min(total_size, stores.MAX_BLOB_SIZE));
        if (chunk_len == 0) return try extents.toOwnedSlice(alloc);
        // The importer's scratch arena never reclaims, so a per-file read
        // buffer would accumulate over a whole image. Use a reclaiming
        // allocator (thread-safe) for it.
        const buf = try std.heap.page_allocator.alloc(u8, chunk_len);
        defer std.heap.page_allocator.free(buf);

        var offset: u64 = 0;
        while (true) {
            const n = try f.readPositionalAll(io, buf, offset);
            if (n == 0) break;
            const cid = try self.post(io, buf[0..n]);
            try extents.append(alloc, .{ .ref = cid, .len = @intCast(n) });
            offset += n;
        }
        return try extents.toOwnedSlice(alloc);
    }
};

/// Scan holds the extents of every file imported during a single scan, keyed
/// by root-relative path. Keys are borrowed from the walk (which outlives the
/// scan) and extents are page-allocated and freed by `deinit`. It is the
/// scan's working set: an entry comes either from the persistent cache or from
/// a fresh read and post, and buildEntries reads both back through it.
const Scan = struct {
    alloc: std.mem.Allocator,
    extents: std.StringHashMapUnmanaged([]const Extent) = .{},
    lock: std.Io.Mutex = .init,

    fn put(self: *Scan, io: std.Io, key: []const u8, exts: []const Extent) !void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const gop = try self.extents.getOrPut(self.alloc, key);
        if (gop.found_existing) self.alloc.free(gop.value_ptr.*);
        gop.value_ptr.* = exts;
    }

    fn get(self: *const Scan, key: []const u8) ?[]const Extent {
        return self.extents.get(key);
    }

    fn deinit(self: *Scan) void {
        var it = self.extents.valueIterator();
        while (it.next()) |v| self.alloc.free(v.*);
        self.extents.deinit(self.alloc);
    }
};

/// ImportCtx carries everything a per-file import task needs. The task itself
/// returns void (Group.async discards results), so outcomes are recorded
/// under the Importer's cache lock: the extents into the scan, the first
/// failure into `first_err`.
const ImportCtx = struct {
    imp: *Importer,
    io: std.Io,
    dir: std.Io.Dir,
    /// open_path is the path opened relative to `dir` (the import root) and is
    /// also the scan's lookup key.
    open_path: []const u8,
    /// cache_key is the absolute path the result is persisted under, or null
    /// when the importer has no persistent cache.
    cache_key: ?[]const u8,
    size: u64,
    mtime_ns: i96,
    /// mode is the file's recorded mode from the walk. It is used to restore
    /// the on-disk mode if the import has to temporarily widen permissions to
    /// read a file the owner cannot read (e.g. mode 0000 `/etc/gshadow` in an
    /// unpacked image).
    mode: std.posix.mode_t,
    is_link: bool,
    scan: *Scan,
    first_err: *?anyerror,
};

/// importPathTask imports one file (or symlink) and records the outcome.
fn importPathTask(ctx: ImportCtx) void {
    if (importPathData(ctx)) |_| {} else |err| {
        ctx.imp.cache_lock.lockUncancelable(ctx.io);
        defer ctx.imp.cache_lock.unlock(ctx.io);
        if (ctx.first_err.* == null) ctx.first_err.* = err;
    }
}

/// importPathData reads one file (or link target), posts its contents to the
/// Importer's store, adds the extents to the scan, and persists them in the
/// cache under `cache_key`.
fn importPathData(ctx: ImportCtx) !void {
    var exts: []const Extent = undefined;
    if (ctx.is_link) {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = try ctx.dir.readLink(ctx.io, ctx.open_path, &buf);
        const cid = try ctx.imp.post(ctx.io, buf[0..n]);
        const one = try ctx.imp.alloc.alloc(Extent, 1);
        one[0] = .{ .ref = cid, .len = @intCast(n) };
        exts = one;
    } else {
        var f = try openFileForImport(ctx);
        defer f.close(ctx.io);
        exts = try ctx.imp.readAndPost(ctx.io, f, ctx.size);
    }

    // The scan takes ownership; on failure free the extents ourselves.
    ctx.scan.put(ctx.io, ctx.open_path, exts) catch |err| {
        ctx.imp.alloc.free(exts);
        return err;
    };
    if (ctx.cache_key) |key| {
        if (ctx.imp.cache) |c| try c.put(ctx.imp.alloc, ctx.io, key, ctx.size, ctx.mtime_ns, exts);
    }
}

/// openFileForImport opens the import target for reading. A file the owner
/// cannot read (e.g. mode 0000 `/etc/gshadow` extracted from an image) is
/// opened by temporarily granting owner-read, then the recorded mode is
/// restored on the inode. The contents are still read through the already-open
/// handle, and the mode the caller records comes from the walk, not from here.
fn openFileForImport(ctx: ImportCtx) !std.Io.File {
    return ctx.dir.openFile(ctx.io, ctx.open_path, .{}) catch |err| switch (err) {
        error.AccessDenied => {
            const widened = ctx.mode | 0o400;
            if (widened == ctx.mode) return err;
            try ctx.dir.setFilePermissions(ctx.io, ctx.open_path, .fromMode(widened), .{});
            const f = ctx.dir.openFile(ctx.io, ctx.open_path, .{}) catch |open_err| {
                // Best-effort restore before surfacing the open failure.
                ctx.dir.setFilePermissions(ctx.io, ctx.open_path, .fromMode(ctx.mode), .{}) catch {};
                return open_err;
            };
            ctx.dir.setFilePermissions(ctx.io, ctx.open_path, .fromMode(ctx.mode), .{}) catch {};
            return f;
        },
        else => return err,
    };
}
