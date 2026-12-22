const std = @import("std");
const builtin = @import("builtin");
const git = @import("git");
const wantfs = @import("./wantfs.zig");
const stores = @import("stores");

// The persistent git blob cache needs LMDB, which is only available on hosted
// targets: wasm builds pull in wantfs for its pure filesystem paths and cannot
// link the LMDB C library. On wasm the git importer is never analyzed, so the C
// sources are not compiled.
const lmdb = if (builtin.cpu.arch == .wasm32 or builtin.cpu.arch == .wasm64)
    struct {}
else
    @import("lmdb");

const Extent = wantfs.Extent;

/// max_in_flight bounds how many blobs are fetched and posted concurrently.
/// The window overlaps `git cat-file` fetches, hashing, and store posts without
/// letting a large tree keep too many blob buffers live at once.
const max_in_flight = 8;

/// Importer imports Git objects into a wantfs store.
///
/// It walks a commit's tree recursively and encodes the result as a
/// `wantfs.Root`: one info entry per directory and per file, followed by each
/// file's extents. File contents and entry blobs are posted to `dst`, so the
/// caller must keep that store alive for as long as the returned Root is used.
///
/// Blob contents are fetched and posted by a bounded pool of worker tasks; the
/// directory info entries are recorded by the walk itself. Both write into one
/// `UnorderedWriter`, whose lock serializes the btree and whose flush restores
/// strict key order.
///
/// Git tree entries are ordered for Git's own comparison rule (subtrees sort
/// as if their name ended in `/`), which does not always match the plain
/// byte order wantfs requires. The imports therefore buffer entries in an
/// `UnorderedWriter`, which restores strict key order on flush.
pub const Importer = struct {
    /// Cache is the persistent blob cache, backed by a named LMDB database (a
    /// separate table in the runtime LMDB environment from the executor cache
    /// and the filesystem importer cache). It maps a Git object ID to the
    /// extents of a blob's contents as previously imported into a store. Blobs
    /// are content-addressed and immutable, so the ID alone identifies the
    /// contents and a cached entry never goes stale; only blobs are cached,
    /// never trees or commits.
    ///
    /// Construct one over the runtime environment and hand it to `init`; the
    /// environment is owned by the caller and must outlive the cache. The cache
    /// is only as valid as the store the extents refer to: cached extents
    /// reference blobs in that store, so a caller that drops the store must
    /// clear the cache too.
    pub const Cache = struct {
        env: lmdb.Environment,
        dbi: lmdb.Database.DBI,
        /// roots_dbi is the commit/tree cache: commit ID → imported root,
        /// tree ID → parsed tree entries. Git objects are immutable and the
        /// import is deterministic, so a cached entry never goes stale (only
        /// blobs are cached in the other table; this table also saves the
        /// tree walk that fetches and parses every tree through git).
        roots_dbi: lmdb.Database.DBI,
        /// lock serializes writes: LMDB permits only one writer at a time.
        lock: std.Io.Mutex = .init,

        /// database is the name of the named LMDB table holding git blob
        /// entries. Opening it requires the environment to allow databases.
        pub const database = "git_importer";

        /// roots_database is the named table holding the commit-root and
        /// parsed-tree caches.
        pub const roots_database = "git_importer_roots";

        /// root_tag and tree_tag prefix the keys in `roots_database`, whose
        /// two value shapes are distinct.
        const root_tag: u8 = 0;
        const tree_tag: u8 = 1;

        /// root_value_len is the fixed encoded size of a cached root: the
        /// root node's data ref (u256), its immediate and cumulative entry
        /// counts (u32/u64), and the tree depth (u8). A git root always starts
        /// at the empty path, so `first_` need not be stored.
        const root_value_len = @sizeOf(u256) + @sizeOf(u32) + @sizeOf(u64) + 1;

        /// header_len is the fixed size of a cached value's header: the extent
        /// count (u32).
        const header_len = @sizeOf(u32);

        /// extent_len is the serialized size of one extent: its content id
        /// (u256) followed by its byte length (u32).
        const extent_len = @sizeOf(u256) + @sizeOf(u32);

        /// init opens (creating if necessary) the git importer's named
        /// databases in `env`. The handles are committed into the shared
        /// environment so later transactions can reuse them directly.
        pub fn init(env: lmdb.Environment) !Cache {
            var dbi: lmdb.Database.DBI = undefined;
            {
                const txn = try lmdb.Transaction.init(env, .{ .mode = .ReadWrite });
                errdefer txn.abort();
                const db = try txn.database(database, .{ .create = true });
                dbi = db.dbi;
                // A failed commit already aborted the txn; aborting again would
                // end the shared write txn twice, freeing it while the
                // environment still points at it.
                try txn.commit();
            }
            var roots_dbi: lmdb.Database.DBI = undefined;
            {
                const txn = try lmdb.Transaction.init(env, .{ .mode = .ReadWrite });
                errdefer txn.abort();
                const db = try txn.database(roots_database, .{ .create = true });
                roots_dbi = db.dbi;
                try txn.commit();
            }
            return .{ .env = env, .dbi = dbi, .roots_dbi = roots_dbi };
        }

        /// deinit releases the cache. The LMDB environment is caller-owned and
        /// is not closed here.
        pub fn deinit(self: *Cache) void {
            _ = self;
        }

        /// lookup returns the extents cached for the blob `id`, copying them
        /// into `alloc`. It returns null on a miss.
        pub fn lookup(self: *Cache, alloc: std.mem.Allocator, id: git.ID) !?[]const Extent {
            var key_buf: [git.MAX_HEX_LEN]u8 = undefined;
            const key = idBytes(id, &key_buf);
            const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
            defer txn.abort();
            const db = lmdb.Database{ .txn = txn, .dbi = self.dbi };
            const raw = (try db.get(key)) orelse return null;
            return try decode(alloc, raw);
        }

        /// put records `extents` for the blob `id`. Writes are serialized
        /// because LMDB allows only one write transaction at a time.
        pub fn put(self: *Cache, alloc: std.mem.Allocator, io: std.Io, id: git.ID, extents: []const Extent) !void {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);

            var key_buf: [git.MAX_HEX_LEN]u8 = undefined;
            const key = idBytes(id, &key_buf);

            const total = header_len + extents.len * extent_len;
            const buf = try alloc.alloc(u8, total);
            defer alloc.free(buf);
            const value = encode(buf, extents);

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

        /// lookupRoot returns the imported root cached for `commit_id`, or
        /// null on a miss. The root borrows the store the import wrote to (see
        /// the Cache comment), so its blobs must still exist.
        pub fn lookupRoot(self: *Cache, io: std.Io, commit_id: git.ID) !?wantfs.Root {
            _ = io;
            var key_buf: [1 + git.MAX_HEX_LEN]u8 = undefined;
            const key = taggedId(root_tag, commit_id, &key_buf);
            const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
            defer txn.abort();
            const db = lmdb.Database{ .txn = txn, .dbi = self.roots_dbi };
            const raw = (try db.get(key)) orelse return null;
            return try decodeRoot(raw);
        }

        /// putRoot records `root` as the import of `commit_id`.
        pub fn putRoot(self: *Cache, io: std.Io, commit_id: git.ID, root: wantfs.Root) !void {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);

            var key_buf: [1 + git.MAX_HEX_LEN]u8 = undefined;
            const key = taggedId(root_tag, commit_id, &key_buf);

            var value_buf: [root_value_len]u8 = undefined;
            const value = encodeRoot(&value_buf, root);

            const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadWrite });
            {
                errdefer txn.abort();
                const db = lmdb.Database{ .txn = txn, .dbi = self.roots_dbi };
                try db.set(key, value);
            }
            try txn.commit();
        }

        /// lookupTree returns the parsed tree cached for `tree_id`, with its
        /// names and entries allocated from `alloc` (free with
        /// git.Tree.deinit), or null on a miss.
        pub fn lookupTree(self: *Cache, alloc: std.mem.Allocator, io: std.Io, tree_id: git.ID) !?git.Tree {
            _ = io;
            var key_buf: [1 + git.MAX_HEX_LEN]u8 = undefined;
            const key = taggedId(tree_tag, tree_id, &key_buf);
            const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
            defer txn.abort();
            const db = lmdb.Database{ .txn = txn, .dbi = self.roots_dbi };
            const raw = (try db.get(key)) orelse return null;
            return try decodeTree(alloc, raw);
        }

        /// putTree records the parsed tree `tree` under `tree_id`. The entries
        /// are copied from `tree`; the caller keeps ownership of it.
        pub fn putTree(self: *Cache, alloc: std.mem.Allocator, io: std.Io, tree_id: git.ID, tree: git.Tree) !void {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);

            var key_buf: [1 + git.MAX_HEX_LEN]u8 = undefined;
            const key = taggedId(tree_tag, tree_id, &key_buf);

            const total = encodedTreeLen(tree);
            const buf = try alloc.alloc(u8, total);
            defer alloc.free(buf);
            const value = encodeTree(buf, tree);

            const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadWrite });
            {
                errdefer txn.abort();
                const db = lmdb.Database{ .txn = txn, .dbi = self.roots_dbi };
                try db.set(key, value);
            }
            try txn.commit();
        }

        /// forEachBlobCid calls `func(ctx, cid)` for every extent ref cached
        /// in the blob table, in key order. The value is parsed in place; no
        /// allocation is made. A malformed value is skipped.
        pub fn forEachBlobCid(self: *Cache, io: std.Io, ctx: anytype, comptime func: fn (@TypeOf(ctx), stores.CID) anyerror!void) !void {
            _ = io;
            const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
            defer txn.abort();
            const db = lmdb.Database{ .txn = txn, .dbi = self.dbi };
            var cursor = try db.cursor();
            defer cursor.deinit();
            var key = (try cursor.goToFirst()) orelse return;
            while (true) {
                const raw = try cursor.getCurrentValue();
                if (raw.len >= header_len) {
                    const count = std.mem.readInt(u32, raw[0..@sizeOf(u32)], .little);
                    const expected = header_len + @as(usize, count) * extent_len;
                    if (raw.len == expected) {
                        var off: usize = header_len;
                        var i: usize = 0;
                        while (i < count) : (i += 1) {
                            const cid: u256 = @bitCast(raw[off..][0..@sizeOf(u256)].*);
                            try func(ctx, cid);
                            off += extent_len;
                        }
                    }
                }
                key = (try cursor.goToNext()) orelse break;
            }
        }

        /// forEachRootSegment calls `func(ctx, segment)` for every imported
        /// root cached in the roots table. Parsed-tree rows are skipped: they
        /// name git objects, not store blobs. The segment borrows the store
        /// the import wrote to, so the caller must only read it.
        pub fn forEachRootSegment(self: *Cache, io: std.Io, ctx: anytype, comptime func: fn (@TypeOf(ctx), wantfs.Segment) anyerror!void) !void {
            _ = io;
            const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadOnly });
            defer txn.abort();
            const db = lmdb.Database{ .txn = txn, .dbi = self.roots_dbi };
            var cursor = try db.cursor();
            defer cursor.deinit();
            var key = (try cursor.goToFirst()) orelse return;
            while (true) {
                if (key.len >= 1 and key[0] == root_tag) {
                    const raw = try cursor.getCurrentValue();
                    if (raw.len == root_value_len) {
                        const root = try decodeRoot(raw);
                        try func(ctx, root.segment());
                    }
                }
                key = (try cursor.goToNext()) orelse break;
            }
        }

        /// purge removes every cached blob extent, imported root, and parsed
        /// tree, returning how many rows it removed. A later import misses the
        /// cache and re-fetches from git. Writes are serialized with `put`.
        pub fn purge(self: *Cache, io: std.Io) !usize {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);

            const txn = try lmdb.Transaction.init(self.env, .{ .mode = .ReadWrite });
            var removed: usize = 0;
            {
                errdefer txn.abort();
                removed += try clearTable(txn, self.dbi);
                removed += try clearTable(txn, self.roots_dbi);
            }
            // A failed commit already aborted the txn; aborting again would
            // end the shared write txn twice.
            try txn.commit();
            return removed;
        }

        /// clearTable deletes every row of `dbi` through one cursor and
        /// returns the number removed. The caller owns `txn`.
        fn clearTable(txn: lmdb.Transaction, dbi: lmdb.Database.DBI) !usize {
            const db = lmdb.Database{ .txn = txn, .dbi = dbi };
            var cursor = try db.cursor();
            defer cursor.deinit();
            var count: usize = 0;
            var key = (try cursor.goToFirst()) orelse return 0;
            while (true) {
                try cursor.deleteCurrentKey();
                count += 1;
                key = (try cursor.goToNext()) orelse break;
            }
            return count;
        }

        /// decode validates `raw` and copies its extents into `alloc`.
        fn decode(alloc: std.mem.Allocator, raw: []const u8) ![]const Extent {
            if (raw.len < header_len) return error.InvalidGitImportCacheValue;
            const count = std.mem.readInt(u32, raw[0..@sizeOf(u32)], .little);

            const expected = header_len + @as(usize, count) * extent_len;
            if (raw.len != expected) return error.InvalidGitImportCacheValue;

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

        /// encode writes the extents of an entry into `buf`, which must be at
        /// least `header_len + extents.len * extent_len` long, and returns the
        /// used slice.
        fn encode(buf: []u8, extents: []const Extent) []const u8 {
            std.debug.assert(buf.len >= header_len + extents.len * extent_len);
            std.mem.writeInt(u32, buf[0..@sizeOf(u32)], @intCast(extents.len), .little);

            var off: usize = header_len;
            for (extents) |ext| {
                const cid: [@sizeOf(u256)]u8 = @bitCast(ext.ref);
                @memcpy(buf[off..][0..@sizeOf(u256)], &cid);
                std.mem.writeInt(u32, buf[off + @sizeOf(u256) ..][0..@sizeOf(u32)], ext.len, .little);
                off += extent_len;
            }
            return buf[0 .. header_len + extents.len * extent_len];
        }

        /// encodeRoot serializes `root` into `buf` (root_value_len bytes
        /// exactly). The entries list itself lives in the store the import
        /// wrote to; only its ref and length travel here.
        fn encodeRoot(buf: []u8, root: wantfs.Root) []const u8 {
            std.debug.assert(buf.len >= root_value_len);
            const cid: [@sizeOf(u256)]u8 = @bitCast(root.index.ref);
            @memcpy(buf[0..@sizeOf(u256)], &cid);
            var off: usize = @sizeOf(u256);
            std.mem.writeInt(u32, buf[off..][0..@sizeOf(u32)], root.index.imm_count, .little);
            off += @sizeOf(u32);
            std.mem.writeInt(u64, buf[off..][0..@sizeOf(u64)], root.index.cumm_count, .little);
            off += @sizeOf(u64);
            buf[off] = root.depth;
            return buf[0..root_value_len];
        }

        /// decodeRoot parses an encoded root. The returned root borrows the
        /// store (it holds only refs); a git root always starts at the empty
        /// path.
        fn decodeRoot(raw: []const u8) !wantfs.Root {
            if (raw.len != root_value_len) return error.InvalidGitRootCacheValue;
            const cid = std.mem.readInt(u256, raw[0..@sizeOf(u256)], .little);
            var off: usize = @sizeOf(u256);
            const imm_count = std.mem.readInt(u32, raw[off..][0..@sizeOf(u32)], .little);
            off += @sizeOf(u32);
            const cumm_count = std.mem.readInt(u64, raw[off..][0..@sizeOf(u64)], .little);
            off += @sizeOf(u64);
            const depth = raw[off];
            return .{
                .index = .{
                    .ref = cid,
                    .imm_count = imm_count,
                    .cumm_count = cumm_count,
                    .first = .{ .append = "", .backup = 0, .end_at_delta = 0 },
                    .last = .{ .append = "", .backup = 0, .end_at_delta = 0 },
                },
                .depth = depth,
            };
        }

        /// taggedId writes `tag` then the raw object ID bytes into `buf` and
        /// returns the used slice.
        fn taggedId(tag: u8, id: git.ID, buf: *[1 + git.MAX_HEX_LEN]u8) []const u8 {
            buf[0] = tag;
            const raw = idBytes(id, buf[1..]);
            return buf[0 .. 1 + raw.len];
        }
    };

    /// encodedTreeLen returns the exact serialized size of `tree` in the
    /// roots database's tree-entry shape.
    fn encodedTreeLen(tree: git.Tree) usize {
        var n: usize = @sizeOf(u32);
        for (tree.entries) |e| {
            n += 2 * @sizeOf(u32) + e.name.len + 1 + e.value.byteLen();
        }
        return n;
    }

    /// encodeTree writes `tree`'s entries into `buf` and returns the used
    /// slice: a count, then per entry its mode, name, and raw object ID.
    fn encodeTree(buf: []u8, tree: git.Tree) []const u8 {
        std.debug.assert(buf.len >= encodedTreeLen(tree));
        std.mem.writeInt(u32, buf[0..@sizeOf(u32)], @intCast(tree.entries.len), .little);
        var off: usize = @sizeOf(u32);
        for (tree.entries) |e| {
            var id_buf: [git.MAX_HEX_LEN]u8 = undefined;
            const id_bytes = idBytes(e.value, &id_buf);
            std.mem.writeInt(u32, buf[off..][0..@sizeOf(u32)], e.mode, .little);
            off += @sizeOf(u32);
            std.mem.writeInt(u32, buf[off..][0..@sizeOf(u32)], @intCast(e.name.len), .little);
            off += @sizeOf(u32);
            @memcpy(buf[off..][0..e.name.len], e.name);
            off += e.name.len;
            const id_len: u8 = @intCast(id_bytes.len);
            buf[off] = id_len;
            off += 1;
            @memcpy(buf[off..][0..id_len], id_bytes);
            off += id_len;
        }
        return buf[0..off];
    }

    /// decodeTree parses an encoded tree, allocating its names and entry slice
    /// from `a` (free with git.Tree.deinit).
    fn decodeTree(a: std.mem.Allocator, raw: []const u8) !git.Tree {
        if (raw.len < @sizeOf(u32)) return error.InvalidGitTreeCacheValue;
        const count = std.mem.readInt(u32, raw[0..@sizeOf(u32)], .little);
        var entries = std.ArrayList(git.Tree.Entry).empty;
        errdefer {
            for (entries.items) |e| a.free(e.name);
            entries.deinit(a);
        }
        var off: usize = @sizeOf(u32);
        for (0..count) |_| {
            if (off + 2 * @sizeOf(u32) > raw.len) return error.InvalidGitTreeCacheValue;
            const mode = std.mem.readInt(u32, raw[off..][0..@sizeOf(u32)], .little);
            off += @sizeOf(u32);
            const name_len = std.mem.readInt(u32, raw[off..][0..@sizeOf(u32)], .little);
            off += @sizeOf(u32);
            if (off + name_len + 1 > raw.len) return error.InvalidGitTreeCacheValue;
            const name = raw[off..][0..name_len];
            off += name_len;
            const id_len = raw[off];
            off += 1;
            if (off + id_len > raw.len) return error.InvalidGitTreeCacheValue;
            const id = try git.ID.fromBytes(raw[off..][0..id_len]);
            off += id_len;
            try entries.append(a, .{
                .name = try a.dupe(u8, name),
                .mode = mode,
                .value = id,
            });
        }
        if (off != raw.len) return error.InvalidGitTreeCacheValue;
        return .{ .entries = try entries.toOwnedSlice(a) };
    }

    repo: git.Repo,
    dst: stores.WO,
    /// cache is the persistent per-blob extent cache, or null for an import
    /// that has no environment to persist into.
    cache: ?*Cache,
    /// filter skips matched paths during the walk. It is borrowed, not owned.
    filter: ?wantfs.Importer.Filter,

    pub fn init(r: git.Repo, cache: ?*Cache, dst: stores.WO, filter: ?wantfs.Importer.Filter) Importer {
        return .{ .repo = r, .dst = dst, .cache = cache, .filter = filter };
    }

    /// ignores reports whether `path` is filtered out, consulting `filter`.
    pub fn ignores(self: *const Importer, path: []const u8, is_dir: bool) bool {
        return if (self.filter) |f| f.ignores(path, is_dir) else false;
    }

    /// importCommit imports the tree of `commit_id` as a rooted Segment (its
    /// first key is the empty path). Paths matched by the filter are skipped
    /// and not descended into. A cached import for the same commit returns
    /// immediately when no filter is set; git trees are immutable and the
    /// import is deterministic, so the mapping never goes stale, but a filtered
    /// import is never served from (or stored in) the commit-keyed root cache.
    ///
    /// The returned Segment's paths are allocated from `a`; the caller owns it
    /// and frees it with `Segment.deinit(a)`.
    pub fn importCommit(self: Importer, io: std.Io, a: std.mem.Allocator, commit_id: git.ID) !wantfs.Segment {
        // The root cache is keyed by commit ID alone, so it can only hold the
        // unfiltered import: a filtered import cached under the same key would
        // later be served to an unfiltered caller (or vice versa). When a
        // filter is set, skip the root cache; the parsed-tree and blob caches
        // are filter-independent and still apply.
        if (self.filter == null) {
            if (self.cache) |cache| {
                if (try cache.lookupRoot(io, commit_id)) |root| {
                    // The cached root borrows no paths (its appends are empty);
                    // clone so every caller receives an owned Segment.
                    return try root.segment().clone(a);
                }
            }
        }

        // One persistent `git cat-file --batch` process serves every object
        // lookup. Its lock serializes requests for the concurrent workers; in
        // local benchmarks one process per core only sped up raw object
        // fetches, while whole imports were as fast with a single instance
        // because hashing and posting already overlap the fetch, and one
        // process avoids the extra startup and memory.
        var cat = try git.CatFile.init(io, a, self.repo.dir);
        defer cat.deinit(io);

        const commit = try self.getCommit(io, a, &cat, commit_id);

        var w = wantfs.UnorderedWriter.init(a, self.dst);
        defer w.deinit();

        // UnorderedWriter borrows paths until flush, so path bytes are
        // allocated from an arena that outlives the flush and is discarded
        // with it.
        var paths = std.heap.ArenaAllocator.init(a);
        defer paths.deinit();

        // The window owns the worker futures; deinit cancels and waits for any
        // still in flight before freeing them.
        var window = try Window.init(a, io, max_in_flight);
        defer window.deinit(a);

        // A wantfs.Root must begin at the empty path, but a Git tree names
        // only its children. Record the commit's root directory explicitly so
        // the imported segment starts at "".
        try w.push(io, .{
            .key = .{ .path = "", .end_at = 0 },
            .value = .{ .info = .{ .mode = 0o040755 } },
        });
        try self.importTree(io, a, paths.allocator(), &w, &window, &cat, "", commit.tree);
        try window.drainAll();

        // UnorderedWriter.flush already returns a Segment whose paths are
        // owned by `a` (the writer's allocator), so no extra clone is needed.
        const owned = try w.flush(io);
        const root = owned.asRoot() catch |err| {
            owned.deinit(a);
            return err;
        };
        if (self.filter == null) {
            if (self.cache) |cache| try cache.putRoot(io, commit_id, root);
        }
        return owned;
    }

    /// importTree imports the tree `tree_id` as the directory `prefix` (empty
    /// at the root). Directory entries are pushed directly; files are submitted
    /// to `window`. Paths are allocated from `paths` and must outlive `w`'s
    /// flush, because the writer borrows them.
    fn importTree(self: Importer, io: std.Io, a: std.mem.Allocator, paths: std.mem.Allocator, w: *wantfs.UnorderedWriter, window: *Window, cat: *git.CatFile, prefix: []const u8, tree_id: git.ID) !void {
        const tree = try self.getTree(io, a, cat, tree_id);
        defer tree.deinit(a);

        for (tree.entries) |entry| {
            const path = try joinPath(paths, prefix, entry.name);
            const is_dir = (entry.mode & 0o170000) == 0o040000;
            if (self.ignores(path, is_dir)) continue;

            switch (entry.mode & 0o170000) {
                0o040000 => {
                    // A subtree. Git records no permissions for a directory,
                    // so use the conventional 0755. Directories are stored
                    // with a trailing slash (see wantfs.comparePaths), so a
                    // directory's entry sorts immediately before its children.
                    try w.push(io, .{
                        .key = .{ .path = try std.fmt.allocPrint(paths, "{s}/", .{path}), .end_at = 0 },
                        .value = .{ .info = .{ .mode = 0o040755 } },
                    });
                    try self.importTree(io, a, paths, w, window, cat, path, entry.value);
                },
                0o100000, 0o120000 => try window.submit(.{
                    .cat = cat,
                    .io = io,
                    .alloc = a,
                    .cache = self.cache,
                    .w = w,
                    .path = path,
                    .mode = entry.mode,
                    .id = entry.value,
                }),
                // A gitlink (0o160000) names a submodule: another repository
                // at a commit. The tree carries none of the submodule's files,
                // so the import skips it rather than failing. A caller that
                // wants those files imports that tree itself (the vm executor's
                // crosvm build splices minijail into third_party/minijail).
                0o160000 => {},
                else => return error.UnsupportedGitMode,
            }
        }
    }

    /// getCommit fetches and parses the commit object `id`.
    fn getCommit(self: Importer, io: std.Io, a: std.mem.Allocator, cat: *git.CatFile, id: git.ID) !git.Commit {
        _ = self;
        const obj = try cat.getObject(io, a, id);
        return switch (obj) {
            .commit => |commit| commit,
            else => error.ExpectedCommit,
        };
    }

    /// getTree fetches and parses the tree object `id`. The caller owns the
    /// returned entries and frees them with `git.Tree.deinit`.
    fn getTree(self: Importer, io: std.Io, a: std.mem.Allocator, cat: *git.CatFile, id: git.ID) !git.Tree {
        if (self.cache) |cache| {
            if (try cache.lookupTree(a, io, id)) |tree| return tree;
        }
        const obj = try cat.getObject(io, a, id);
        const tree = switch (obj) {
            .tree => |tree| tree,
            else => return error.ExpectedTree,
        };
        if (self.cache) |cache| try cache.putTree(a, io, id, tree);
        return tree;
    }
};

