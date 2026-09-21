const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs.zig");

const Entry = wantfs.Entry;
const Extent = wantfs.Extent;
const Root = wantfs.Root;
const Writer = wantfs.Writer;
const Iter = wantfs.Iter;

// importPath opens the regular file or directory at the absolute path `p` on
// the host filesystem and imports it into the store, returning a Root
// referencing it. A file yields a flat single-file Root; a directory yields
// the whole subtree.
//
// Allocation is split in two. Every temporary allocation the import makes —
// the scratch extent cache, the directory walk, the wire-encoding buffers —
// comes from an arena created here over the caller's allocator `a`, and the
// arena is cleared when the call returns. The returned Root references only
// blobs posted to `dst` (store-owned, content-addressed) plus value bytes on
// the stack, so nothing it references lives in the arena or the cache: the
// caller frees nothing and keeps only the store.
pub fn importPath(io: std.Io, a: std.mem.Allocator, dst: stores.WO, p: wantfs.Path) !Root {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();

    // A scratch cache on the arena. The map and its keys are arena memory;
    // the cached extents are page-allocated and freed by clearCache.
    var cache = Importer.Cache.init(tmp);
    defer Importer.clearCache(&cache);
    var imp = Importer.init(&cache, dst);
    return imp.importPath(io, tmp, p);
}

// importStream imports a single regular file into the store and returns
// a Root referencing it, reading from `reader`. The first entry is an Info
// entry with an empty path. The stream is read in chunks of at most
// MAX_BLOB_SIZE bytes, each posted as an extent, until end of stream. This
// avoids materializing the whole file in memory or writing it out to disk
// before it is imported.
pub fn importStream(io: std.Io, dst: stores.WO, reader: *std.Io.Reader) !Root {
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(std.heap.page_allocator);

    // Info entry for the file path.
    try entries.append(std.heap.page_allocator, .{
        .key = .{ .path = "", .end_at = 0 },
        .value = .{ .info = .{ .mode = 0o100644 } },
    });

    // Read the stream and post as one or more extents.
    var byte_count: u64 = 0;
    var end_at: u64 = 0;
    var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
    while (true) {
        const n = try reader.readSliceShort(&buf);
        if (n == 0) break;
        const cid = try wantfs.postBytes(io, dst, buf[0..n]);
        end_at += n;
        byte_count += n;
        try entries.append(std.heap.page_allocator, .{
            .key = .{ .path = "", .end_at = end_at },
            .value = .{ .extent = .{ .ref = .{ .cid = cid }, .len = @intCast(n) } },
        });
    }
    return try wantfs.rootFromEntries(io, dst, &entries, byte_count);
}

