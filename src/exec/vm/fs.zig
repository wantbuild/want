//! fs is the host side of the usermode sandbox filesystem: a virtio-fs
//! `Service` (`dnu/svc.virtiofs`) over a lazy `wantfs.Segment` lower layer and
//! a host-directory upper layer.
//!
//! The lower layer is a stored tree; a file is pulled from the store when it is
//! opened, never materialized up front. The upper layer is a fresh host
//! directory under the job scratch: an open checks the upper file first and
//! falls through to the lower, and a write creates (or copies up) the upper
//! file, so writes shadow the snapshot like an overlay. A deletion of a
//! lower-only entry records a whiteout (`.wh.<name>`) in the upper, the
//! overlayfs convention, so later lookups report it missing. The upper is what
//! the sandbox captures as the run's output tree.
//!
//! `Overlay` is the POSIX-shaped core; `Vfs` wraps one as the FUSE `Service`
//! the `virtiofs.Server` calls, translating FUSE node ids to overlay paths.

const std = @import("std");
const svc = @import("dnu/svc");
const virtiofs = svc.virtiofs;
const wantfs = @import("wantfs");
const stores = @import("stores");

/// Errno is the subset of Linux error numbers the overlay reports, as positive
/// values; the FUSE service negates them.
const Errno = struct {
    pub const PERM: i64 = 1;
    pub const NOENT: i64 = 2;
    pub const IO: i64 = 5;
    pub const BADF: i64 = 9;
    pub const NOMEM: i64 = 12;
    pub const ACCES: i64 = 13;
    pub const FAULT: i64 = 14;
    pub const EXIST: i64 = 17;
    pub const NOTDIR: i64 = 20;
    pub const ISDIR: i64 = 21;
    pub const INVAL: i64 = 22;
    pub const NOSPC: i64 = 28;
    pub const ROFS: i64 = 30;
    pub const NAMETOOLONG: i64 = 36;
    pub const NOSYS: i64 = 38;
    pub const NOTEMPTY: i64 = 39;
    pub const RANGE: i64 = 34;
    pub const OPNOTSUPP: i64 = 95;
};

/// O is the Linux `open` flag bits the overlay interprets.
const O = struct {
    pub const ACCMODE: u32 = 3;
    pub const RDONLY: u32 = 0;
    pub const WRONLY: u32 = 1;
    pub const RDWR: u32 = 2;
    pub const CREAT: u32 = 0o100;
    pub const DIRECTORY: u32 = 0o200000;
    pub const TRUNC: u32 = 0o1000;
    pub const APPEND: u32 = 0o2000;
};

/// Kind is the generic file type a `Stat` reports.
const Kind = enum(u8) {
    regular = 0,
    directory = 1,
    symlink = 2,
    char_device = 3,
    block_device = 4,
    fifo = 5,
    socket = 6,
    _,
};

/// Stat is the generic metadata the overlay reports.
pub const Stat = extern struct {
    kind: u8 = @backingInt(Kind.regular),
    reserved: [3]u8 = @splat(0),
    mode: u32 = 0o100644,
    nlink: u32 = 1,
    uid: u32 = 0,
    gid: u32 = 0,
    size: u64 = 0,
    ino: u64 = 0,
    atime: i64 = 0,
    mtime: i64 = 0,
    ctime: i64 = 0,
};

/// at_fdcwd resolves a path against the overlay's working directory, matching
/// the Linux constant.
const at_fdcwd: i64 = -100;

/// whiteout_prefix names the marker a deletion leaves in the upper layer. It
/// matches overlayfs so the convention is familiar.
const whiteout_prefix = ".wh.";


