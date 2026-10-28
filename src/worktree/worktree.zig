const std = @import("std");
const lmdb = @import("lmdb");
const sysmod = @import("sys");
const misc = @import("misc");
const wantfs = @import("wantfs");
const wantignore = @import("wantignore.zig");

/// Watcher watches the worktree's directory for filesystem changes with
/// inotify (see watcher.zig). `WorkTree.watch` lazily starts one.
pub const Watcher = @import("watcher.zig").Watcher;
pub const Event = @import("watcher.zig").Event;

/// WorkTree is a mounted source directory: the import root a build snapshots,
/// plus the persistent local state (`.want/`) it owns. Importing the directory
/// into a `wantfs.Segment` goes through `loadfs`, which reuses the worktree's
/// own LMDB-backed importer cache.
pub const WorkTree = struct {
    /// dir is the import root. Every path handed to the importer is relative
    /// to it, and the persistent local state lives in `dir/.want`.
    dir: std.Io.Dir,
    /// dotWant is the lazily-opened `.want` directory. It is created on first
    /// use (see setupDotWant) so a read-only worktree that never imports pays
    /// nothing.
    dotWant: misc.Lazy(std.Io.Dir),
    /// job_log is the open job log, if any.
    job_log: ?std.Io.File = null,
    /// lmdb_env is the worktree's local LMDB environment, opened at
    /// `{dir}/.want/local_db` on the first import. It holds `import_cache`.
    lmdb_env: ?lmdb.Environment = null,
    /// import_cache is the persistent per-file extent cache, stored in
    /// `lmdb_env`. It maps a file's absolute host path to the extents of its
    /// contents as previously imported, so an unchanged tree re-imports
    /// without re-reading or re-hashing every file.
    import_cache: ?wantfs.Importer.Cache = null,
    /// db_lock serializes opening `lmdb_env`/`import_cache`. It is held only
    /// across the one-time setup, never across an import.
    db_lock: std.Io.Mutex = .init,
    /// watcher is the lazily-started inotify watcher (see `watch`). It is null
    /// until `watch` is first called.
    watcher: ?*Watcher = null,

    /// WantDirPath is the worktree's local-state directory, relative to the
    /// import root. It is always excluded from a snapshot (see
    /// wantignore.WANT_DIR_PATH).
    pub const WantDirPath = wantignore.WANT_DIR_PATH;
    /// LocalDBPath is the LMDB environment inside `.want` holding the
    /// worktree's local databases.
    pub const LocalDBPath = "local_db";

    /// init initializes a WorkTree in caller-owned storage. `self` must already
    /// be at its final address: `dotWant`'s setup closure borrows it.
    pub fn init(self: *WorkTree, dir: std.Io.Dir) void {
        self.* = .{
            .dir = dir,
            .dotWant = misc.Lazy(std.Io.Dir).init(self, setupDotWant),
        };
    }

    /// setupDotWant creates and opens `{dir}/.want` on first use.
    fn setupDotWant(user: *anyopaque, io: std.Io) anyerror!std.Io.Dir {
        const self: *WorkTree = @ptrCast(@alignCast(user));
        try self.dir.createDirPath(io, WantDirPath);
        return self.dir.openDir(io, WantDirPath, .{});
    }

    /// dotWantDir returns the `.want` directory, creating and opening it on
    /// first use.
    fn dotWantDir(self: *WorkTree, io: std.Io) !std.Io.Dir {
        return self.dotWant.unwrap(io);
    }

    /// deinit releases the local state: the importer cache, the LMDB
    /// environment, the job log, and the `.want` directory handle. The import
    /// root handle is caller-owned and is not closed here.
    pub fn deinit(self: *WorkTree, io: std.Io) void {
        if (self.watcher) |w| {
            w.deinit();
            self.watcher = null;
        }
        if (self.import_cache) |*cache| cache.deinit();
        if (self.lmdb_env) |env| env.deinit();
        if (self.job_log) |f| f.close(io);
        if (self.dotWant.take(io)) |d| d.close(io);
    }

    /// importCache returns the worktree's persistent importer cache, opening
    /// the `.want/local_db` environment on first use. The returned pointer
    /// borrows `self` and is valid until `deinit`.
    fn importCache(self: *WorkTree, io: std.Io) !*wantfs.Importer.Cache {
        self.db_lock.lockUncancelable(io);
        defer self.db_lock.unlock(io);
        if (self.import_cache) |*cache| return cache;

        const want_dir = try self.dotWant.unwrap(io);
        // LMDB opens the path as a directory holding data.mdb and lock.mdb, so
        // the local_db directory must exist first (as with System's want.db).
        try want_dir.createDirPath(io, LocalDBPath);
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path_len = try std.Io.Dir.realPath(want_dir, io, &path_buf);
        var db_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const db_path = try std.fmt.bufPrint(&db_buf, "{s}/{s}", .{ path_buf[0..path_len], LocalDBPath });
        db_buf[db_path.len] = 0;

        const env = try lmdb.Environment.init(@ptrCast(db_path.ptr), .{
            .max_dbs = 2,
            .map_size = 1 << 30,
            .no_sync = true,
        });
        errdefer env.deinit();
        const cache = try wantfs.Importer.Cache.init(env);

        self.lmdb_env = env;
        self.import_cache = cache;
        return &self.import_cache.?;
    }

    /// loadfs imports this worktree's directory into a `wantfs.Segment`,
    /// applying the root `.wantignore`. The System's trusted store receives the
    /// imported extents (through `sys.import()`), and the worktree's persistent
    /// import cache, rooted in `.want/local_db`, lets an unchanged tree
    /// re-import without re-reading every file.
    pub fn loadfs(self: *WorkTree, sys: *sysmod.System) !wantfs.Segment {
        const io = sys.io;
        const alloc = sys.alloc;
        const cache = try self.importCache(io);
        const mctx = sys.import();

        var ignore = try wantignore.WantIgnore.load(io, alloc, self.dir);
        defer ignore.deinit(alloc);

        var imp = try wantfs.Importer.init(alloc, io, cache, mctx.wo(), self.dir, ignore.filter());
        return imp.importDir(io, alloc);
    }

    /// watch returns the worktree's inotify watcher, starting it on first use.
    /// The watcher is owned by the worktree and released by `deinit`; a second
    /// call returns the same watcher.
    pub fn watch(self: *WorkTree, io: std.Io, alloc: std.mem.Allocator) !*Watcher {
        if (self.watcher) |w| return w;
        const w = try Watcher.init(io, alloc, self.dir);
        self.watcher = w;
        return w;
    }

    /// logJob appends the job to the worktree's job log.
    pub fn logJob(self: *WorkTree, io: std.Io, jobid: sysmod.FQJobID) !void {
        _ = self;
        _ = io;
        _ = jobid;
        // TODO: append the job id to job_log once the log format is settled.
    }
};

/// gitFilter is the importer filter for a git revision's tree: it excludes the
/// root `.wantignore` file, which is local ignore configuration and never part
/// of the source, so a `build-git` snapshot matches a workspace build's. It
/// consults no parsed pattern set (a revision's `.wantignore` is not applied).
pub fn gitFilter() wantfs.Importer.Filter {
    return wantignore.wantignoreFilter();
}

test "WorkTree.watch starts one watcher" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const wt = try alloc.create(WorkTree);
    defer alloc.destroy(wt);
    wt.init(tmp.dir);
    defer wt.deinit(io);

    const first = try wt.watch(io, alloc);
    const second = try wt.watch(io, alloc);
    try std.testing.expect(first == second);
}

test {
    std.testing.refAllDecls(@This());
}