// materialize reconstructs the filesystem tree described by `root` into the
// host directory `dir`. Directories, regular files, and symlinks are created
// with the modes recorded in their Info entries; other special file types are
// skipped. A symlink is represented as a regular file whose contents are the
// link-target path and whose mode has the symlink type bits set (0o120000).
pub fn materialize(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, root: Root, dir: std.Io.Dir) !void {
    var it = try Iter.init(io, alloc, ro, root, .{});
    defer it.deinit();

    var cur_file: ?std.Io.File = null;
    defer if (cur_file) |*f| f.close(io);
    var cur_end_at: u64 = 0;

    var cur_link_path: ?[]const u8 = null;
    defer if (cur_link_path) |p| alloc.free(p);
    var cur_link_target: std.ArrayList(u8) = .empty;
    defer cur_link_target.deinit(alloc);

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
                    try dir.symLink(io, cur_link_target.items, p, .{});
                    alloc.free(p);
                    cur_link_path = null;
                    cur_link_target.clearRetainingCapacity();
                }
                const path = entry.key.path;
                if (path.len == 0) continue; // the root itself is implicit.
                // Directories are explicit dir entries (0o040000) or
                // tar-style entries whose name ends in '/' (an archive may
                // carry permission-only modes without file-type bits).
                const type_bits = info.mode & 0o170000;
                if (type_bits == 0o040000 or (type_bits == 0 and std.mem.endsWith(u8, path, "/"))) {
                    try dir.createDirPath(io, path);
                    // Keep the directory traversable while its children are
                    // created; the exact recorded mode is applied afterwards.
                    // Setting it now also makes the materialization independent
                    // of the process umask.
                    try dir.setFilePermissions(io, path, .fromMode(0o755), .{});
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
                if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
                cur_file = try dir.createFile(io, path, .{
                    .permissions = .fromMode(info.mode & 0o7777),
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
                const got = try ro.get(io, ext.ref.cid, buf[0..ext.len]);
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
        try dir.symLink(io, cur_link_target.items, p, .{});
        alloc.free(p);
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
        try dir.setFilePermissions(io, dm.path, .fromMode(dm.mode), .{});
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
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn collectPathEntries(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, prefix: []const u8, out: *std.ArrayList(PathEntry)) !void {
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
        switch (st.kind) {
            .directory => {
                try out.append(alloc, .{ .path = path, .kind = st.kind, .mode = st.permissions.toMode(), .size = st.size, .mtime_ns = st.mtime.nanoseconds });
                var sub_dir = try dir.openDir(io, name, .{ .iterate = true });
                defer sub_dir.close(io);
                try collectPathEntries(io, alloc, sub_dir, path, out);
            },
            .file, .sym_link => {
                try out.append(alloc, .{ .path = path, .kind = st.kind, .mode = st.permissions.toMode(), .size = st.size, .mtime_ns = st.mtime.nanoseconds });
            },
            else => alloc.free(path),
        }
    }
}

// Importer imports host files, directories, and paths into a store as
// wantfs.Roots, caching per-path extents in a caller-owned managed map.
//
// Allocation follows the caller's split: import methods take a `tmp` (arena)
// allocator which owns every temporary allocation of a single import call —
// the walk, staging lists, wire-encoding buffers — and is cleared by the
// caller when the call returns. Memory that outlives the call lives elsewhere
// by design: the Root's entry and extent blobs are posted to `wo`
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
    /// CacheEntry records a previously imported file: the size and mtime it
    /// was read at, and the extents of its contents in `wo`.
    pub const CacheEntry = struct {
        size: u64,
        mtime_ns: i96,
        extents: []const Extent,
    };

    /// Cache is the managed map callers create and own: host path -> extents.
    pub const Cache = std.StringHashMap(CacheEntry);

    cache: *Cache,
    wo: stores.WO,
    // post_lock serializes posts to `wo`; cache_lock guards the map.
    post_lock: std.Io.Mutex = .init,
    cache_lock: std.Io.Mutex = .init,

    pub fn init(cache: *Cache, wo: stores.WO) Importer {
        return .{ .cache = cache, .wo = wo };
    }

    /// clearCache frees every entry's extents (page allocator) and key (the
    /// cache's allocator), then deinits the map. The map is unusable after.
    pub fn clearCache(cache: *Cache) void {
        const alloc = cache.allocator;
        var kit = cache.keyIterator();
        while (kit.next()) |k| alloc.free(k.*);
        var vit = cache.valueIterator();
        while (vit.next()) |v| std.heap.page_allocator.free(v.extents);
        cache.deinit();
    }

    /// importPath opens the regular file or directory at the absolute path
    /// `p` on the host filesystem and imports it, returning a Root. A file is
    /// cached under its absolute path. `tmp` is the caller's arena for all
    /// temporary work of the import (the walk, staging lists, wire-encoding
    /// buffers); it is the caller's responsibility to clear it afterwards.
    /// Nothing the returned Root references is allocated from `tmp`: entry
    /// and extent blobs are posted to `wo`, and the Root itself is a value.
    pub fn importPath(self: *Importer, io: std.Io, a: std.mem.Allocator, p: wantfs.Path) !Root {
        var f = try std.Io.Dir.openFileAbsolute(io, p, .{ .allow_directory = true });
        defer f.close(io);
        const stat = try f.stat(io);
        switch (stat.kind) {
            .file => return self.importFile(io, a, f),
            .directory => {
                var d = try std.Io.Dir.openDirAbsolute(io, p, .{ .iterate = true });
                defer d.close(io);
                return self.importDir(io, a, d);
            },
            else => return error.UnsupportedFileType,
        }
    }

    /// importFile imports a single open regular file into the store and
    /// returns a flat Root referencing it. The first entry is an Info entry
    /// with an empty path. The contents are split into extents of at most
    /// MAX_BLOB_SIZE bytes each. importFile has no path to cache under, so it
    /// always reads. `tmp` is the arena allocator for the call's staging
    /// (the entry list); it is cleared by the caller.
    fn importFile(self: *Importer, io: std.Io, tmp: std.mem.Allocator, f: std.Io.File) !Root {
        const stat = try f.stat(io);
        const exts = try self.fileExtents(io, null, f);
        defer std.heap.page_allocator.free(exts);

        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(tmp);

        // Info entry for the file path.
        try entries.append(tmp, .{
            .key = .{ .path = "", .end_at = 0 },
            .value = .{ .info = .{ .mode = stat.permissions.toMode() } },
        });

        var end_at: u64 = 0;
        for (exts) |ext| {
            end_at += ext.len;
            try entries.append(tmp, .{
                .key = .{ .path = "", .end_at = end_at },
                .value = .{ .extent = ext },
            });
        }

        return try wantfs.rootFromEntries(io, self.wo, &entries, stat.size);
    }

    /// importDir walks the host directory `dir` and imports it into the
    /// store, returning a Root referencing the resulting tree. Files whose
    /// cached entry (size + mtime) still matches are not re-read. `alloc` is
    /// the caller's arena for all temporary work (the walk's paths and entry
    /// list, the Writer's wire-encoding buffers): cache keys are duplicated
    /// out of it into the cache, and nothing the returned Root references is
    /// allocated from it. Paths are emitted in strictly increasing byte order
    /// via a sorted walk; symlinks are stored as regular files whose contents
    /// are the link-target path and whose mode has the symlink type bits set
    /// (0o120000).
    fn importDir(self: *Importer, io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) !Root {
        // Collect every entry (full path, kind, mode) with a recursive walk, then
        // emit in byte-sorted order. A depth-first walk cannot be reused directly:
        // it emits a directory's descendants immediately after the directory, which
        // is not byte order when one sibling name is a prefix of another (e.g.
        // "bash" vs "bash-completion", since "-" < "/"), while the wire format
        // requires strictly increasing byte order.
        var entries = std.ArrayList(PathEntry).empty;
        defer {
            for (entries.items) |e| alloc.free(e.path);
            entries.deinit(alloc);
        }
        try collectPathEntries(io, alloc, dir, "", &entries);

        std.mem.sort(PathEntry, entries.items, {}, lessPathEntry);

        // Import file contents concurrently: each task reads its file and
        // posts its extents to the store, recording them in the cache under
        // the file's path. Files with a valid cached entry are skipped.
        var first_err: ?anyerror = null;
        var batch: usize = 0;
        var group: std.Io.Group = .init;
        for (entries.items) |e| {
            switch (e.kind) {
                .file, .sym_link => {
                    if (self.cacheHit(io, e.path, e.size, e.mtime_ns)) continue;
                    group.async(io, importPathTask, .{ImportCtx{
                        .imp = self,
                        .io = io,
                        .dir = dir,
                        .open_path = e.path,
                        .key = e.path,
                        .size = e.size,
                        .mtime_ns = e.mtime_ns,
                        .mode = e.mode,
                        .is_link = e.kind == .sym_link,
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

        // Emit entries in sorted order. File extents reference blobs already
        // posted to the store, so nothing is re-read or re-posted here.
        var writer = Writer.init(alloc, self.wo);
        defer writer.deinit();
        for (entries.items) |e| {
            switch (e.kind) {
                .directory => {
                    try writer.startFile(io, e.path, 0o040000 | (e.mode & 0o7777));
                },
                .file, .sym_link => {
                    const ce = self.cache.get(e.path) orelse return error.ImportFailed;
                    const type_bits: u32 = if (e.kind == .sym_link) 0o120000 else 0o100000;
                    try writer.startFile(io, e.path, type_bits | (e.mode & 0o7777));
                    var end_at: u64 = 0;
                    for (ce.extents) |ext| {
                        end_at += ext.len;
                        try writer.push(io, .{
                            .key = .{ .path = e.path, .end_at = end_at },
                            .value = .{ .extent = ext },
                        });
                    }
                },
                else => {},
            }
        }
        return try writer.flush(io);
    }

    /// fileExtents returns the extents of the contents of the open file `f`.
    /// When `key` is non-null, the result is cached under it: a hit whose
    /// size and mtime still match returns the cached extents without
    /// re-reading the file or re-posting its blobs. The returned slice is
    /// owned by the cache (page-allocated, deliberately outside any call's
    /// arena since it outlives the call); treat it as borrowed and copy the
    /// Extent structs out if the entry may be replaced.
    pub fn fileExtents(self: *Importer, io: std.Io, key: ?[]const u8, f: std.Io.File) ![]const Extent {
        const st = try f.stat(io);
        if (key) |k| {
            if (self.cacheHit(io, k, st.size, st.mtime.nanoseconds)) {
                return self.cache.get(k).?.extents;
            }
            const exts = try self.readAndPost(io, f, st.size);
            try self.cachePut(io, k, .{ .size = st.size, .mtime_ns = st.mtime.nanoseconds, .extents = exts });
            return exts;
        }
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

    /// cacheHit reports whether the cache holds an entry for `key` recorded
    /// at exactly `size` and `mtime_ns`.
    fn cacheHit(self: *Importer, io: std.Io, key: []const u8, size: u64, mtime_ns: i96) bool {
        self.cache_lock.lockUncancelable(io);
        defer self.cache_lock.unlock(io);
        const ce = self.cache.get(key) orelse return false;
        return ce.size == size and ce.mtime_ns == mtime_ns;
    }

    /// cachePut records `entry` under `key`, freeing any extents it
    /// replaces. The key is duplicated into the cache's allocator.
    fn cachePut(self: *Importer, io: std.Io, key: []const u8, entry: CacheEntry) !void {
        self.cache_lock.lockUncancelable(io);
        defer self.cache_lock.unlock(io);
        const gop = try self.cache.getOrPut(key);
        if (gop.found_existing) {
            std.heap.page_allocator.free(gop.value_ptr.extents);
            gop.value_ptr.* = entry;
            return;
        }
        const dup = self.cache.allocator.dupe(u8, key) catch |err| {
            _ = self.cache.removeByPtr(gop.key_ptr);
            return err;
        };
        gop.key_ptr.* = dup;
        gop.value_ptr.* = entry;
    }

    /// readAndPost reads the open file `f` (expected to hold `total_size`
    /// bytes) and posts its contents to the store as extents, in chunks of at
    /// most MAX_BLOB_SIZE bytes. The returned slice is page-allocated.
    fn readAndPost(self: *Importer, io: std.Io, f: std.Io.File, total_size: u64) ![]const Extent {
        var extents: std.ArrayList(Extent) = .empty;
        errdefer extents.deinit(std.heap.page_allocator);

        // Size the chunk buffer to the file (bounded by MAX_BLOB_SIZE) so
        // parallel tasks do not each pin a full 4 MiB for small files.
        const chunk_len: usize = @intCast(@min(total_size, stores.MAX_BLOB_SIZE));
        if (chunk_len == 0) return try extents.toOwnedSlice(std.heap.page_allocator);
        const buf = try std.heap.page_allocator.alloc(u8, chunk_len);
        defer std.heap.page_allocator.free(buf);

        var offset: u64 = 0;
        while (true) {
            const n = try f.readPositionalAll(io, buf, offset);
            if (n == 0) break;
            const cid = try self.post(io, buf[0..n]);
            try extents.append(std.heap.page_allocator, .{ .ref = .{ .cid = cid }, .len = @intCast(n) });
            offset += n;
        }
        return try extents.toOwnedSlice(std.heap.page_allocator);
    }
};

/// ImportCtx carries everything a per-file import task needs. The task itself
/// returns void (Group.async discards results), so outcomes are recorded
/// under the Importer's cache lock: success into the cache, the first
/// failure into `first_err`.
const ImportCtx = struct {
    imp: *Importer,
    io: std.Io,
    dir: std.Io.Dir,
    /// open_path is the path opened relative to `dir` (the import root);
    /// key is the cache key, which may differ (e.g. a worktree scan caches
    /// under the full relative path while opening a per-directory handle).
    open_path: []const u8,
    key: []const u8,
    size: u64,
    mtime_ns: i96,
    /// mode is the file's recorded mode from the walk. It is used to restore
    /// the on-disk mode if the import has to temporarily widen permissions to
    /// read a file the owner cannot read (e.g. mode 0000 `/etc/gshadow` in an
    /// unpacked image).
    mode: std.posix.mode_t,
    is_link: bool,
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
/// Importer's store, and records the extents in the cache under `key`.
fn importPathData(ctx: ImportCtx) !void {
    var entry: Importer.CacheEntry = undefined;
    if (ctx.is_link) {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = try ctx.dir.readLink(ctx.io, ctx.open_path, &buf);
        const cid = try ctx.imp.post(ctx.io, buf[0..n]);
        const exts = try std.heap.page_allocator.alloc(Extent, 1);
        exts[0] = .{ .ref = .{ .cid = cid }, .len = @intCast(n) };
        entry = .{ .size = n, .mtime_ns = ctx.mtime_ns, .extents = exts };
    } else {
        var f = try openFileForImport(ctx);
        defer f.close(ctx.io);
        const exts = try ctx.imp.readAndPost(ctx.io, f, ctx.size);
        entry = .{ .size = ctx.size, .mtime_ns = ctx.mtime_ns, .extents = exts };
    }
    try ctx.imp.cachePut(ctx.io, ctx.key, entry);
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