/// Overlay serves one filesystem root: an optional read-only stored tree and an
/// optional writable host directory shadowing it.
pub const Overlay = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    ro: stores.RO,
    /// lower is the read-only stored tree, or null for an empty root.
    lower: ?wantfs.Segment = null,
    /// upper is the writable host directory shadowing `lower`, or null for a
    /// read-only root. It is created by the caller and captured by it.
    upper: ?std.Io.Dir = null,
    /// read_only refuses every mutation. A host directory served as the upper
    /// (a `port`) can be exposed read-only this way.
    read_only: bool = false,
    /// cwd is the guest's working directory, an absolute normalized path.
    cwd: std.ArrayListUnmanaged(u8) = .empty,
    /// fds maps the synthetic descriptors `open` hands out to their state.
    fds: std.AutoHashMapUnmanaged(i64, Fd) = .empty,
    /// next_fd starts at 3 so the descriptors the guest sees never collide
    /// with its standard streams.
    next_fd: i64 = 3,

    /// Fd is one open file: either a host upper file or a lazy handle on the
    /// lower layer, plus the read/write cursor.
    pub const Fd = struct {
        host: ?std.Io.File = null,
        /// lower_file is the open lower-layer file when the path exists only
        /// in the lower layer. It reads bytes on demand instead of pulling the
        /// whole file on open, so a multi-hundred-MiB file opens instantly and
        /// the host never needs that much scratch memory. Owned by the
        /// overlay's allocator, closed on close.
        lower_file: ?wantfs.File = null,
        offset: u64 = 0,
        writable: bool = false,
        /// dir marks a descriptor on a directory opened for reading, so
        /// getdents can list it. A directory has no host or lower file.
        dir: bool = false,
        /// path is the normalized absolute path the descriptor was opened on.
        /// It is filled in by `fdFor`; the default is only a placeholder so
        /// callers can build the rest of the descriptor without it.
        path: []u8 = &.{},
        /// lock serializes operations on this handle that touch mutable state:
        /// the lower `wantfs.File`'s one-extent cache and the sequential
        /// cursor. Positional host reads and writes do not need it.
        lock: std.Io.Mutex = .init,
    };

    /// init wraps `lower` and `upper`. At least one must be non-null.
    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        ro: stores.RO,
        lower: ?wantfs.Segment,
        upper: ?std.Io.Dir,
    ) !Overlay {
        var self = Overlay{ .alloc = alloc, .io = io, .ro = ro, .lower = lower, .upper = upper };
        try self.cwd.append(alloc, '/');
        return self;
    }

    /// deinit closes every descriptor and frees the cursor state. The lower and
    /// upper themselves are owned by the caller.
    pub fn deinit(self: *Overlay) void {
        var it = self.fds.valueIterator();
        while (it.next()) |f| self.freeFd(f);
        self.fds.deinit(self.alloc);
        self.cwd.deinit(self.alloc);
    }

    fn ov(ud: ?*anyopaque) *Overlay {
        return @ptrCast(@alignCast(ud.?));
    }

    // -- paths ---------------------------------------------------------------

    /// resolve turns `path` (relative to cwd or absolute) into an absolute,
    /// normalized host-path string. It never touches the host.
    fn resolve(self: *Overlay, path: []const u8) ![]u8 {
        return std.fs.path.resolve(self.alloc, &.{ self.cwd.items, path });
    }

    /// resolveAt resolves `path` against the directory `dirfd` names, or the
    /// working directory for AT_FDCWD. It is resolve with a base descriptor.
    fn resolveAt(self: *Overlay, dirfd: i64, path: []const u8) ![]u8 {
        if (dirfd == at_fdcwd or dirfd == 0) return self.resolve(path);
        const base = if (self.fds.get(dirfd)) |f| f.path else self.cwd.items;
        return std.fs.path.resolve(self.alloc, &.{ base, path });
    }

    /// relOf strips the leading slash from an absolute path. "/" maps to "".
    fn relOf(abs: []const u8) []const u8 {
        return if (abs.len <= 1) "" else abs[1..];
    }

    /// whiteoutRel is the `.wh.<name>` marker path for `abs`.
    fn whiteoutRel(alloc: std.mem.Allocator, abs: []const u8) ![]u8 {
        const parent = std.fs.path.dirname(abs) orelse "/";
        const base = std.fs.path.basename(abs);
        return std.fmt.allocPrint(alloc, "{s}/{s}{s}", .{ parent, whiteout_prefix, base });
    }

    /// hasWhiteout reports whether the upper layer hides `abs`.
    fn hasWhiteout(self: *Overlay, abs: []const u8) bool {
        // The root has no parent to hold a whiteout, and whiteoutRel would
        // build a malformed path for it.
        if (abs.len <= 1) return false;
        const upper = self.upper orelse return false;
        const wh = whiteoutRel(self.alloc, abs) catch return false;
        defer self.alloc.free(wh);
        _ = upper.statFile(self.io, relOf(wh), .{}) catch return false;
        return true;
    }

    // -- lower layer ---------------------------------------------------------

    /// lowerRead pulls the bytes of `rel` from the lower layer, or null when it
    /// is absent or a directory.
    fn lowerRead(self: *Overlay, rel: []const u8) !?[]u8 {
        const seg = self.lower orelse return null;
        return wantfs.readFileAlloc(self.io, self.alloc, self.ro, seg, rel) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }

    /// lowerChildSpan writes the half-open path span covering every path
    /// strictly under `rel` (`rel/...`) into `scratch` and returns it. Paths
    /// are byte ordered, so the bounds are `rel/` and `rel0` (`/` plus one).
    /// `PathSpan.unit` names only the exact path, so it cannot see a directory
    /// (which has no info entry of its own); this is the span to list one. The
    /// returned span borrows `scratch`, which must outlive its iterator.
    fn lowerChildSpan(rel: []const u8, scratch: []u8) ?wantfs.Iter.PathSpan {
        const n = rel.len + 1;
        if (scratch.len < 2 * n) return null;
        @memcpy(scratch[0..rel.len], rel);
        scratch[rel.len] = '/';
        @memcpy(scratch[n .. n + rel.len], rel);
        scratch[n + rel.len] = '0';
        return wantfs.Iter.PathSpan.initGtLteq(scratch[0..n], scratch[n .. 2 * n]);
    }

    /// isDir reports whether `rel` names a directory in either layer. The root
    /// is always a directory, an upper stat gives the kind directly, and a
    /// lower directory is one with children.
    fn isDir(self: *Overlay, rel: []const u8) bool {
        if (rel.len == 0) return true;
        if (self.upper) |upper| {
            if (upper.statFile(self.io, rel, .{})) |st| {
                return st.kind == .directory;
            } else |_| {}
        }
        return self.lowerIsDir(rel);
    }

    /// lowerIsDir reports whether `rel` names a directory in the lower layer:
    /// some path exists strictly under it. The root is always a directory, and
    /// a file (which carries an info entry at `rel`) has no children.
    fn lowerIsDir(self: *Overlay, rel: []const u8) bool {
        const seg = self.lower orelse return false;
        if (rel.len == 0) return true;
        var scratch: [520]u8 = undefined;
        const span = lowerChildSpan(rel, &scratch) orelse return false;
        var it = wantfs.Iter.init(self.io, self.alloc, self.ro, seg, span) catch return false;
        defer it.deinit();
        return (it.next(self.io) catch null) != null;
    }

    // -- upper layer ---------------------------------------------------------

    fn openUpper(self: *Overlay, rel: []const u8, read_mode: bool, write_mode: bool, trunc: bool, create: bool) !?std.Io.File {
        const upper = self.upper orelse return null;
        const mode: std.Io.Dir.OpenFileOptions.Mode = if (read_mode and write_mode) .read_write else if (write_mode) .write_only else .read_only;
        const host = upper.openFile(self.io, rel, .{ .mode = mode }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                if (!create) return null;
                return try self.createUpper(rel, read_mode);
            },
            else => return err,
        };
        if (write_mode and trunc) try host.setLength(self.io, 0);
        return host;
    }

    fn createUpper(self: *Overlay, rel: []const u8, read_mode: bool) !std.Io.File {
        const upper = self.upper.?;
        if (std.fs.path.dirname(rel)) |parent| {
            upper.createDirPath(self.io, parent) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
        }
        return upper.createFile(self.io, rel, .{ .read = read_mode, .truncate = true });
    }

    /// copyUp creates the upper file for `rel` and fills it with `data`.
    fn copyUp(self: *Overlay, rel: []const u8, data: []const u8, trunc: bool) !std.Io.File {
        const host = try self.createUpper(rel, true);
        errdefer host.close(self.io);
        if (!trunc and data.len > 0) try host.writePositionalAll(self.io, data, 0);
        return host;
    }

    fn addFd(self: *Overlay, fd: Fd) !i64 {
        const n = self.next_fd;
        self.next_fd += 1;
        try self.fds.put(self.alloc, n, fd);
        return n;
    }

    fn freeFd(self: *Overlay, f: *Fd) void {
        if (f.host) |host| host.close(self.io);
        if (f.lower_file) |*lf| lf.close(self.alloc);
        self.alloc.free(f.path);
    }

    // -- path entry points ---------------------------------------------------

    fn openFn(ud: ?*anyopaque, io: std.Io, dirfd: i64, path: []const u8, flags: u32) i64 {
        const self = ov(ud);
        const abs = self.resolveAt(dirfd, path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        if (abs.len == 0) return -Errno.NOENT;
        const rel = relOf(abs);
        if (rel.len == 0) return -Errno.ISDIR;

        const read_mode = flags & O.ACCMODE != O.WRONLY;
        const write_mode = flags & O.ACCMODE != O.RDONLY;
        if (self.read_only and write_mode) return -Errno.ROFS;
        const create = flags & O.CREAT != 0;
        const trunc = flags & O.TRUNC != 0;

        // Handle upper directories explicitly so openUpper never treats a
        // directory as an error. Lower files are opened before the more
        // expensive implicit-directory probe below.
        if (self.upper) |upper| {
            if (upper.statFile(io, rel, .{ .follow_symlinks = false })) |st| {
                if (st.kind == .directory) {
                    if (write_mode) return -Errno.ISDIR;
                    return self.fdFor(io, abs, .{ .dir = true, .writable = false });
                }
            } else |_| {}
        }

        if (self.upper != null) {
            const host = self.openUpper(rel, read_mode, write_mode, trunc, create) catch |err| return openErrno(err);
            if (host) |h| {
                const off: u64 = if (flags & O.APPEND != 0) hostSize(io, h) else 0;
                return self.fdFor(io, abs, .{ .host = h, .offset = off, .writable = write_mode });
            }
        }
        // A read opens the exact lower file first. Only a failed file open
        // needs the child-span probe for an implicit lower directory.
        if (!write_mode) {
            const seg = self.lower orelse return -Errno.NOENT;
            const lower_file = wantfs.File.open(io, self.alloc, self.ro, seg, rel) catch {
                if (self.isDir(rel)) return self.fdFor(io, abs, .{ .dir = true, .writable = false });
                return -Errno.NOENT;
            };
            return self.fdFor(io, abs, .{ .lower_file = lower_file, .writable = false });
        }
        // A whiteout hides the lower entry but not an upper file (handled
        // above), so check it only before falling through to the lower.
        if (self.hasWhiteout(abs)) return -Errno.NOENT;
        if (self.isDir(rel)) return -Errno.ISDIR;
        // The upper has no file: fall through to the lower layer.
        if (write_mode) {
            // A write has to copy the lower file up, so it needs the bytes.
            const lower = (self.lowerRead(rel) catch |err| switch (err) {
                error.OutOfMemory => return -Errno.NOSPC,
            }) orelse {
                if (self.lowerIsDir(rel)) return -Errno.ISDIR;
                return -Errno.NOENT;
            };
            defer self.alloc.free(lower);
            if (self.upper == null) return -Errno.ROFS;
            const host = self.copyUp(rel, lower, trunc) catch |err| return openErrno(err);
            const off: u64 = if (flags & O.APPEND != 0) hostSize(io, host) else 0;
            return self.fdFor(io, abs, .{ .host = host, .offset = off, .writable = true });
        }
        return -Errno.INVAL;
    }

    fn closeFn(ud: ?*anyopaque, io: std.Io, fd: i64) i64 {
        _ = io;
        const self = ov(ud);
        var f = self.fds.fetchRemove(fd) orelse return -Errno.BADF;
        self.freeFd(&f.value);
        return 0;
    }

    fn readFn(ud: ?*anyopaque, io: std.Io, fd: i64, buf: []u8) i64 {
        const self = ov(ud);
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        const n = readAt(self, io, f, buf, f.offset);
        if (n < 0) return n;
        f.offset += @intCast(n);
        return n;
    }

    fn preadFn(ud: ?*anyopaque, io: std.Io, fd: i64, buf: []u8, offset: u64) i64 {
        const self = ov(ud);
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        return readAt(self, io, f, buf, offset);
    }

    fn writeFn(ud: ?*anyopaque, io: std.Io, fd: i64, bytes: []const u8) i64 {
        const self = ov(ud);
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        const n = writeAt(self, io, f, bytes, f.offset);
        if (n < 0) return n;
        f.offset += @intCast(n);
        return n;
    }

    fn pwriteFn(ud: ?*anyopaque, io: std.Io, fd: i64, bytes: []const u8, offset: u64) i64 {
        const self = ov(ud);
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        return writeAt(self, io, f, bytes, offset);
    }

    fn lseekFn(ud: ?*anyopaque, io: std.Io, fd: i64, offset: i64, whence: u32) i64 {
        const self = ov(ud);
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        f.lock.lockUncancelable(io);
        defer f.lock.unlock(io);
        const len: i64 = if (f.dir) 0 else if (f.host) |h| @intCast((h.stat(io) catch return -Errno.IO).size) else if (f.lower_file) |*lf| @intCast(lf.size()) else 0;
        const base: i64 = switch (whence) {
            0 => 0,
            1 => @intCast(f.offset),
            2 => len,
            else => return -Errno.INVAL,
        };
        const next = base + offset;
        if (next < 0) return -Errno.INVAL;
        f.offset = @intCast(next);
        return next;
    }

    fn fstatFn(ud: ?*anyopaque, io: std.Io, fd: i64, out: *Stat) i64 {
        const self = ov(ud);
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        if (f.host) |h| {
            out.* = statFromHost(h.stat(io) catch return -Errno.IO);
            return 0;
        }
        if (f.dir) {
            out.* = .{ .kind = @backingInt(Kind.directory), .mode = 0o040755 };
            return 0;
        }
        if (f.lower_file) |*lf| {
            out.* = .{ .kind = @backingInt(Kind.regular), .mode = lf.mode(), .size = lf.size() };
            return 0;
        }
        return -Errno.BADF;
    }

    fn statFn(ud: ?*anyopaque, io: std.Io, dirfd: i64, path: []const u8, out: *Stat) i64 {
        const self = ov(ud);
        const abs = self.resolveAt(dirfd, path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        const rel = relOf(abs);
        // The root is always a directory. Checking it before the lower lookup
        // matters: a file lookup on the root walks the whole stored tree, and
        // a guest that stats "/" first would otherwise stall for minutes.
        if (rel.len == 0) {
            out.* = .{ .kind = @backingInt(Kind.directory), .mode = 0o040755 };
            return 0;
        }
        if (self.upper) |upper| {
            if (upper.statFile(io, rel, .{ .follow_symlinks = false })) |st| {
                out.* = statFromHost(st);
                return 0;
            } else |err| switch (err) {
                error.FileNotFound, error.NotDir => {},
                else => return -Errno.IO,
            }
        }
        // A whiteout hides a lower entry but must never shadow an upper file:
        // a stale marker left beside a re-created file is ignored.
        if (self.hasWhiteout(abs)) return -Errno.NOENT;
        // Files are the common case. Open their exact info entry first rather
        // than paying for a child-span probe and then a second index descent.
        // Only an implicit lower directory (one with no info entry of its own)
        // needs the child probe.
        if (self.lower) |seg| {
            if (wantfs.File.open(io, self.alloc, self.ro, seg, rel)) |file_const| {
                var file = file_const;
                defer file.close(self.alloc);
                const mode = file.mode();
                const kind: Kind = switch (mode & 0o170000) {
                    0o120000 => .symlink,
                    0o040000 => .directory,
                    0o010000 => .fifo,
                    0o020000 => .char_device,
                    0o060000 => .block_device,
                    0o140000 => .socket,
                    else => .regular,
                };
                out.* = .{ .kind = @backingInt(kind), .mode = mode, .size = file.size() };
                return 0;
            } else |_| {}
        }
        if (self.lowerIsDir(rel)) {
            out.* = .{ .kind = @backingInt(Kind.directory), .mode = 0o040755 };
            return 0;
        }
        return -Errno.NOENT;
    }

    fn getdentsFn(ud: ?*anyopaque, io: std.Io, fd: i64, buf: []u8) i64 {
        const self = ov(ud);
        const f = self.fds.get(fd) orelse return -Errno.BADF;

        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            for (names.items) |n| self.alloc.free(n);
            names.deinit(self.alloc);
        }
        self.collectNames(io, f.path, &names) catch return -Errno.NOSPC;

        var off: usize = 0;
        for (names.items) |name| {
            const reclen = std.mem.alignForward(usize, 19 + name.len + 1, 8);
            if (off + reclen > buf.len) break;
            const rec = buf[off..][0..reclen];
            @memset(rec, 0);
            std.mem.writeInt(u64, rec[0..8], 1, .little); // d_ino
            std.mem.writeInt(i64, rec[8..16], 0, .little); // d_off
            std.mem.writeInt(u16, rec[16..18], @intCast(reclen), .little);
            rec[18] = 0; // DT_UNKNOWN
            @memcpy(rec[19..][0..name.len], name);
            off += reclen;
        }
        return @intCast(off);
    }

    /// collectNames appends the names of `abs`'s children (deduplicated,
    /// whiteouts folded) to `names`, each owned by the overlay's allocator.
    fn collectNames(self: *Overlay, io: std.Io, abs: []const u8, names: *std.ArrayListUnmanaged([]const u8)) !void {
        const rel = relOf(abs);
        if (self.upper) |upper| {
            if (upper.openDir(io, if (rel.len == 0) "." else rel, .{ .iterate = true })) |dir| {
                defer dir.close(io);
                var it = dir.iterate();
                while (it.next(io) catch null) |entry| {
                    if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
                    if (std.mem.startsWith(u8, entry.name, whiteout_prefix)) continue;
                    _ = try self.pushName(names, entry.name);
                }
            } else |_| {}
        }
        if (self.lower != null) {
            try self.pushLowerChildren(io, names, rel);
        }
    }

    /// pushName deduplicates a child name and returns its owned copy when it
    /// was newly inserted, or null when an earlier layer already supplied it.
    fn pushName(self: *Overlay, names: *std.ArrayListUnmanaged([]const u8), name: []const u8) !?[]const u8 {
        for (names.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return null;
        }
        const owned = try self.alloc.dupe(u8, name);
        try names.append(self.alloc, owned);
        return owned;
    }

    fn pushLowerChildren(self: *Overlay, io: std.Io, names: *std.ArrayListUnmanaged([]const u8), rel: []const u8) !void {
        const seg = self.lower.?;
        var scratch: [520]u8 = undefined;
        const span: wantfs.Iter.PathSpan = if (rel.len == 0) .{} else (lowerChildSpan(rel, &scratch) orelse return);
        var it = try wantfs.Iter.init(io, self.alloc, self.ro, seg, span);
        defer it.deinit();
        while (try it.next(io)) |entry| {
            const p = entry.key.path;
            const rest = if (rel.len == 0) p else blk: {
                if (p.len <= rel.len or p[rel.len] != '/') continue;
                break :blk p[rel.len + 1 ..];
            };
            if (rest.len == 0) continue;
            const child = if (std.mem.indexOfScalar(u8, rest, '/')) |i| rest[0..i] else rest;
            _ = try self.pushName(names, child);
        }
    }

    fn mkdirFn(ud: ?*anyopaque, io: std.Io, dirfd: i64, path: []const u8, mode: u32) i64 {
        const self = ov(ud);
        if (self.read_only) return -Errno.ROFS;
        const upper = self.upper orelse return -Errno.ROFS;
        const abs = self.resolveAt(dirfd, path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        if (self.hasWhiteout(abs)) {
            self.removeWhiteout(abs);
        }
        // Create missing parents too: a guest that writes a nested cache path
        // under /tmp has no way to make /tmp itself first.
        upper.createDirPath(io, relOf(abs)) catch |err| return openErrno(err);
        upper.setFilePermissions(io, relOf(abs), .fromMode(mode & 0o7777), .{}) catch |err| switch (err) {
            // Some filesystems reject chmod on a directory we just made; the
            // directory exists with default permissions, which is enough.
            error.AccessDenied => {},
            else => return openErrno(err),
        };
        return 0;
    }

    /// setModeFn applies a chmod to `path`, copying the file up from the lower
    /// layer first when it lives only there. The guest sets modes through FUSE
    /// SETATTR/CREATE/MKDIR, and the captured output must keep them, so the
    /// upper's permission bits have to track the guest's.
    fn setModeFn(ud: ?*anyopaque, io: std.Io, dirfd: i64, path: []const u8, mode: u32) i64 {
        const self = ov(ud);
        if (self.read_only) return -Errno.ROFS;
        const upper = self.upper orelse return -Errno.ROFS;
        const abs = self.resolveAt(dirfd, path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        const rel = relOf(abs);
        if (rel.len == 0) return 0;
        upper.setFilePermissions(io, rel, .fromMode(mode & 0o7777), .{}) catch |err| switch (err) {
            error.FileNotFound => {
                if (self.lowerIsDir(rel)) {
                    upper.createDirPath(io, rel) catch |e| return openErrno(e);
                } else if ((self.lowerRead(rel) catch null)) |bytes| {
                    defer self.alloc.free(bytes);
                    const h = self.copyUp(rel, bytes, true) catch |e| return openErrno(e);
                    h.close(io);
                } else return -Errno.NOENT;
                upper.setFilePermissions(io, rel, .fromMode(mode & 0o7777), .{}) catch |e| return openErrno(e);
            },
            else => return openErrno(err),
        };
        return 0;
    }

    fn symlinkFn(ud: ?*anyopaque, io: std.Io, dirfd: i64, target: []const u8, path: []const u8) i64 {
        const self = ov(ud);
        if (self.read_only) return -Errno.ROFS;
        const upper = self.upper orelse return -Errno.ROFS;
        const abs = self.resolveAt(dirfd, path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        if (self.hasWhiteout(abs)) self.removeWhiteout(abs);
        if (std.fs.path.dirname(relOf(abs))) |parent| {
            upper.createDirPath(io, parent) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return openErrno(err),
            };
        }
        upper.symLink(io, target, relOf(abs), .{}) catch |err| return openErrno(err);
        return 0;
    }

    /// linkFn creates `new` as a hard link to the upper file `old`, copying
    /// `old` up from the lower layer first when it lives only there.
    fn linkFn(ud: ?*anyopaque, io: std.Io, old: []const u8, new: []const u8) i64 {
        const self = ov(ud);
        if (self.read_only) return -Errno.ROFS;
        const upper = self.upper orelse return -Errno.ROFS;
        const old_abs = self.resolve(old) catch return -Errno.NOMEM;
        defer self.alloc.free(old_abs);
        const new_abs = self.resolve(new) catch return -Errno.NOMEM;
        defer self.alloc.free(new_abs);
        const old_rel = relOf(old_abs);
        const new_rel = relOf(new_abs);
        if (std.fs.path.dirname(new_rel)) |parent| {
            upper.createDirPath(io, parent) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return openErrno(err),
            };
        }
        upper.hardLink(old_rel, upper, new_rel, io, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                if ((self.lowerRead(old_rel) catch null)) |bytes| {
                    defer self.alloc.free(bytes);
                    const h = self.copyUp(old_rel, bytes, true) catch |e| return openErrno(e);
                    h.close(io);
                    upper.hardLink(old_rel, upper, new_rel, io, .{}) catch |e| return openErrno(e);
                } else return -Errno.NOENT;
            },
            else => return openErrno(err),
        };
        return 0;
    }

    fn unlinkFn(ud: ?*anyopaque, io: std.Io, dirfd: i64, path: []const u8) i64 {
        const self = ov(ud);
        if (self.read_only) return -Errno.ROFS;
        const upper = self.upper orelse return -Errno.ROFS;
        const abs = self.resolveAt(dirfd, path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        const rel = relOf(abs);
        upper.deleteFile(io, rel) catch |err| switch (err) {
            error.FileNotFound => {
                if ((self.lowerRead(rel) catch null)) |bytes| {
                    self.alloc.free(bytes);
                    return self.addWhiteout(abs);
                }
                return -Errno.NOENT;
            },
            else => return openErrno(err),
        };
        return 0;
    }

    fn rmdirFn(ud: ?*anyopaque, io: std.Io, dirfd: i64, path: []const u8) i64 {
        const self = ov(ud);
        if (self.read_only) return -Errno.ROFS;
        const upper = self.upper orelse return -Errno.ROFS;
        const abs = self.resolveAt(dirfd, path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        upper.deleteDir(io, relOf(abs)) catch |err| switch (err) {
            error.FileNotFound => {
                if (self.lowerIsDir(relOf(abs))) return self.addWhiteout(abs);
                return -Errno.NOENT;
            },
            error.DirNotEmpty => {
                // The guest is removing the whole directory (its recursive
                // remove has already unlinked the visible children; only
                // whiteout markers remain). Drop the overlay's upper subtree
                // and hide any lower directory behind a whiteout, so rmdir
                // never leaves a partially deleted overlay behind.
                const rel = relOf(abs);
                upper.deleteTree(io, rel) catch {};
                if (self.lowerIsDir(rel)) _ = self.addWhiteout(abs);
            },
            else => return openErrno(err),
        };
        return 0;
    }

    fn renameFn(ud: ?*anyopaque, io: std.Io, old: []const u8, new: []const u8) i64 {
        const self = ov(ud);
        if (self.read_only) return -Errno.ROFS;
        const upper = self.upper orelse return -Errno.ROFS;
        const old_abs = self.resolve(old) catch return -Errno.NOMEM;
        defer self.alloc.free(old_abs);
        const new_abs = self.resolve(new) catch return -Errno.NOMEM;
        defer self.alloc.free(new_abs);
        const old_rel = relOf(old_abs);
        const new_rel = relOf(new_abs);

        // A lower-only source is copied up so the rename can move it.
        if (upper.statFile(io, old_rel, .{ .follow_symlinks = false })) |_| {} else |_| {
            if ((self.lowerRead(old_rel) catch null)) |bytes| {
                defer self.alloc.free(bytes);
                const host = self.copyUp(old_rel, bytes, false) catch |err| return openErrno(err);
                host.close(io);
            } else {
                return -Errno.NOENT;
            }
        }
        // Renaming into a directory that exists only in the lower layer
        // otherwise fails with ENOENT in the upper. Materialize just the
        // destination's ancestry; the directory's contents stay lazy.
        if (std.fs.path.dirname(new_rel)) |parent| {
            upper.createDirPath(io, parent) catch |err| return openErrno(err);
        }
        upper.rename(old_rel, upper, new_rel, io) catch |err| return openErrno(err);
        return 0;
    }

    fn readlinkFn(ud: ?*anyopaque, io: std.Io, dirfd: i64, path: []const u8, buf: []u8) i64 {
        const self = ov(ud);
        const abs = self.resolveAt(dirfd, path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        // A symlink may live in either layer: the guest's own writes land in
        // the upper, a snapshot's symlinks (e.g. Alpine's /bin -> usr/bin) in
        // the lower. Try the upper, then read the lower file's bytes.
        if (self.upper) |upper| {
            if (upper.readLink(io, relOf(abs), buf)) |n| return @intCast(n) else |err| switch (err) {
                error.NotLink, error.FileNotFound => {},
                else => return -Errno.IO,
            }
        }
        if (self.lower != null) {
            const data = (self.lowerRead(relOf(abs)) catch null) orelse return -Errno.INVAL;
            defer self.alloc.free(data);
            const n = @min(data.len, buf.len);
            @memcpy(buf[0..n], data[0..n]);
            return @intCast(n);
        }
        return -Errno.INVAL;
    }

    fn truncateFn(ud: ?*anyopaque, io: std.Io, dirfd: i64, path: []const u8, len: u64) i64 {
        const self = ov(ud);
        if (self.read_only) return -Errno.ROFS;
        const upper = self.upper orelse return -Errno.ROFS;
        const abs = self.resolveAt(dirfd, path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        const rel = relOf(abs);
        const host = self.openUpper(rel, true, true, false, false) catch |err| return openErrno(err);
        if (host) |h| {
            h.setLength(io, len) catch {
                h.close(io);
                return -Errno.IO;
            };
            h.close(io);
            return 0;
        }
        if ((self.lowerRead(rel) catch null)) |bytes| {
            defer self.alloc.free(bytes);
            const up = self.copyUp(rel, bytes, true) catch |err| return openErrno(err);
            up.setLength(io, len) catch {
                up.close(io);
                return -Errno.IO;
            };
            up.close(io);
            return 0;
        }
        _ = upper;
        return -Errno.NOENT;
    }

    fn ftruncateFn(ud: ?*anyopaque, io: std.Io, fd: i64, len: u64) i64 {
        const self = ov(ud);
        const f = self.fds.get(fd) orelse return -Errno.BADF;
        const host = f.host orelse return -Errno.BADF;
        host.setLength(io, len) catch return -Errno.IO;
        return 0;
    }

    fn accessFn(ud: ?*anyopaque, io: std.Io, dirfd: i64, path: []const u8, mode: u32) i64 {
        _ = mode;
        const self = ov(ud);
        const abs = self.resolveAt(dirfd, path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        if (self.hasWhiteout(abs)) return -Errno.NOENT;
        const rel = relOf(abs);
        if (self.upper) |upper| {
            _ = upper.statFile(io, rel, .{}) catch {};
        }
        if ((self.lowerRead(rel) catch null)) |bytes| {
            self.alloc.free(bytes);
            return 0;
        }
        if (self.lowerIsDir(rel)) return 0;
        if (self.upper) |upper| {
            if (upper.statFile(io, rel, .{})) |_| return 0 else |_| {}
        }
        return -Errno.NOENT;
    }

    // -- small helpers -------------------------------------------------------

    fn fdFor(self: *Overlay, io: std.Io, abs: []const u8, fd: Fd) i64 {
        _ = io;
        var copy = fd;
        copy.path = self.alloc.dupe(u8, abs) catch return -Errno.NOSPC;
        const n = self.addFd(copy) catch {
            self.alloc.free(copy.path);
            if (copy.host) |h| h.close(self.io);
            if (copy.lower_file) |*lf| lf.close(self.alloc);
            return -Errno.NOSPC;
        };
        return n;
    }

    fn addWhiteout(self: *Overlay, abs: []const u8) i64 {
        const upper = self.upper.?;
        const wh = whiteoutRel(self.alloc, abs) catch return -Errno.NOSPC;
        defer self.alloc.free(wh);
        const rel = relOf(wh);
        if (std.fs.path.dirname(rel)) |parent| {
            upper.createDirPath(self.io, parent) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return openErrno(err),
            };
        }
        const host = upper.createFile(self.io, rel, .{ .truncate = true }) catch |err| return openErrno(err);
        host.close(self.io);
        return 0;
    }

    fn removeWhiteout(self: *Overlay, abs: []const u8) void {
        const upper = self.upper orelse return;
        const wh = whiteoutRel(self.alloc, abs) catch return;
        defer self.alloc.free(wh);
        upper.deleteFile(self.io, relOf(wh)) catch {};
    }

    fn readAt(self: *Overlay, io: std.Io, f: *Fd, buf: []u8, offset: u64) i64 {
        if (f.dir) return -Errno.ISDIR;
        if (f.host) |h| {
            const n = h.readPositionalAll(io, buf, offset) catch return -Errno.IO;
            return @intCast(n);
        }
        if (f.lower_file) |*lf| {
            // The lower file keeps a one-extent cache, so two reads on the same
            // handle must not overlap; reads on different handles can.
            f.lock.lockUncancelable(io);
            defer f.lock.unlock(io);
            const n = lf.read(io, self.alloc, self.ro, offset, buf) catch return -Errno.IO;
            return @intCast(n);
        }
        return -Errno.BADF;
    }

    fn writeAt(self: *Overlay, io: std.Io, f: *Fd, bytes: []const u8, offset: u64) i64 {
        _ = self;
        if (!f.writable) return -Errno.BADF;
        const h = f.host orelse return -Errno.BADF;
        h.writePositionalAll(io, bytes, offset) catch return -Errno.IO;
        return @intCast(bytes.len);
    }

    // -- public path operations ------------------------------------------------
    //
    // The machine-mode virtio-fs backend (`vhost_fs.zig`) drives the same
    // overlay core through these wrappers, which resolve paths against the
    // overlay root rather than a guest cwd.

    pub fn statRel(self: *Overlay, rel: []const u8, out: *Stat) i32 {
        return @intCast(statFn(self, self.io, at_fdcwd, rel, out));
    }
    pub fn openRel(self: *Overlay, rel: []const u8, flags: u32) i64 {
        return openFn(self, self.io, at_fdcwd, rel, flags);
    }
    pub fn closeRel(self: *Overlay, fd: i64) i64 {
        return closeFn(self, self.io, fd);
    }
    pub fn readRel(self: *Overlay, fd: i64, buf: []u8, offset: u64) i64 {
        return preadFn(self, self.io, fd, buf, offset);
    }
    pub fn writeRel(self: *Overlay, fd: i64, bytes: []const u8, offset: u64) i64 {
        return pwriteFn(self, self.io, fd, bytes, offset);
    }
    /// lseekRel resolves a descriptor offset against the start, the current
    /// position, or the end. The open handle carries the position, so the
    /// caller can compute SEEK_DATA/SEEK_HOLE itself if it ever needs to.
    pub fn lseekRel(self: *Overlay, fd: i64, offset: i64, whence: u32) i64 {
        return lseekFn(self, self.io, fd, offset, whence);
    }
    /// fsyncRel flushes the descriptor's host file to its backing store. A
    /// lower-only (read-only) descriptor has nothing to flush.
    pub fn fsyncRel(self: *Overlay, fd: i64) i64 {
        const f = self.fds.get(fd) orelse return -Errno.BADF;
        if (f.host) |h| h.sync(self.io) catch return -Errno.IO;
        return 0;
    }
    /// fallocateRel extends the descriptor's host file to `offset + length`
    /// (mode 0). Hole punching and collapse modes are not supported; the
    /// caller maps the returned `OPNOTSUPP` to the guest.
    pub fn fallocateRel(self: *Overlay, fd: i64, offset: u64, length: u64, mode: u32) i64 {
        if (mode != 0) return -Errno.OPNOTSUPP;
        const f = self.fds.get(fd) orelse return -Errno.BADF;
        if (!f.writable) return -Errno.BADF;
        const h = f.host orelse return -Errno.BADF;
        const end = offset + length;
        const cur: u64 = @intCast((h.stat(self.io) catch return -Errno.IO).size);
        if (end > cur) h.setLength(self.io, end) catch return -Errno.IO;
        return 0;
    }
    pub fn fstatRel(self: *Overlay, fd: i64, out: *Stat) i64 {
        return fstatFn(self, self.io, fd, out);
    }
    /// listRel appends the (deduplicated, whiteout-folded) child names of `rel`
    /// to `names`, each owned by the overlay allocator. The caller frees them.
    pub fn listRel(self: *Overlay, rel: []const u8, names: *std.ArrayListUnmanaged([]const u8)) !void {
        const abs = try self.resolve(rel);
        defer self.alloc.free(abs);
        try self.collectNames(self.io, abs, names);
    }

    /// listRelTyped is listRel plus the child kinds already visible to the
    /// upper iterator and lower info records. The returned map borrows the
    /// names in `names`; it must be destroyed before those names are freed.
    pub fn listRelTyped(self: *Overlay, rel: []const u8, names: *std.ArrayListUnmanaged([]const u8), kinds: *std.StringHashMapUnmanaged(u8)) !void {
        const abs = try self.resolve(rel);
        defer self.alloc.free(abs);
        const rel_abs = relOf(abs);
        if (self.upper) |upper| {
            if (upper.openDir(self.io, if (rel_abs.len == 0) "." else rel_abs, .{ .iterate = true })) |dir| {
                defer dir.close(self.io);
                var it = dir.iterate();
                while (it.next(self.io) catch null) |entry| {
                    if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
                    if (std.mem.startsWith(u8, entry.name, whiteout_prefix)) continue;
                    if (try self.pushName(names, entry.name)) |owned| {
                        const kind: u8 = switch (entry.kind) {
                            .directory => @backingInt(Kind.directory),
                            .sym_link => @backingInt(Kind.symlink),
                            .character_device => @backingInt(Kind.char_device),
                            .block_device => @backingInt(Kind.block_device),
                            .named_pipe => @backingInt(Kind.fifo),
                            .unix_domain_socket => @backingInt(Kind.socket),
                            else => @backingInt(Kind.regular),
                        };
                        try kinds.put(self.alloc, owned, kind);
                    }
                }
            } else |_| {}
        }
        if (self.lower == null) return;
        const seg = self.lower.?;
        var scratch: [520]u8 = undefined;
        const span: wantfs.Iter.PathSpan = if (rel_abs.len == 0) .{} else (lowerChildSpan(rel_abs, &scratch) orelse return);
        var it = try wantfs.Iter.init(self.io, self.alloc, self.ro, seg, span);
        defer it.deinit();
        while (try it.next(self.io)) |entry| {
            const p = entry.key.path;
            const rest = if (rel_abs.len == 0) p else blk: {
                if (p.len <= rel_abs.len or p[rel_abs.len] != '/') continue;
                break :blk p[rel_abs.len + 1 ..];
            };
            if (rest.len == 0) continue;
            const child = if (std.mem.indexOfScalar(u8, rest, '/')) |i| rest[0..i] else rest;
            const nested = rest.len != child.len;
            const kind: u8 = if (nested)
                @backingInt(Kind.directory)
            else switch (entry.value) {
                .info => |info| switch (info.mode & 0o170000) {
                    0o120000 => @backingInt(Kind.symlink),
                    0o040000 => @backingInt(Kind.directory),
                    0o010000 => @backingInt(Kind.fifo),
                    0o020000 => @backingInt(Kind.char_device),
                    0o060000 => @backingInt(Kind.block_device),
                    0o140000 => @backingInt(Kind.socket),
                    else => @backingInt(Kind.regular),
                },
                .extent => @backingInt(Kind.regular),
            };
            if (try self.pushName(names, child)) |owned| try kinds.put(self.alloc, owned, kind);
        }
    }
    pub fn mkdirRel(self: *Overlay, rel: []const u8) i32 {
        return @intCast(mkdirFn(self, self.io, at_fdcwd, rel, 0o755));
    }
    pub fn setModeRel(self: *Overlay, rel: []const u8, mode: u32) i32 {
        return @intCast(setModeFn(self, self.io, at_fdcwd, rel, mode));
    }
    pub fn unlinkRel(self: *Overlay, rel: []const u8) i32 {
        return @intCast(unlinkFn(self, self.io, at_fdcwd, rel));
    }
    pub fn rmdirRel(self: *Overlay, rel: []const u8) i32 {
        return @intCast(rmdirFn(self, self.io, at_fdcwd, rel));
    }
    pub fn renameRel(self: *Overlay, old: []const u8, new: []const u8) i32 {
        return @intCast(renameFn(self, self.io, old, new));
    }
    pub fn readlinkRel(self: *Overlay, rel: []const u8, buf: []u8) i64 {
        return readlinkFn(self, self.io, at_fdcwd, rel, buf);
    }
    pub fn truncateRel(self: *Overlay, rel: []const u8, len: u64) i32 {
        return @intCast(truncateFn(self, self.io, at_fdcwd, rel, len));
    }
    pub fn accessRel(self: *Overlay, rel: []const u8) i32 {
        return @intCast(accessFn(self, self.io, at_fdcwd, rel, 0));
    }
    pub fn symlinkRel(self: *Overlay, target: []const u8, rel: []const u8) i32 {
        return @intCast(symlinkFn(self, self.io, at_fdcwd, target, rel));
    }
    pub fn linkRel(self: *Overlay, old_rel: []const u8, new_rel: []const u8) i32 {
        return @intCast(linkFn(self, self.io, old_rel, new_rel));
    }
};

/// Vfs is the virtio-fs `Service` over one `Overlay`: it maps FUSE node ids to
/// overlay paths and forwards each operation. Node ids are assigned on lookup
/// and never reused; the guest caches them, so they must stay valid.
pub const Vfs = struct {
    alloc: std.mem.Allocator,
    overlay: *Overlay,
    /// nodes maps a node id to the absolute path it names; the map owns the
    /// path bytes, and `paths` keys reuse the same slice.
    nodes: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
    /// paths maps an absolute path back to its node id.
    paths: std.StringHashMapUnmanaged(u64) = .empty,
    next_node: u64 = 2,

    pub fn init(alloc: std.mem.Allocator, overlay: *Overlay) !Vfs {
        var self = Vfs{ .alloc = alloc, .overlay = overlay };
        const root = try alloc.dupe(u8, "/");
        errdefer alloc.free(root);
        try self.nodes.put(alloc, virtiofs.root_nodeid, root);
        errdefer self.nodes.deinit(alloc);
        try self.paths.put(alloc, root, virtiofs.root_nodeid);
        return self;
    }

    pub fn deinit(self: *Vfs) void {
        var it = self.nodes.valueIterator();
        while (it.next()) |p| self.alloc.free(p.*);
        self.nodes.deinit(self.alloc);
        self.paths.deinit(self.alloc);
    }

    pub fn service(self: *Vfs) virtiofs.Service {
        return virtiofs.Service.init(self, &vtable);
    }

    fn vfs(ctx: ?*anyopaque) *Vfs {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn nodeFor(self: *Vfs, abs: []const u8) u64 {
        if (self.paths.get(abs)) |id| return id;
        const id = self.next_node;
        self.next_node += 1;
        const key = self.alloc.dupe(u8, abs) catch return virtiofs.root_nodeid;
        self.nodes.put(self.alloc, id, key) catch {
            self.alloc.free(key);
            return virtiofs.root_nodeid;
        };
        self.paths.put(self.alloc, key, id) catch {};
        return id;
    }

    fn childPath(self: *Vfs, parent: u64, name: []const u8) ![]u8 {
        const pp = self.nodes.get(parent) orelse return error.NoEntry;
        if (std.mem.eql(u8, name, ".")) return self.alloc.dupe(u8, pp);
        if (std.mem.eql(u8, name, "..")) {
            const d = std.fs.path.dirname(pp) orelse "/";
            return self.alloc.dupe(u8, if (d.len == 0) "/" else d);
        }
        if (pp.len == 1) return std.fmt.allocPrint(self.alloc, "/{s}", .{name});
        return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ pp, name });
    }

    fn statAbs(self: *Vfs, abs: []const u8, st: *Stat) i32 {
        return @intCast(Overlay.statFn(self.overlay, self.overlay.io, at_fdcwd, abs, st));
    }

    fn attrFor(self: *Vfs, nodeid: u64, abs: []const u8, a: *virtiofs.Attr) i32 {
        var st: Stat = undefined;
        const r = self.statAbs(abs, &st);
        if (r < 0) return r;
        const is_dir = st.mode & 0o170000 == 0o040000;
        a.* = .{
            .ino = nodeid,
            .size = st.size,
            .blocks = (st.size + 511) / 512,
            .mode = st.mode,
            .nlink = if (is_dir) 2 else st.nlink,
            .uid = st.uid,
            .gid = st.gid,
            .blksize = 4096,
        };
        return 0;
    }

    fn entryFor(self: *Vfs, nodeid: u64, abs: []const u8, e: *virtiofs.EntryOut) i32 {
        var a: virtiofs.Attr = .{};
        const r = self.attrFor(nodeid, abs, &a);
        if (r < 0) return r;
        e.* = .{ .nodeid = nodeid, .attr = a };
        return 0;
    }

    fn strLess(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    const vtable = virtiofs.Service.VTable{
        .destroy = destroyFn,
        .lookup = lookupFn,
        .forget = forgetFn,
        .getattr = getattrFn,
        .setattr = setattrFn,
        .readlink = readlinkFn,
        .symlink = symlinkFn,
        .mknod = mknodFn,
        .mkdir = mkdirFn,
        .unlink = unlinkFn,
        .rmdir = rmdirFn,
        .rename = renameFn,
        .link = linkFn,
        .open = openFn,
        .opendir = opendirFn,
        .read = readFn,
        .write = writeFn,
        .readdir = readdirFn,
        .release = releaseFn,
        .releasedir = releasedirFn,
        .flush = flushFn,
        .fsync = fsyncFn,
        .statfs = statfsFn,
        .access = accessFn,
        .create = createFn,
        .lseek = lseekFn,
        .fallocate = fallocateFn,
    };

    fn destroyFn(ctx: ?*anyopaque) i32 {
        _ = ctx;
        return 0;
    }

    fn lookupFn(ctx: ?*anyopaque, parent: u64, name: []const u8, out: *virtiofs.EntryOut) i32 {
        const self = vfs(ctx);
        const abs = self.childPath(parent, name) catch return virtiofs.Errno.noent;
        defer self.alloc.free(abs);
        var st: Stat = undefined;
        if (self.statAbs(abs, &st) < 0) return virtiofs.Errno.noent;
        return self.entryFor(self.nodeFor(abs), abs, out);
    }

    fn forgetFn(ctx: ?*anyopaque, nodeid: u64, nlookup: u64) void {
        _ = ctx;
        _ = nodeid;
        _ = nlookup;
    }

    fn getattrFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.GetattrIn, out: *virtiofs.AttrOut) i32 {
        _ = in;
        const self = vfs(ctx);
        const abs = self.nodes.get(nodeid) orelse return virtiofs.Errno.noent;
        out.* = .{};
        return self.attrFor(nodeid, abs, &out.attr);
    }

    fn setattrFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.SetattrIn, out: *virtiofs.AttrOut) i32 {
        const self = vfs(ctx);
        const abs = self.nodes.get(nodeid) orelse return virtiofs.Errno.noent;
        if (in.valid & virtiofs.Fatr.size != 0) {
            const r = Overlay.truncateFn(self.overlay, self.overlay.io, at_fdcwd, abs, in.size);
            if (r < 0) return @intCast(r);
        }
        out.* = .{};
        return self.attrFor(nodeid, abs, &out.attr);
    }

    fn readlinkFn(ctx: ?*anyopaque, nodeid: u64, out: []u8) i32 {
        const self = vfs(ctx);
        const abs = self.nodes.get(nodeid) orelse return virtiofs.Errno.noent;
        return @intCast(Overlay.readlinkFn(self.overlay, self.overlay.io, at_fdcwd, abs, out));
    }

    fn symlinkFn(ctx: ?*anyopaque, parent: u64, name: []const u8, target: []const u8, out: *virtiofs.EntryOut) i32 {
        _ = ctx;
        _ = parent;
        _ = name;
        _ = target;
        _ = out;
        return virtiofs.Errno.opnotsupp;
    }

    fn mknodFn(ctx: ?*anyopaque, parent: u64, in: *const virtiofs.MknodIn, name: []const u8, out: *virtiofs.EntryOut) i32 {
        _ = ctx;
        _ = parent;
        _ = in;
        _ = name;
        _ = out;
        return virtiofs.Errno.opnotsupp;
    }

    fn mkdirFn(ctx: ?*anyopaque, parent: u64, in: *const virtiofs.MkdirIn, name: []const u8, out: *virtiofs.EntryOut) i32 {
        const self = vfs(ctx);
        const abs = self.childPath(parent, name) catch return virtiofs.Errno.noent;
        defer self.alloc.free(abs);
        const r = Overlay.mkdirFn(self.overlay, self.overlay.io, at_fdcwd, abs, in.mode);
        if (r < 0) return @intCast(r);
        return self.entryFor(self.nodeFor(abs), abs, out);
    }

    fn unlinkFn(ctx: ?*anyopaque, parent: u64, name: []const u8) i32 {
        const self = vfs(ctx);
        const abs = self.childPath(parent, name) catch return virtiofs.Errno.noent;
        defer self.alloc.free(abs);
        return @intCast(Overlay.unlinkFn(self.overlay, self.overlay.io, at_fdcwd, abs));
    }

    fn rmdirFn(ctx: ?*anyopaque, parent: u64, name: []const u8) i32 {
        const self = vfs(ctx);
        const abs = self.childPath(parent, name) catch return virtiofs.Errno.noent;
        defer self.alloc.free(abs);
        return @intCast(Overlay.rmdirFn(self.overlay, self.overlay.io, at_fdcwd, abs));
    }

    fn renameFn(ctx: ?*anyopaque, parent: u64, name: []const u8, newparent: u64, newname: []const u8, flags: u32) i32 {
        _ = flags;
        const self = vfs(ctx);
        const old = self.childPath(parent, name) catch return virtiofs.Errno.noent;
        defer self.alloc.free(old);
        const new = self.childPath(newparent, newname) catch return virtiofs.Errno.noent;
        defer self.alloc.free(new);
        return @intCast(Overlay.renameFn(self.overlay, self.overlay.io, old, new));
    }

    fn linkFn(ctx: ?*anyopaque, nodeid: u64, newparent: u64, name: []const u8, out: *virtiofs.EntryOut) i32 {
        _ = ctx;
        _ = nodeid;
        _ = newparent;
        _ = name;
        _ = out;
        return virtiofs.Errno.opnotsupp;
    }

    fn openFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.OpenIn, out: *virtiofs.OpenOut) i32 {
        const self = vfs(ctx);
        const abs = self.nodes.get(nodeid) orelse return virtiofs.Errno.noent;
        const fd = Overlay.openFn(self.overlay, self.overlay.io, at_fdcwd, abs, in.flags);
        if (fd < 0) return @intCast(fd);
        out.* = .{ .fh = @intCast(fd) };
        return 0;
    }

    fn opendirFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.OpenIn, out: *virtiofs.OpenOut) i32 {
        _ = in;
        const self = vfs(ctx);
        const abs = self.nodes.get(nodeid) orelse return virtiofs.Errno.noent;
        const fd = Overlay.openFn(self.overlay, self.overlay.io, at_fdcwd, abs, O.RDONLY | O.DIRECTORY);
        if (fd < 0) return @intCast(fd);
        out.* = .{ .fh = @intCast(fd) };
        return 0;
    }

    fn readFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.ReadIn, out: []u8) i32 {
        _ = nodeid;
        const self = vfs(ctx);
        return @intCast(Overlay.preadFn(self.overlay, self.overlay.io, @intCast(in.fh), out, in.offset));
    }

    fn writeFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.WriteIn, data: []const u8, out: *virtiofs.WriteOut) i32 {
        _ = nodeid;
        const self = vfs(ctx);
        const n = Overlay.pwriteFn(self.overlay, self.overlay.io, @intCast(in.fh), data, in.offset);
        if (n < 0) return @intCast(n);
        out.* = .{ .size = @intCast(n) };
        return 0;
    }

    fn readdirFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.ReadIn, out: []u8) i32 {
        const self = vfs(ctx);
        const abs = self.nodes.get(nodeid) orelse return virtiofs.Errno.noent;
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            for (names.items) |n| self.alloc.free(n);
            names.deinit(self.alloc);
        }
        self.overlay.collectNames(self.overlay.io, abs, &names) catch return virtiofs.Errno.nomem;
        std.mem.sort([]const u8, names.items, {}, strLess);

        var written: usize = 0;
        const total: u64 = 2 + names.items.len;
        var index: u64 = in.offset;
        while (index < total) : (index += 1) {
            var name: []const u8 = undefined;
            var ino: u64 = 0;
            var typ: u32 = 0;
            if (index == 0) {
                name = ".";
                ino = nodeid;
                typ = 4;
            } else if (index == 1) {
                name = "..";
                const pp = std.fs.path.dirname(abs) orelse "/";
                ino = self.paths.get(if (pp.len == 0) "/" else pp) orelse virtiofs.root_nodeid;
                typ = 4;
            } else {
                name = names.items[@intCast(index - 2)];
                const cabs = self.childPath(nodeid, name) catch continue;
                defer self.alloc.free(cabs);
                var st: Stat = undefined;
                if (self.statAbs(cabs, &st) < 0) continue;
                ino = self.nodeFor(cabs);
                typ = switch (st.mode & 0o170000) {
                    0o040000 => 4,
                    0o120000 => 10,
                    else => 8,
                };
            }
            const reclen = std.mem.alignForward(usize, virtiofs.dirent_name_offset + name.len, 8);
            if (written + reclen > out.len) break;
            virtiofs.put(virtiofs.Dirent, out, written, .{ .ino = ino, .off = index + 1, .namelen = @intCast(name.len), .type = typ });
            @memcpy(out[written + virtiofs.dirent_name_offset ..][0..name.len], name);
            @memset(out[written + virtiofs.dirent_name_offset + name.len .. written + reclen], 0);
            written += reclen;
        }
        return @intCast(written);
    }

    fn releaseFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.ReleaseIn) i32 {
        _ = nodeid;
        const self = vfs(ctx);
        _ = Overlay.closeFn(self.overlay, self.overlay.io, @intCast(in.fh));
        return 0;
    }

    fn releasedirFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.ReleaseIn) i32 {
        return releaseFn(ctx, nodeid, in);
    }

    fn flushFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.FlushIn) i32 {
        _ = ctx;
        _ = nodeid;
        _ = in;
        return 0;
    }

    fn fsyncFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.FsyncIn) i32 {
        _ = ctx;
        _ = nodeid;
        _ = in;
        return 0;
    }

    fn statfsFn(ctx: ?*anyopaque, nodeid: u64, out: *virtiofs.StatfsOut) i32 {
        _ = ctx;
        _ = nodeid;
        out.* = .{};
        out.st.bsize = 4096;
        out.st.frsize = 4096;
        out.st.namelen = 255;
        out.st.blocks = 1 << 20;
        out.st.bfree = 1 << 20;
        out.st.bavail = 1 << 20;
        return 0;
    }

    fn accessFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.AccessIn) i32 {
        const self = vfs(ctx);
        const abs = self.nodes.get(nodeid) orelse return virtiofs.Errno.noent;
        return @intCast(Overlay.accessFn(self.overlay, self.overlay.io, at_fdcwd, abs, in.mask));
    }

    fn createFn(ctx: ?*anyopaque, parent: u64, in: *const virtiofs.CreateIn, name: []const u8, out: *virtiofs.CreateOut) i32 {
        const self = vfs(ctx);
        const abs = self.childPath(parent, name) catch return virtiofs.Errno.noent;
        defer self.alloc.free(abs);
        const fd = Overlay.openFn(self.overlay, self.overlay.io, at_fdcwd, abs, in.flags | O.CREAT);
        if (fd < 0) return @intCast(fd);
        const id = self.nodeFor(abs);
        out.* = .{};
        const r = self.entryFor(id, abs, &out.entry);
        if (r < 0) return r;
        out.open = .{ .fh = @intCast(fd) };
        return 0;
    }

    fn lseekFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.LseekIn, out: *virtiofs.LseekOut) i32 {
        _ = nodeid;
        const self = vfs(ctx);
        const r = Overlay.lseekFn(self.overlay, self.overlay.io, @intCast(in.fh), @bitCast(in.offset), in.whence);
        if (r < 0) return @intCast(r);
        out.* = .{ .offset = @intCast(r) };
        return 0;
    }

    fn fallocateFn(ctx: ?*anyopaque, nodeid: u64, in: *const virtiofs.FallocateIn) i32 {
        _ = ctx;
        _ = nodeid;
        _ = in;
        return 0;
    }
};

