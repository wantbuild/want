//! fs is the host side of the dnu POSIX filesystem service (`dnu/svc.fs`): a
//! `fs.Service.VTable` over a lazy `wantfs.Segment` lower layer and a
//! host-directory upper layer.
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
//! The service is what `src/sandbox` hosts for a guest's `linuxemu`, which
//! talks to it with `dnu/svc.fs.Client` over a shared queue.

const std = @import("std");
const svc = @import("dnu/svc");
const fs = svc.fs;
const wantfs = @import("wantfs");
const stores = @import("stores");

const Errno = fs.Errno;
const O = fs.O;
const Stat = fs.Stat;
const Kind = fs.Kind;
const FsService = fs.Service;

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
    /// cwd is the guest's working directory, an absolute normalized path.
    cwd: std.ArrayListUnmanaged(u8) = .empty,
    /// fds maps the synthetic descriptors `open` hands out to their state.
    fds: std.AutoHashMapUnmanaged(i64, Fd) = .empty,
    /// next_fd starts at 3 so the descriptors the guest sees never collide
    /// with its standard streams.
    next_fd: i64 = 3,

    /// Fd is one open file: either a host upper file or the lower bytes read on
    /// open, plus the read/write cursor.
    pub const Fd = struct {
        host: ?std.Io.File = null,
        /// lower holds the snapshot bytes when the file exists only in the
        /// lower layer. Owned by the overlay's allocator, freed on close.
        lower: ?[]u8 = null,
        offset: u64 = 0,
        writable: bool = false,
        /// path is the normalized absolute path the descriptor was opened on.
        /// It is filled in by `fdFor`; the default is only a placeholder so
        /// callers can build the rest of the descriptor without it.
        path: []u8 = &.{},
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
        while (it.next()) |f| {
            if (f.host) |host| host.close(self.io);
            if (f.lower) |bytes| self.alloc.free(bytes);
            self.alloc.free(f.path);
        }
        self.fds.deinit(self.alloc);
        self.cwd.deinit(self.alloc);
    }

    /// service erases the overlay behind a `fs.Service` the Server can drive.
    pub fn service(self: *Overlay) FsService {
        return FsService.init(self, &vtable);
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

    /// lowerIsDir reports whether `rel` names a directory in the lower layer.
    fn lowerIsDir(self: *Overlay, rel: []const u8) bool {
        const seg = self.lower orelse return false;
        if (rel.len == 0) return true;
        var it = wantfs.Iter.init(self.io, self.alloc, self.ro, seg, wantfs.Iter.PathSpan.unit(rel)) catch return false;
        defer it.deinit();
        while (it.next(self.io) catch null) |entry| {
            // The directory entry itself, or any child.
            if (std.mem.eql(u8, entry.key.path, rel)) return entry.key.end_at == 0;
            if (std.mem.startsWith(u8, entry.key.path, rel) and entry.key.path.len > rel.len and entry.key.path[rel.len] == '/') return true;
        }
        return false;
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

    fn freeFd(self: *Overlay, f: Fd) void {
        if (f.host) |host| host.close(self.io);
        if (f.lower) |bytes| self.alloc.free(bytes);
        self.alloc.free(f.path);
    }

    // -- service table -------------------------------------------------------

    const vtable: FsService.VTable = .{
        .open = openFn,
        .close = closeFn,
        .read = readFn,
        .write = writeFn,
        .pread = preadFn,
        .pwrite = pwriteFn,
        .lseek = lseekFn,
        .fstat = fstatFn,
        .stat = statFn,
        .getdents = getdentsFn,
        .getcwd = getcwdFn,
        .chdir = chdirFn,
        .mkdir = mkdirFn,
        .unlink = unlinkFn,
        .rmdir = rmdirFn,
        .rename = renameFn,
        .readlink = readlinkFn,
        .truncate = truncateFn,
        .ftruncate = ftruncateFn,
        .access = accessFn,
    };

    fn openFn(ud: ?*anyopaque, io: std.Io, path: []const u8, flags: u32) i64 {
        const self = ov(ud);
        const abs = self.resolve(path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        if (abs.len == 0) return -Errno.NOENT;
        if (self.hasWhiteout(abs)) return -Errno.NOENT;
        const rel = relOf(abs);
        if (rel.len == 0) return -Errno.ISDIR;

        const read_mode = flags & O.ACCMODE != O.WRONLY;
        const write_mode = flags & O.ACCMODE != O.RDONLY;
        const create = flags & O.CREAT != 0;
        const trunc = flags & O.TRUNC != 0;

        if (self.upper != null) {
            const host = self.openUpper(rel, read_mode, write_mode, trunc, create) catch |err| return openErrno(err);
            if (host) |h| {
                const off: u64 = if (flags & O.APPEND != 0) hostSize(io, h) else 0;
                return self.fdFor(io, abs, .{ .host = h, .offset = off, .writable = write_mode });
            }
        }
        // The upper has no file: fall through to the lower layer.
        const lower = (self.lowerRead(rel) catch |err| switch (err) {
            error.OutOfMemory => return -Errno.NOSPC,
        }) orelse {
            if (self.lowerIsDir(rel)) return -Errno.ISDIR;
            return -Errno.NOENT;
        };
        if (write_mode) {
            if (self.upper == null) {
                self.alloc.free(lower);
                return -Errno.ROFS;
            }
            const host = self.copyUp(rel, lower, trunc) catch |err| {
                self.alloc.free(lower);
                return openErrno(err);
            };
            self.alloc.free(lower);
            const off: u64 = if (flags & O.APPEND != 0) hostSize(io, host) else 0;
            return self.fdFor(io, abs, .{ .host = host, .offset = off, .writable = true });
        }
        return self.fdFor(io, abs, .{ .lower = lower, .writable = false });
    }

    fn closeFn(ud: ?*anyopaque, io: std.Io, fd: i64) i64 {
        _ = io;
        const self = ov(ud);
        const f = self.fds.fetchRemove(fd) orelse return -Errno.BADF;
        self.freeFd(f.value);
        return 0;
    }

    fn readFn(ud: ?*anyopaque, io: std.Io, fd: i64, buf: []u8) i64 {
        const self = ov(ud);
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        const n = readAt(self, io, f.*, buf, f.offset);
        if (n < 0) return n;
        f.offset += @intCast(n);
        return n;
    }

    fn preadFn(ud: ?*anyopaque, io: std.Io, fd: i64, buf: []u8, offset: u64) i64 {
        const self = ov(ud);
        const f = self.fds.get(fd) orelse return -Errno.BADF;
        return readAt(self, io, f, buf, offset);
    }

    fn writeFn(ud: ?*anyopaque, io: std.Io, fd: i64, bytes: []const u8) i64 {
        const self = ov(ud);
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        const n = writeAt(self, io, f.*, bytes, f.offset);
        if (n < 0) return n;
        f.offset += @intCast(n);
        return n;
    }

    fn pwriteFn(ud: ?*anyopaque, io: std.Io, fd: i64, bytes: []const u8, offset: u64) i64 {
        const self = ov(ud);
        const f = self.fds.get(fd) orelse return -Errno.BADF;
        return writeAt(self, io, f, bytes, offset);
    }

    fn lseekFn(ud: ?*anyopaque, io: std.Io, fd: i64, offset: i64, whence: u32) i64 {
        const self = ov(ud);
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        const len: i64 = if (f.host) |h| @intCast((h.stat(io) catch return -Errno.IO).size) else if (f.lower) |b| @intCast(b.len) else 0;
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
        const f = self.fds.get(fd) orelse return -Errno.BADF;
        if (f.host) |h| {
            out.* = statFromHost(h.stat(io) catch return -Errno.IO);
            return 0;
        }
        if (f.lower) |b| {
            out.* = .{ .kind = @backingInt(Kind.regular), .mode = 0o100644, .size = b.len };
            return 0;
        }
        return -Errno.BADF;
    }

    fn statFn(ud: ?*anyopaque, io: std.Io, path: []const u8, out: *Stat) i64 {
        const self = ov(ud);
        const abs = self.resolve(path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        if (self.hasWhiteout(abs)) return -Errno.NOENT;
        const rel = relOf(abs);
        if (self.upper) |upper| {
            if (upper.statFile(io, rel, .{})) |st| {
                out.* = statFromHost(st);
                return 0;
            } else |err| switch (err) {
                error.FileNotFound, error.NotDir => {},
                else => return -Errno.IO,
            }
        }
        if ((self.lowerRead(rel) catch null)) |bytes| {
            out.* = .{ .kind = @backingInt(Kind.regular), .mode = 0o100644, .size = bytes.len };
            self.alloc.free(bytes);
            return 0;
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

        if (self.upper) |upper| {
            if (upper.openDir(io, relOf(f.path), .{ .iterate = true })) |dir| {
                defer dir.close(io);
                var it = dir.iterate();
                while (it.next(io) catch null) |entry| {
                    if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
                    if (std.mem.startsWith(u8, entry.name, whiteout_prefix)) continue;
                    self.pushName(&names, entry.name) catch return -Errno.NOSPC;
                }
            } else |_| {}
        }
        if (self.lower != null) {
            self.pushLowerChildren(io, &names, relOf(f.path)) catch return -Errno.NOSPC;
        }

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

    fn pushName(self: *Overlay, names: *std.ArrayListUnmanaged([]const u8), name: []const u8) !void {
        for (names.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
        }
        try names.append(self.alloc, try self.alloc.dupe(u8, name));
    }

    fn pushLowerChildren(self: *Overlay, io: std.Io, names: *std.ArrayListUnmanaged([]const u8), rel: []const u8) !void {
        const seg = self.lower.?;
        var it = try wantfs.Iter.init(io, self.alloc, self.ro, seg, wantfs.Iter.PathSpan.unit(rel));
        defer it.deinit();
        while (try it.next(io)) |entry| {
            const p = entry.key.path;
            if (std.mem.eql(u8, p, rel)) continue;
            const rest = if (rel.len == 0) p else blk: {
                if (p.len <= rel.len or p[rel.len] != '/') continue;
                break :blk p[rel.len + 1 ..];
            };
            if (rest.len == 0) continue;
            const child = if (std.mem.indexOfScalar(u8, rest, '/')) |i| rest[0..i] else rest;
            try self.pushName(names, child);
        }
    }

    fn getcwdFn(ud: ?*anyopaque, io: std.Io, buf: []u8) i64 {
        _ = io;
        const self = ov(ud);
        if (buf.len < self.cwd.items.len) return -Errno.RANGE;
        @memcpy(buf[0..self.cwd.items.len], self.cwd.items);
        return @intCast(self.cwd.items.len);
    }

    fn chdirFn(ud: ?*anyopaque, io: std.Io, path: []const u8) i64 {
        _ = io;
        const self = ov(ud);
        const abs = self.resolve(path) catch return -Errno.NOMEM;
        self.cwd.clearRetainingCapacity();
        self.cwd.appendSlice(self.alloc, abs) catch {
            self.alloc.free(abs);
            return -Errno.NOSPC;
        };
        self.alloc.free(abs);
        return 0;
    }

    fn mkdirFn(ud: ?*anyopaque, io: std.Io, path: []const u8, mode: u32) i64 {
        const self = ov(ud);
        const upper = self.upper orelse return -Errno.ROFS;
        const abs = self.resolve(path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        if (self.hasWhiteout(abs)) {
            self.removeWhiteout(abs);
        }
        upper.createDir(io, relOf(abs), .fromMode(@intCast(mode & 0o7777))) catch |err| return openErrno(err);
        return 0;
    }

    fn unlinkFn(ud: ?*anyopaque, io: std.Io, path: []const u8) i64 {
        const self = ov(ud);
        const upper = self.upper orelse return -Errno.ROFS;
        const abs = self.resolve(path) catch return -Errno.NOMEM;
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

    fn rmdirFn(ud: ?*anyopaque, io: std.Io, path: []const u8) i64 {
        const self = ov(ud);
        const upper = self.upper orelse return -Errno.ROFS;
        const abs = self.resolve(path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        upper.deleteDir(io, relOf(abs)) catch |err| switch (err) {
            error.FileNotFound => {
                if (self.lowerIsDir(relOf(abs))) return self.addWhiteout(abs);
                return -Errno.NOENT;
            },
            else => return openErrno(err),
        };
        return 0;
    }

    fn renameFn(ud: ?*anyopaque, io: std.Io, old: []const u8, new: []const u8) i64 {
        const self = ov(ud);
        const upper = self.upper orelse return -Errno.ROFS;
        const old_abs = self.resolve(old) catch return -Errno.NOMEM;
        defer self.alloc.free(old_abs);
        const new_abs = self.resolve(new) catch return -Errno.NOMEM;
        defer self.alloc.free(new_abs);
        const old_rel = relOf(old_abs);
        const new_rel = relOf(new_abs);

        // A lower-only source is copied up so the rename can move it.
        if (upper.statFile(io, old_rel, .{})) |_| {} else |_| {
            if ((self.lowerRead(old_rel) catch null)) |bytes| {
                defer self.alloc.free(bytes);
                const host = self.copyUp(old_rel, bytes, false) catch |err| return openErrno(err);
                host.close(io);
            } else {
                return -Errno.NOENT;
            }
        }
        upper.rename(old_rel, upper, new_rel, io) catch |err| return openErrno(err);
        return 0;
    }

    fn readlinkFn(ud: ?*anyopaque, io: std.Io, path: []const u8, buf: []u8) i64 {
        const self = ov(ud);
        const upper = self.upper orelse return -Errno.INVAL;
        const abs = self.resolve(path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        const target_len = upper.readLink(io, relOf(abs), buf) catch |err| switch (err) {
            error.NotLink, error.FileNotFound => return -Errno.INVAL,
            else => return -Errno.IO,
        };
        return @intCast(target_len);
    }

    fn truncateFn(ud: ?*anyopaque, io: std.Io, path: []const u8, len: u64) i64 {
        const self = ov(ud);
        const upper = self.upper orelse return -Errno.ROFS;
        const abs = self.resolve(path) catch return -Errno.NOMEM;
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

    fn accessFn(ud: ?*anyopaque, io: std.Io, path: []const u8, mode: u32) i64 {
        _ = mode;
        const self = ov(ud);
        const abs = self.resolve(path) catch return -Errno.NOMEM;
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
            if (copy.lower) |b| self.alloc.free(b);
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

    fn readAt(self: *Overlay, io: std.Io, f: Fd, buf: []u8, offset: u64) i64 {
        _ = self;
        if (f.host) |h| {
            const n = h.readPositionalAll(io, buf, offset) catch return -Errno.IO;
            return @intCast(n);
        }
        if (f.lower) |bytes| {
            if (offset >= bytes.len) return 0;
            const at: usize = @intCast(offset);
            const n = @min(buf.len, bytes.len - at);
            @memcpy(buf[0..n], bytes[at..][0..n]);
            return @intCast(n);
        }
        return -Errno.BADF;
    }

    fn writeAt(self: *Overlay, io: std.Io, f: Fd, bytes: []const u8, offset: u64) i64 {
        _ = self;
        if (!f.writable) return -Errno.BADF;
        const h = f.host orelse return -Errno.BADF;
        h.writePositionalAll(io, bytes, offset) catch return -Errno.IO;
        return @intCast(bytes.len);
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
    return .{
        .kind = @backingInt(kind),
        .mode = switch (kind) {
            .regular => 0o100644,
            .directory => 0o040755,
            .symlink => 0o120777,
            else => 0o100644,
        },
        .size = st.size,
    };
}

fn openErrno(err: anyerror) i64 {
    return -switch (err) {
        error.FileNotFound, error.NotDir => Errno.NOENT,
        error.AccessDenied, error.PermissionDenied => Errno.ACCES,
        error.IsDir => Errno.ISDIR,
        error.PathAlreadyExists => Errno.EXIST,
        error.NoSpaceLeft => Errno.NOSPC,
        error.ReadOnlyFileSystem => Errno.ROFS,
        error.OutOfMemory => Errno.NOSPC,
        error.NameTooLong, error.BadPathName, error.InvalidUtf8 => Errno.NAMETOOLONG,
        else => Errno.INVAL,
    };
}

test "overlay serves an upper-only root over the wire" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var upper_tmp = std.testing.tmpDir(.{});
    defer upper_tmp.cleanup();

    var mem = stores.Mem.init(a);
    defer mem.deinit();

    var ovl = try Overlay.init(a, io, mem.ro(), null, upper_tmp.dir);
    defer ovl.deinit();
    const service = ovl.service();

    const queue = try a.alloc(u8, fs.pipe_size);
    defer a.free(queue);
    @memset(queue, 0);

    var server = try fs.Server.init(service, queue);
    var client = try fs.Client.init(queue);

    // mkdir /d
    {
        const rid = try client.asker.submit(io, .{ .tag = .mkdir, .data = .{ .mkdir = .{ .path = fs.Path.init("/d").?, .mode = 0o755 } } });
        try server.serveOne(io);
        try std.testing.expectEqual(@as(i64, 0), client.asker.tryAwait(rid).?.result);
    }
    // create /d/f
    var fd: i64 = undefined;
    {
        const rid = try client.asker.submit(io, .{ .tag = .open, .data = .{ .open = .{ .path = fs.Path.init("/d/f").?, .flags = O.CREAT | O.RDWR } } });
        try server.serveOne(io);
        fd = client.asker.tryAwait(rid).?.result;
        try std.testing.expect(fd >= 0);
    }
    // write "hello"
    {
        const rid = try client.asker.submit(io, .{ .tag = .write, .data = .{ .write = .{ .fd = fd, .chunk = fs.Chunk.init("hello").? } } });
        try server.serveOne(io);
        try std.testing.expectEqual(@as(i64, 5), client.asker.tryAwait(rid).?.result);
    }
    // pread it back
    {
        const rid = try client.asker.submit(io, .{ .tag = .pread, .data = .{ .pread = .{ .fd = fd, .offset = 0, .len = 5 } } });
        try server.serveOne(io);
        try std.testing.expectEqualStrings("hello", client.asker.tryAwait(rid).?.slice());
    }
    // close
    {
        const rid = try client.asker.submit(io, .{ .tag = .close, .data = .{ .close = .{ .fd = fd } } });
        try server.serveOne(io);
        try std.testing.expectEqual(@as(i64, 0), client.asker.tryAwait(rid).?.result);
    }
}

/// ask drives one request to completion on the single-threaded server.
fn ask(io: std.Io, server: *fs.Server, client: *fs.Client, body: fs.ReqBody) !fs.RespBody {
    const rid = try client.asker.submit(io, body);
    try server.serveOne(io);
    return client.asker.tryAwait(rid).?;
}

test "overlay serves a stored lower layer with copy-up" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var mem = stores.Mem.init(a);
    defer mem.deinit();

    // A stored tree with one file is the read-only lower layer.
    var lower_tmp = std.testing.tmpDir(.{});
    defer lower_tmp.cleanup();
    try lower_tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "snapshot" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try lower_tmp.dir.realPath(io, &path_buf);
    const seg = try wantfs.importPath(io, a, mem.wo(), path_buf[0..path_len]);
    defer seg.deinit(a);

    var upper_tmp = std.testing.tmpDir(.{});
    defer upper_tmp.cleanup();

    var ovl = try Overlay.init(a, io, mem.ro(), seg, upper_tmp.dir);
    defer ovl.deinit();
    const service = ovl.service();
    const queue = try a.alloc(u8, fs.pipe_size);
    defer a.free(queue);
    @memset(queue, 0);
    var server = try fs.Server.init(service, queue);
    var client = try fs.Client.init(queue);

    // A read falls through to the stored tree.
    const fd = (try ask(io, &server, &client, .{ .tag = .open, .data = .{ .open = .{ .path = fs.Path.init("/a.txt").?, .flags = O.RDONLY } } })).result;
    try std.testing.expect(fd >= 0);
    const read = try ask(io, &server, &client, .{ .tag = .pread, .data = .{ .pread = .{ .fd = fd, .offset = 0, .len = 8 } } });
    try std.testing.expectEqualStrings("snapshot", read.slice());
    _ = try ask(io, &server, &client, .{ .tag = .close, .data = .{ .close = .{ .fd = fd } } });

    // A write copies the lower file up and shadows it.
    const wfd = (try ask(io, &server, &client, .{ .tag = .open, .data = .{ .open = .{ .path = fs.Path.init("/a.txt").?, .flags = O.RDWR } } })).result;
    try std.testing.expect(wfd >= 0);
    const wrote = try ask(io, &server, &client, .{ .tag = .write, .data = .{ .write = .{ .fd = wfd, .chunk = fs.Chunk.init("X").? } } });
    try std.testing.expectEqual(@as(i64, 1), wrote.result);
    const shadow = try ask(io, &server, &client, .{ .tag = .pread, .data = .{ .pread = .{ .fd = wfd, .offset = 0, .len = 8 } } });
    try std.testing.expectEqualStrings("Xnapshot", shadow.slice());
    _ = try ask(io, &server, &client, .{ .tag = .close, .data = .{ .close = .{ .fd = wfd } } });
}

test "overlay creates a nested path the way Go's os.WriteFile does" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var upper_tmp = std.testing.tmpDir(.{});
    defer upper_tmp.cleanup();

    var mem = stores.Mem.init(a);
    defer mem.deinit();

    var ovl = try Overlay.init(a, io, mem.ro(), null, upper_tmp.dir);
    defer ovl.deinit();
    const service = ovl.service();

    const queue = try a.alloc(u8, fs.pipe_size);
    defer a.free(queue);
    @memset(queue, 0);

    var server = try fs.Server.init(service, queue);
    var client = try fs.Client.init(queue);

    // O_WRONLY|O_CREAT|O_TRUNC, and the parent directory does not exist yet.
    const open = try ask(io, &server, &client, .{ .tag = .open, .data = .{ .open = .{ .path = fs.Path.init("/out/result.txt").?, .flags = O.CREAT | O.WRONLY | O.TRUNC } } });
    try std.testing.expect(open.result >= 0);

    const w = try ask(io, &server, &client, .{ .tag = .write, .data = .{ .write = .{ .fd = open.result, .chunk = fs.Chunk.init("sum=999000\n").? } } });
    try std.testing.expectEqual(@as(i64, 11), w.result);
    _ = try ask(io, &server, &client, .{ .tag = .close, .data = .{ .close = .{ .fd = open.result } } });

    const reopen = try ask(io, &server, &client, .{ .tag = .open, .data = .{ .open = .{ .path = fs.Path.init("/out/result.txt").?, .flags = O.RDONLY } } });
    try std.testing.expect(reopen.result >= 0);
    const r = try ask(io, &server, &client, .{ .tag = .pread, .data = .{ .pread = .{ .fd = reopen.result, .offset = 0, .len = 11 } } });
    try std.testing.expectEqualStrings("sum=999000\n", r.slice());
}