/// BlobCtx is one file's import work for a window task. `path` is borrowed from
/// the caller's path arena and outlives the task.
const BlobCtx = struct {
    cat: *git.CatFile,
    io: std.Io,
    alloc: std.mem.Allocator,
    /// cache is the persistent blob cache, or null for a one-shot import.
    cache: ?*Importer.Cache,
    w: *wantfs.UnorderedWriter,
    path: []const u8,
    mode: u32,
    id: git.ID,
};

/// importBlob fetches one blob and writes it as a file, reusing the cached
/// extents of a previously imported blob when present. It runs on a worker
/// task: object bytes are transient page-allocated memory, and the
/// writer/store locks make the shared writes safe.
fn importBlob(ctx: BlobCtx) anyerror!void {
    // Git blobs are content-addressed, so a cached entry never goes stale;
    // reuse its extents without fetching the object at all.
    if (ctx.cache) |cache| {
        if (try cache.lookup(ctx.alloc, ctx.id)) |extents| {
            defer ctx.alloc.free(extents);
            return pushExtents(ctx.io, ctx.w, ctx.path, ctx.mode, extents);
        }
    }

    const a = ctx.alloc;
    const obj = try ctx.cat.getObject(ctx.io, a, ctx.id);
    const data = switch (obj) {
        .blob => |data| data,
        else => return error.ExpectedBlob,
    };
    defer a.free(data);

    // Post the blob in MAX_BLOB_SIZE chunks, collecting its extents so they can
    // be buffered and, when caching, recorded under the blob's object ID.
    // Symlinks (0o120000) are stored as regular files whose contents are the
    // link target, matching wantfs's materialize/import representation.
    var extents: std.ArrayList(Extent) = .empty;
    defer extents.deinit(a);

    var offset: usize = 0;
    while (offset < data.len) {
        const n = @min(data.len - offset, stores.MAX_BLOB_SIZE);
        const cid = try wantfs.postBytes(ctx.io, ctx.w.dst, data[offset .. offset + n]);
        try extents.append(a, .{ .ref = cid, .len = @intCast(n) });
        offset += n;
    }

    try pushExtents(ctx.io, ctx.w, ctx.path, ctx.mode, extents.items);
    if (ctx.cache) |cache| try cache.put(ctx.alloc, ctx.io, ctx.id, extents.items);
}