fn hostSize(io: std.Io, h: std.Io.File) u64 {
    return (h.stat(io) catch return 0).size;
}

fn statFromHost(st: std.Io.File.Stat) Stat {
    const kind: Kind = switch (st.kind) {
        .file => .regular,
        .directory => .directory,
        .sym_link => .symlink,
        .block_device => .block_device,
        .character_device => .char_device,
        .named_pipe => .fifo,
        .unix_domain_socket => .socket,
        else => .regular,
    };
    const kind_mode: u32 = switch (kind) {
        .regular => 0o100000,
        .directory => 0o040000,
        .symlink => 0o120000,
        .block_device => 0o060000,
        .char_device => 0o020000,
        .fifo => 0o010000,
        .socket => 0o140000,
        else => 0o100000,
    };
    return .{
        .kind = @backingInt(kind),
        // uid/gid report the guest's root: the local upper is owned by the
        // want process, never by host root, and the guest is the only writer.
        .mode = kind_mode | (st.permissions.toMode() & 0o7777),
        .nlink = @intCast(st.nlink),
        .size = st.size,
        .ino = st.inode,
    };
}

fn openErrno(err: anyerror) i64 {
    return -switch (err) {
        error.FileNotFound, error.NotDir => Errno.NOENT,
        error.AccessDenied, error.PermissionDenied => Errno.ACCES,
        error.IsDir => Errno.ISDIR,
        error.DirNotEmpty => Errno.NOTEMPTY,
        error.PathAlreadyExists => Errno.EXIST,
        error.NoSpaceLeft => Errno.NOSPC,
        error.ReadOnlyFileSystem => Errno.ROFS,
        error.OutOfMemory => Errno.NOSPC,
        error.NameTooLong, error.BadPathName, error.InvalidUtf8 => Errno.NAMETOOLONG,
        else => Errno.INVAL,
    };
}