/// pushExtents writes the file at `path` with `mode`, buffering its info entry
/// and one entry per extent. The path is borrowed; see
/// UnorderedWriter.push.
fn pushExtents(io: std.Io, w: *wantfs.UnorderedWriter, path: []const u8, mode: u32, extents: []const Extent) !void {
    try w.startFile(io, path, mode);

    var end_at: u64 = 0;
    for (extents) |ext| {
        end_at += ext.len;
        try w.push(io, .{
            .key = .{ .path = path, .end_at = end_at },
            .value = .{ .extent = ext },
        });
    }
}

/// idBytes encodes a Git object ID as its raw big-endian bytes into `buf` and
/// returns the used slice. A sha1 ID is 20 bytes, a sha256 ID 32; the length
/// identifies the algorithm, so no tag is needed.
fn idBytes(id: git.ID, buf: *[git.MAX_HEX_LEN]u8) []const u8 {
    return switch (id) {
        .sha1 => |v| blk: {
            std.mem.writeInt(u160, buf[0..20], v, .big);
            break :blk buf[0..20];
        },
        .sha256 => |v| blk: {
            std.mem.writeInt(u256, buf[0..32], v, .big);
            break :blk buf[0..32];
        },
    };
}

/// Window bounds the number of in-flight blob imports. A fixed ring of futures
/// is reused in submission order: submitting while full first awaits the oldest
/// future, so at most `futures.len` tasks run at once.
const Window = struct {
    io: std.Io,
    futures: []std.Io.Future(anyerror!void),
    head: usize = 0,
    len: usize = 0,

    fn init(a: std.mem.Allocator, io: std.Io, cap: usize) !Window {
        return .{ .io = io, .futures = try a.alloc(std.Io.Future(anyerror!void), cap) };
    }

    /// deinit cancels and waits for any in-flight futures, then frees the ring.
    fn deinit(self: *Window, a: std.mem.Allocator) void {
        self.cancelAll();
        a.free(self.futures);
        self.* = undefined;
    }

    /// submit launches `ctx`, first awaiting the oldest future when the window
    /// is full.
    fn submit(self: *Window, ctx: BlobCtx) !void {
        if (self.len == self.futures.len) try self.drainOne();
        self.futures[(self.head + self.len) % self.futures.len] = std.Io.async(self.io, importBlob, .{ctx});
        self.len += 1;
    }

    /// drainOne awaits the oldest in-flight future and returns its error.
    fn drainOne(self: *Window) anyerror!void {
        const f = &self.futures[self.head];
        self.head = (self.head + 1) % self.futures.len;
        self.len -= 1;
        return f.await(self.io);
    }

    /// drainAll awaits every in-flight future, returning the first error once
    /// all have completed.
    fn drainAll(self: *Window) !void {
        var first: ?anyerror = null;
        while (self.len > 0) {
            self.drainOne() catch |err| {
                if (first == null) first = err;
            };
        }
        if (first) |err| return err;
    }

    /// cancelAll cancels and waits for any futures still in flight. A no-op
    /// once the window is empty.
    fn cancelAll(self: *Window) void {
        while (self.len > 0) {
            const f = &self.futures[self.head];
            f.cancel(self.io) catch {};
            self.head = (self.head + 1) % self.futures.len;
            self.len -= 1;
        }
    }
};