test "vfs serves an upper-only root over FUSE" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var upper_tmp = std.testing.tmpDir(.{});
    defer upper_tmp.cleanup();
    var mem = stores.Mem.init(a);
    defer mem.deinit();

    var ovl = try Overlay.init(a, io, mem.ro(), null, upper_tmp.dir);
    defer ovl.deinit();
    var vfs = try Vfs.init(a, &ovl);
    defer vfs.deinit();

    const num: u16 = 16;
    var ring: [virtiofs.Queue.size(num)]u8 align(16) = @splat(0);
    var req_buf: [4096]u8 = @splat(0);
    var resp_buf: [4096]u8 = @splat(0);
    const queue = try virtiofs.Queue.init(&ring, num);
    var client = virtiofs.Client.init(queue, &req_buf, &resp_buf, @intFromPtr(&req_buf), @intFromPtr(&resp_buf));
    var server = try virtiofs.Server.init(vfs.service(), &ring, num);

    const H = struct {
        fn call(c: *virtiofs.Client, s: *virtiofs.Server, io_: std.Io, op: virtiofs.Opcode, nodeid: u64, body: []const u8) ![]const u8 {
            try c.send(io_, op, nodeid, body);
            _ = s.tryServeOne(io_);
            return virtiofs.Client.decode(c.poll().?);
        }
    };

    {
        const ii = virtiofs.InitIn{ .major = virtiofs.kernel_major, .minor = virtiofs.kernel_minor, .max_readahead = virtiofs.max_readahead, .flags = virtiofs.supported_flags };
        const payload = try H.call(&client, &server, io, .init, virtiofs.root_nodeid, std.mem.asBytes(&ii));
        try std.testing.expectEqual(virtiofs.kernel_major, virtiofs.get(virtiofs.InitOut, payload, 0).major);
    }

    var dir_id: u64 = 0;
    {
        var body: [64]u8 = @splat(0);
        virtiofs.put(virtiofs.MkdirIn, &body, 0, .{ .mode = 0o755 });
        @memcpy(body[@sizeOf(virtiofs.MkdirIn)..][0..1], "d");
        body[@sizeOf(virtiofs.MkdirIn) + 1] = 0;
        const e = virtiofs.get(virtiofs.EntryOut, try H.call(&client, &server, io, .mkdir, virtiofs.root_nodeid, body[0 .. @sizeOf(virtiofs.MkdirIn) + 2]), 0);
        dir_id = e.nodeid;
        try std.testing.expect(dir_id >= 2);
        try std.testing.expect(e.attr.mode & 0o170000 == 0o040000);
    }

    var file_id: u64 = 0;
    var fh: u64 = 0;
    {
        var body: [64]u8 = @splat(0);
        virtiofs.put(virtiofs.CreateIn, &body, 0, .{ .flags = 2, .mode = 0o644 });
        @memcpy(body[@sizeOf(virtiofs.CreateIn)..][0..1], "f");
        body[@sizeOf(virtiofs.CreateIn) + 1] = 0;
        const co = virtiofs.get(virtiofs.CreateOut, try H.call(&client, &server, io, .create, dir_id, body[0 .. @sizeOf(virtiofs.CreateIn) + 2]), 0);
        file_id = co.entry.nodeid;
        fh = co.open.fh;
    }

    {
        var body: [64]u8 = @splat(0);
        virtiofs.put(virtiofs.WriteIn, &body, 0, .{ .fh = fh, .offset = 0, .size = 5 });
        @memcpy(body[@sizeOf(virtiofs.WriteIn)..][0..5], "hello");
        const wo = virtiofs.get(virtiofs.WriteOut, try H.call(&client, &server, io, .write, file_id, body[0 .. @sizeOf(virtiofs.WriteIn) + 5]), 0);
        try std.testing.expectEqual(@as(u32, 5), wo.size);
    }

    {
        const ri = virtiofs.ReadIn{ .fh = fh, .offset = 0, .size = 16 };
        const got = try H.call(&client, &server, io, .read, file_id, std.mem.asBytes(&ri));
        try std.testing.expectEqualStrings("hello", got);
    }

    {
        const ri = virtiofs.ReadIn{ .fh = 0, .offset = 0, .size = 1024 };
        const payload = try H.call(&client, &server, io, .readdir, dir_id, std.mem.asBytes(&ri));
        try std.testing.expect(std.mem.indexOf(u8, payload, "f") != null);
    }
}

test "overlay lists lower-layer directories" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var writer = try wantfs.Writer.init(a, mem.wo());
    defer writer.deinit();
    try writer.putFile(io, "dir/a", 0o100644, "a");
    try writer.putFile(io, "top", 0o100644, "top");
    var seg = try (try writer.flush(io)).clone(a);
    defer seg.deinit(a);

    var ovl = try Overlay.init(a, io, mem.ro(), seg, null);
    defer ovl.deinit();
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (names.items) |name| a.free(name);
        names.deinit(a);
    }
    try ovl.listRel("", &names);
    try std.testing.expectEqual(@as(usize, 2), names.items.len);
    try std.testing.expectEqualStrings("dir", names.items[0]);
    try std.testing.expectEqualStrings("top", names.items[1]);

    for (names.items) |name| a.free(name);
    names.clearRetainingCapacity();
    try ovl.listRel("dir", &names);
    try std.testing.expectEqual(@as(usize, 1), names.items.len);
    try std.testing.expectEqualStrings("a", names.items[0]);
}