/// joinPath joins a directory prefix (empty at the root) with an entry name.
fn joinPath(a: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    if (prefix.len == 0) return a.dupe(u8, name);
    return std.fs.path.join(a, &.{ prefix, name });
}

test "Importer imports a packed commit through cat-file" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try git.runCmd(io, alloc, tmp.dir, &.{ "git", "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hello from packed\n" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/nested.txt", .data = "nested packed\n" });
    try git.runCmd(io, alloc, tmp.dir, &.{ "git", "add", "." });
    try git.runCmd(io, alloc, tmp.dir, &.{
        "git", "-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-q", "-m", "init",
    });
    try git.runCmd(io, alloc, tmp.dir, &.{ "git", "gc", "--quiet" });

    const repo = try git.Repo.open(alloc, tmp.dir, io);
    const head = try repo.resolve(io, alloc, "HEAD");

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();
    const imp = Importer.init(repo, null, mem.wo(), null);
    const seg = try imp.importCommit(io, alloc, head);
    defer seg.deinit(alloc);

    const hello = try wantfs.readFileAlloc(io, alloc, mem.ro(), seg, "hello.txt");
    defer alloc.free(hello);
    try std.testing.expectEqualStrings("hello from packed\n", hello);
    const nested = try wantfs.readFileAlloc(io, alloc, mem.ro(), seg, "sub/nested.txt");
    defer alloc.free(nested);
    try std.testing.expectEqualStrings("nested packed\n", nested);
}

test "Cache.purge empties the blob and root tables" {
    if (builtin.cpu.arch == .wasm32 or builtin.cpu.arch == .wasm64) return error.SkipZigTest;
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "gitcache");
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = try std.Io.Dir.realPath(tmp.dir, io, &real_buf);
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/gitcache", .{real_buf[0..real_len]});
    path_buf[path.len] = 0;
    const env = try lmdb.Environment.init(@ptrCast(path.ptr), .{ .max_dbs = 4 });
    defer env.deinit();

    var cache = try Importer.Cache.init(env);
    defer cache.deinit();

    const id = git.ID{ .sha1 = 0x1234 };
    const ext = [_]Extent{.{ .ref = 0xdead, .len = 3 }};
    try cache.put(alloc, io, id, &ext);
    const root = wantfs.Root{
        .index = .{
            .ref = 0xbeef,
            .imm_count = 0,
            .cumm_count = 0,
            .first = .{ .backup = 0, .append = "", .end_at_delta = 0 },
            .last = .{ .backup = 0, .append = "", .end_at_delta = 0 },
        },
        .depth = 0,
    };
    try cache.putRoot(io, id, root);

    {
        const got = (try cache.lookup(alloc, id)) orelse return error.TestUnexpectedResult;
        defer alloc.free(got);
    }
    try std.testing.expect((try cache.lookupRoot(io, id)) != null);

    const removed = try cache.purge(io);
    try std.testing.expectEqual(@as(usize, 2), removed);
    try std.testing.expect((try cache.lookup(alloc, id)) == null);
    try std.testing.expect((try cache.lookupRoot(io, id)) == null);
}
