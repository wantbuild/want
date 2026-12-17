//! posix is the path/descriptor filesystem linuxemu's Linux syscalls need,
//! built on the FUSE protocol of `dnu/svc.virtiofs`.
//!
//! Linux names files by path and open descriptor; FUSE names them by node id
//! and file handle. This adapter bridges the two: it resolves a path to a node
//! id by walking LOOKUP from the root (caching the walk), tracks the open
//! descriptors, and stages read and write bytes in the virtio request and
//! response buffers. It replaces the old `dnu/svc.fs` client, so linuxemu can
//! talk to the sandbox host over virtio-fs instead of a bespoke protocol.
//!
//! The `virtiofs.Client` is the device driver for the sandbox's FUSE device;
//! this module is the POSIX shape on top of it. The method set mirrors what
//! `Process.zig` calls, so the syscall layer is unchanged.

const std = @import("std");
const virtiofs = @import("virtiofs.zig");

/// path_max bounds a path the adapter will resolve.
pub const path_max = 1024;

/// read_cache_bytes is the per-descriptor read-ahead window. Most clients
/// hash or copy files in small sequential reads (Zig's cache hashes in 2 KiB
/// chunks), so refilling this window amortizes the virtio-fs round trips.
const read_cache_bytes: usize = 64 * 1024;

/// at_fdcwd resolves a path against the working directory, matching Linux.
pub const at_fdcwd: i64 = -100;

/// O is the Linux `open` flag bits the adapter forwards to FUSE.
pub const O = struct {
    pub const ACCMODE: u32 = 3;
    pub const RDONLY: u32 = 0;
    pub const WRONLY: u32 = 1;
    pub const RDWR: u32 = 2;
    pub const CREAT: u32 = 0o100;
    pub const EXCL: u32 = 0o200;
    pub const TRUNC: u32 = 0o1000;
    pub const APPEND: u32 = 0o2000;
    pub const DIRECTORY: u32 = 0o200000;
    pub const NOFOLLOW: u32 = 0o400000;
};

/// Kind is the generic file type a `Stat` reports.
pub const Kind = enum(u8) {
    regular = 0,
    directory = 1,
    symlink = 2,
    char_device = 3,
    block_device = 4,
    fifo = 5,
    socket = 6,
    _,
};

/// Stat is the metadata linuxemu turns into the guest architecture's
/// `struct stat`.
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
    atimensec: u32 = 0,
    mtimensec: u32 = 0,
    ctimensec: u32 = 0,
};

/// Errno is the subset of Linux error numbers the adapter reports, as positive
/// values; a method returns `-errno`.
const Errno = struct {
    pub const PERM: i64 = 1;
    pub const NOENT: i64 = 2;
    pub const IO: i64 = 5;
    pub const BADF: i64 = 9;
    pub const NOMEM: i64 = 12;
    pub const ACCES: i64 = 13;
    pub const FAULT: i64 = 14;
    pub const EXIST: i64 = 17;
    pub const EXDEV: i64 = 18;
    pub const NOTDIR: i64 = 20;
    pub const ISDIR: i64 = 21;
    pub const INVAL: i64 = 22;
    pub const NOSPC: i64 = 28;
    pub const ROFS: i64 = 30;
    pub const RANGE: i64 = 34;
    pub const NAMETOOLONG: i64 = 36;
    pub const LOOP: i64 = 40;
    pub const NOSYS: i64 = 38;
    pub const NOTEMPTY: i64 = 39;
    pub const OPNOTSUPP: i64 = 95;
};

/// Split is the parent path and final name of an absolute path.
const Split = struct { parent: []const u8, name: []const u8 };

/// Client is the POSIX adapter over one `virtiofs.Client`.
pub const Client = struct {
    vfs: *virtiofs.Client,
    io: std.Io,
    alloc: std.mem.Allocator,
    /// cwd is the working directory, an absolute normalized path.
    cwd: std.ArrayListUnmanaged(u8) = .empty,
    /// fds maps a synthetic descriptor to its open state.
    fds: std.AutoHashMapUnmanaged(i64, Fd) = .empty,
    next_fd: i64 = 3,
    /// paths caches an absolute path's node id; nodes is the reverse. They
    /// share the key bytes, which `nodes` owns.
    paths: std.StringHashMapUnmanaged(u64) = .empty,
    nodes: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
    /// node_modes caches each node's file type/mode from lookup/getattr so
    /// path resolution can spot symlink components without an extra call.
    node_modes: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// stage is where write bytes are staged and Linux dirents are built.
    stage: []u8,
    /// read_reply holds one cached read reply. Unlike a descriptor's cache it
    /// outlives close(), so callers may keep using bulkReply across a close.
    read_reply: []u8,
    reply_buf: [@sizeOf(Stat)]u8 = @splat(0),
    bulk_reply: []const u8 = &.{},
    /// generation advances on every mutation, invalidating all read-ahead
    /// buffers without walking every open descriptor.
    generation: u64 = 0,

    const Fd = struct {
        nodeid: u64,
        fh: u64 = 0,
        offset: u64 = 0,
        dir: bool = false,
        writable: bool = false,
        append: bool = false,
        /// refs counts guest descriptors sharing this client handle. A fork or
        /// dup retains the handle; only the last guest close releases it.
        refs: u32 = 1,
        path: []u8 = &.{},
        /// read_cache holds a window of file data starting at cache_off, valid
        /// for cache_gen == Client.generation.
        read_cache: []u8 = &.{},
        cache_off: u64 = 0,
        cache_len: usize = 0,
        cache_gen: u64 = 0,
    };

    pub fn init(alloc: std.mem.Allocator, io: std.Io, vfs: *virtiofs.Client) !Client {
        var self = Client{
            .vfs = vfs,
            .io = io,
            .alloc = alloc,
            .stage = try alloc.alloc(u8, virtiofs.max_write),
            .read_reply = try alloc.alloc(u8, read_cache_bytes),
        };
        errdefer alloc.free(self.stage);
        errdefer alloc.free(self.read_reply);
        try self.cwd.append(alloc, '/');
        return self;
    }

    pub fn deinit(self: *Client) void {
        var it = self.fds.valueIterator();
        while (it.next()) |f| {
            self.alloc.free(f.path);
            if (f.read_cache.len != 0) self.alloc.free(f.read_cache);
        }
        self.fds.deinit(self.alloc);
        it = self.nodes.valueIterator();
        while (it.next()) |p| self.alloc.free(p.*);
        self.nodes.deinit(self.alloc);
        self.paths.deinit(self.alloc);
        self.node_modes.deinit(self.alloc);
        self.cwd.deinit(self.alloc);
        self.alloc.free(self.stage);
        self.alloc.free(self.read_reply);
    }

    // -- byte staging --------------------------------------------------------

    /// bulkBuffer is the staging area `writeBulk`/`pwriteBulk` send from.
    pub fn bulkBuffer(self: *Client) []u8 {
        return self.stage;
    }

    /// bulkReply is the bytes of the last read/prea/readdir/readlink/getcwd.
    pub fn bulkReply(self: *Client) []const u8 {
        return self.bulk_reply;
    }

    /// reply is the `Stat` bytes the last fstat/stat produced.
    pub fn reply(self: *Client) []const u8 {
        return &self.reply_buf;
    }

    // -- paths ---------------------------------------------------------------

    fn resolve(self: *Client, dirfd: i64, path: []const u8) ![]u8 {
        const absolute = path.len > 0 and path[0] == '/';
        const base = if (absolute)
            "/"
        else if (dirfd == at_fdcwd or dirfd == 0)
            self.cwd.items
        else if (self.fds.get(dirfd)) |f|
            f.path
        else
            self.cwd.items;
        const joined = if (absolute)
            try self.alloc.dupe(u8, path)
        else
            try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ base, path });
        defer self.alloc.free(joined);
        return normalizeAlloc(self.alloc, joined);
    }

    fn splitPath(abs: []const u8) Split {
        if (abs.len <= 1) return .{ .parent = "/", .name = "" };
        const dir = std.fs.path.dirname(abs) orelse "/";
        return .{
            .parent = if (dir.len == 0) "/" else dir,
            .name = std.fs.path.basename(abs),
        };
    }

    /// lookupNode resolves `abs` to its FUSE node id, walking one LOOKUP per
    /// component and caching the result.
    fn lookupNode(self: *Client, abs: []const u8) !u64 {
        if (self.paths.get(abs)) |id| return id;
        if (abs.len <= 1) {
            self.rememberMode(virtiofs.root_nodeid, 0o040755);
            return virtiofs.root_nodeid;
        }
        const sp = splitPath(abs);
        const pid = try self.lookupNode(sp.parent);
        const e = try self.vfs.lookup(self.io, pid, sp.name);
        self.rememberMode(e.nodeid, e.attr.mode);
        self.cacheNode(abs, e.nodeid);
        return e.nodeid;
    }

    fn rememberMode(self: *Client, nodeid: u64, mode: u32) void {
        self.node_modes.put(self.alloc, nodeid, mode) catch {};
    }

    fn nodeMode(self: *Client, nodeid: u64) !u32 {
        if (self.node_modes.get(nodeid)) |m| return m;
        if (nodeid == virtiofs.root_nodeid) return 0o040755;
        const a = try self.vfs.getattr(self.io, nodeid);
        self.rememberMode(nodeid, a.attr.mode);
        return a.attr.mode;
    }

    /// resolveFollow normalizes `path` and follows symlink components through
    /// the filesystem. `follow_final` controls the last component; when
    /// `allow_missing_final` is set, a missing last component is returned as
    /// a path so the caller can create it.
    fn resolveFollow(self: *Client, dirfd: i64, path: []const u8, follow_final: bool, allow_missing_final: bool) ![]u8 {
        const initial = try self.resolve(dirfd, path);
        if (initial.len <= 1) return initial;
        if (self.lookupNode(initial)) |id| {
            const mode = self.nodeMode(id) catch 0;
            if (mode & 0o170000 != 0o120000 or !follow_final) return initial;
        } else |_| {}
        var pending = initial;
        errdefer self.alloc.free(pending);
        var links: usize = 0;
        while (true) {
            var comps: [512][]const u8 = undefined;
            var nc: usize = 0;
            var it = std.mem.tokenizeScalar(u8, pending, '/');
            while (it.next()) |part| {
                if (nc == comps.len) return error.NameTooLong;
                comps[nc] = part;
                nc += 1;
            }
            var prefix: [path_max]u8 = undefined;
            var plen: usize = 0;
            var ci: usize = 0;
            var restarted = false;
            while (ci < nc) : (ci += 1) {
                const part = comps[ci];
                const prev_plen = plen;
                if (plen + 1 + part.len > prefix.len) return error.NameTooLong;
                prefix[plen] = '/';
                plen += 1;
                @memcpy(prefix[plen..][0..part.len], part);
                plen += part.len;
                const node = self.lookupNode(prefix[0..plen]) catch |err| {
                    if (ci + 1 == nc and allow_missing_final) return pending;
                    return err;
                };
                const mode = self.nodeMode(node) catch 0;
                const is_symlink = mode & 0o170000 == 0o120000;
                const should_follow = is_symlink and (follow_final or ci + 1 < nc);
                if (!should_follow) continue;
                links += 1;
                if (links > 40) return error.SymLinkLoop;
                const target_payload = self.vfs.readlink(self.io, node) catch return error.NoEntry;
                var target_buf: [path_max]u8 = undefined;
                if (target_payload.len == 0 or target_payload.len > target_buf.len) return error.NameTooLong;
                @memcpy(target_buf[0..target_payload.len], target_payload);
                const target = target_buf[0..target_payload.len];
                var joined: [path_max * 2]u8 = undefined;
                var jlen: usize = 0;
                if (target[0] == '/') {
                    @memcpy(joined[0..target.len], target);
                    jlen = target.len;
                } else {
                    const parent = prefix[0..prev_plen];
                    if (parent.len == 0) {
                        joined[0] = '/';
                        jlen = 1;
                    } else {
                        @memcpy(joined[0..parent.len], parent);
                        jlen = parent.len;
                        joined[jlen] = '/';
                        jlen += 1;
                    }
                    @memcpy(joined[jlen..][0..target.len], target);
                    jlen += target.len;
                }
                var ri = ci + 1;
                while (ri < nc) : (ri += 1) {
                    if (jlen + 1 + comps[ri].len > joined.len) return error.NameTooLong;
                    joined[jlen] = '/';
                    jlen += 1;
                    @memcpy(joined[jlen..][0..comps[ri].len], comps[ri]);
                    jlen += comps[ri].len;
                }
                const next = normalizeAlloc(self.alloc, joined[0..jlen]) catch |err| return err;
                self.alloc.free(pending);
                pending = next;
                restarted = true;
                break;
            }
            if (!restarted) return pending;
        }
    }

    fn resolveErr(err: anyerror) i64 {
        return switch (err) {
            error.SymLinkLoop => -Errno.LOOP,
            error.NameTooLong => -Errno.NAMETOOLONG,
            error.OutOfMemory => -Errno.NOMEM,
            else => -Errno.NOENT,
        };
    }

    fn cacheNode(self: *Client, abs: []const u8, nodeid: u64) void {
        if (self.paths.contains(abs)) return;
        const key = self.alloc.dupe(u8, abs) catch return;
        self.nodes.put(self.alloc, nodeid, key) catch {
            self.alloc.free(key);
            return;
        };
        self.paths.put(self.alloc, key, nodeid) catch {
            _ = self.nodes.remove(nodeid);
            self.alloc.free(key);
        };
    }

    /// invalidate drops the whole path cache: a mutation may have moved or
    /// removed a path that a cached node id still names.
    fn invalidate(self: *Client) void {
        self.generation +%= 1;
        var it = self.nodes.valueIterator();
        while (it.next()) |p| self.alloc.free(p.*);
        self.nodes.clearRetainingCapacity();
        self.paths.clearRetainingCapacity();
        self.node_modes.clearRetainingCapacity();
    }

    fn lastErrno(self: *Client, fallback: i64) i64 {
        const e = self.vfs.last_err;
        return if (e < 0) e else -fallback;
    }

    // -- open and descriptors ------------------------------------------------

    pub fn open(self: *Client, io: std.Io, dirfd: i64, path: []const u8, flags: u32) i64 {
        _ = io;
        const follow_final = flags & O.NOFOLLOW == 0 and !(flags & O.CREAT != 0 and flags & O.EXCL != 0);
        const abs = self.resolveFollow(dirfd, path, follow_final, flags & O.CREAT != 0) catch |err| return resolveErr(err);
        defer self.alloc.free(abs);
        if (abs.len == 0) return -Errno.NOENT;
        const read_mode = flags & O.ACCMODE != O.WRONLY;
        const write_mode = flags & O.ACCMODE != O.RDONLY;

        var nodeid: u64 = 0;
        var is_dir = false;
        if (self.lookupNode(abs)) |id| {
            nodeid = id;
            const a = self.vfs.getattr(self.io, id) catch return self.lastErrno(Errno.IO);
            is_dir = a.attr.mode & 0o170000 == 0o040000;
        } else |_| {
            if (flags & O.CREAT == 0) return -Errno.NOENT;
        }

        if (is_dir) {
            if (write_mode) return -Errno.ISDIR;
            const o = self.vfs.opendir(self.io, nodeid) catch return self.lastErrno(Errno.IO);
            return self.addFd(abs, .{ .nodeid = nodeid, .fh = o.fh, .dir = true });
        }
        if (flags & O.TRUNC != 0) self.generation +%= 1;

        var fh: u64 = 0;
        if (nodeid == 0) {
            const sp = splitPath(abs);
            const pid = self.lookupNode(sp.parent) catch return -Errno.NOENT;
            const co = self.vfs.create(self.io, pid, sp.name, flags, 0o644) catch return self.lastErrno(Errno.IO);
            nodeid = co.entry.nodeid;
            fh = co.open.fh;
            self.rememberMode(nodeid, co.entry.attr.mode);
            self.cacheNode(abs, nodeid);
        } else {
            if (flags & O.EXCL != 0 and flags & O.CREAT != 0) return -Errno.EXIST;
            const o = self.vfs.open(self.io, nodeid, flags) catch return self.lastErrno(Errno.IO);
            fh = o.fh;
        }
        _ = read_mode;
        return self.addFd(abs, .{ .nodeid = nodeid, .fh = fh, .writable = write_mode, .append = flags & O.APPEND != 0 });
    }

    fn addFd(self: *Client, abs: []const u8, fd: Fd) i64 {
        var copy = fd;
        copy.path = self.alloc.dupe(u8, abs) catch return -Errno.NOSPC;
        const n = self.next_fd;
        self.next_fd += 1;
        self.fds.put(self.alloc, n, copy) catch {
            self.alloc.free(copy.path);
            return -Errno.NOSPC;
        };
        return n;
    }

    /// fdPath returns the normalized client-relative path a descriptor names,
    /// or null for an unknown descriptor. The slice is owned by the client and
    /// valid until the descriptor is closed.
    pub fn fdPath(self: *const Client, fd: i64) ?[]const u8 {
        const f = self.fds.get(fd) orelse return null;
        return f.path;
    }

    pub fn close(self: *Client, io: std.Io, fd: i64) i64 {
        _ = io;
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        if (f.refs > 1) {
            f.refs -= 1;
            return 0;
        }
        const kv = self.fds.fetchRemove(fd) orelse return -Errno.BADF;
        if (kv.value.dir) {
            self.vfs.releasedir(self.io, kv.value.nodeid, kv.value.fh) catch {};
        } else {
            self.vfs.release(self.io, kv.value.nodeid, kv.value.fh) catch {};
        }
        self.alloc.free(kv.value.path);
        if (kv.value.read_cache.len != 0) self.alloc.free(kv.value.read_cache);
        return 0;
    }

    /// retain adds a guest reference to an existing client handle.
    pub fn retain(self: *Client, fd: i64) bool {
        const f = self.fds.getPtr(fd) orelse return false;
        f.refs += 1;
        return true;
    }

    // -- bytes ---------------------------------------------------------------

    pub fn read(self: *Client, io: std.Io, fd: i64, want: u32) i64 {
        _ = io;
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        if (f.dir) return -Errno.ISDIR;
        const n = self.readCached(f, f.offset, want);
        if (n > 0) f.offset += @intCast(n);
        return n;
    }

    pub fn pread(self: *Client, io: std.Io, fd: i64, offset: u64, want: u32) i64 {
        _ = io;
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        if (f.dir) return -Errno.ISDIR;
        return self.readCached(f, offset, want);
    }

    /// readCached serves `want` bytes at `offset` from the descriptor's
    /// read-ahead window when possible, refilling it with a larger read on a
    /// miss. Large requests bypass the cache to avoid an extra copy.
    fn readCached(self: *Client, f: *Fd, offset: u64, want: u32) i64 {
        if (want == 0) {
            self.bulk_reply = &.{};
            return 0;
        }
        if (want <= read_cache_bytes) {
            if (f.cache_gen == self.generation and
                offset >= f.cache_off and
                offset - f.cache_off + want <= f.cache_len)
            {
                const rel: usize = @intCast(offset - f.cache_off);
                @memcpy(self.read_reply[0..want], f.read_cache[rel..][0..want]);
                self.bulk_reply = self.read_reply[0..want];
                return @intCast(want);
            }
            if (f.read_cache.len == 0) {
                f.read_cache = self.alloc.alloc(u8, read_cache_bytes) catch &.{};
            }
            if (f.read_cache.len >= read_cache_bytes) {
                const payload = self.vfs.read(self.io, f.nodeid, f.fh, offset, read_cache_bytes) catch return self.lastErrno(Errno.IO);
                const n = @min(payload.len, read_cache_bytes);
                @memcpy(f.read_cache[0..n], payload[0..n]);
                f.cache_off = offset;
                f.cache_len = n;
                f.cache_gen = self.generation;
                if (n == 0) {
                    self.bulk_reply = &.{};
                    return 0;
                }
                const take = @min(@as(usize, want), n);
                @memcpy(self.read_reply[0..take], f.read_cache[0..take]);
                self.bulk_reply = self.read_reply[0..take];
                return @intCast(take);
            }
        }
        const payload = self.vfs.read(self.io, f.nodeid, f.fh, offset, want) catch return self.lastErrno(Errno.IO);
        self.bulk_reply = payload;
        return @intCast(payload.len);
    }

    pub fn writeBulk(self: *Client, io: std.Io, fd: i64, len: u32) i64 {
        _ = io;
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        if (!f.writable) return -Errno.BADF;
        if (f.append) {
            const a = self.vfs.getattr(self.io, f.nodeid) catch return self.lastErrno(Errno.IO);
            f.offset = a.attr.size;
        }
        const n = self.vfs.write(self.io, f.nodeid, f.fh, f.offset, self.stage[0..len]) catch return self.lastErrno(Errno.IO);
        self.generation +%= 1;
        f.offset += n;
        return @intCast(n);
    }

    pub fn pwriteBulk(self: *Client, io: std.Io, fd: i64, offset: u64, len: u32) i64 {
        _ = io;
        const f = self.fds.get(fd) orelse return -Errno.BADF;
        if (!f.writable) return -Errno.BADF;
        const n = self.vfs.write(self.io, f.nodeid, f.fh, offset, self.stage[0..len]) catch return self.lastErrno(Errno.IO);
        self.generation +%= 1;
        return @intCast(n);
    }

    pub fn ftruncate(self: *Client, io: std.Io, fd: i64, len: u64) i64 {
        _ = io;
        const f = self.fds.get(fd) orelse return -Errno.BADF;
        _ = self.vfs.setattr(self.io, f.nodeid, .{ .valid = virtiofs.Fatr.size, .size = len }) catch return self.lastErrno(Errno.IO);
        self.generation +%= 1;
        return 0;
    }

    /// fdOffset returns the current file offset of an open descriptor.
    pub fn fdOffset(self: *const Client, fd: i64) ?u64 {
        const f = self.fds.get(fd) orelse return null;
        return f.offset;
    }

    /// setFdOffset updates an open descriptor's current file offset.
    pub fn setFdOffset(self: *Client, fd: i64, offset: u64) void {
        if (self.fds.getPtr(fd)) |f| f.offset = offset;
    }

    pub fn lseek(self: *Client, io: std.Io, fd: i64, offset: i64, whence: u32) i64 {
        _ = io;
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        const a = self.vfs.getattr(self.io, f.nodeid) catch return self.lastErrno(Errno.IO);
        const size: i64 = @intCast(a.attr.size);
        const base: i64 = switch (whence) {
            0 => 0,
            1 => @intCast(f.offset),
            2 => size,
            else => return -Errno.INVAL,
        };
        const next = base + offset;
        if (next < 0) return -Errno.INVAL;
        f.offset = @intCast(next);
        return next;
    }

    // -- metadata ------------------------------------------------------------

    pub fn fstat(self: *Client, io: std.Io, fd: i64) i64 {
        _ = io;
        const f = self.fds.get(fd) orelse return -Errno.BADF;
        const a = self.vfs.getattr(self.io, f.nodeid) catch return self.lastErrno(Errno.IO);
        self.setStat(a.attr);
        return 0;
    }

    pub fn stat(self: *Client, io: std.Io, dirfd: i64, path: []const u8) i64 {
        return self.statImpl(io, dirfd, path, true);
    }

    pub fn lstat(self: *Client, io: std.Io, dirfd: i64, path: []const u8) i64 {
        return self.statImpl(io, dirfd, path, false);
    }

    fn statImpl(self: *Client, io: std.Io, dirfd: i64, path: []const u8, follow: bool) i64 {
        _ = io;
        const abs = self.resolveFollow(dirfd, path, follow, false) catch |err| return resolveErr(err);
        defer self.alloc.free(abs);
        const node = self.lookupNode(abs) catch return -Errno.NOENT;
        const a = self.vfs.getattr(self.io, node) catch return self.lastErrno(Errno.IO);
        self.setStat(a.attr);
        return 0;
    }

    fn setStat(self: *Client, a: virtiofs.Attr) void {
        const kind: u8 = switch (a.mode & 0o170000) {
            0o040000 => @backingInt(Kind.directory),
            0o120000 => @backingInt(Kind.symlink),
            0o100000 => @backingInt(Kind.regular),
            else => @backingInt(Kind.regular),
        };
        const st = Stat{
            .kind = kind,
            .mode = a.mode,
            .nlink = a.nlink,
            .uid = a.uid,
            .gid = a.gid,
            .size = a.size,
            .ino = a.ino,
            .atime = @bitCast(a.atime),
            .mtime = @bitCast(a.mtime),
            .ctime = @bitCast(a.ctime),
            .atimensec = a.atimensec,
            .mtimensec = a.mtimensec,
            .ctimensec = a.ctimensec,
        };
        @memcpy(&self.reply_buf, std.mem.asBytes(&st));
    }

    pub fn getdents(self: *Client, io: std.Io, fd: i64, want: u32) i64 {
        _ = io;
        const f = self.fds.getPtr(fd) orelse return -Errno.BADF;
        if (!f.dir) return -Errno.NOTDIR;
        const payload = self.vfs.readdir(self.io, f.nodeid, f.fh, f.offset, want) catch return self.lastErrno(Errno.IO);

        var out: usize = 0;
        var off: usize = 0;
        while (off + virtiofs.dirent_name_offset <= payload.len) {
            const d = virtiofs.get(virtiofs.Dirent, payload, off);
            const reclen = std.mem.alignForward(usize, virtiofs.dirent_name_offset + d.namelen, 8);
            if (off + reclen > payload.len) break;
            const name = payload[off + virtiofs.dirent_name_offset ..][0..d.namelen];
            const lreclen = std.mem.alignForward(usize, 19 + name.len + 1, 8);
            if (out + lreclen > self.stage.len) break;
            const rec = self.stage[out..][0..lreclen];
            @memset(rec, 0);
            std.mem.writeInt(u64, rec[0..8], d.ino, .little); // d_ino
            std.mem.writeInt(i64, rec[8..16], @intCast(d.off), .little); // d_off
            std.mem.writeInt(u16, rec[16..18], @intCast(lreclen), .little);
            rec[18] = linuxType(d.type);
            @memcpy(rec[19..][0..name.len], name);
            out += lreclen;
            f.offset = d.off;
            off += reclen;
        }
        self.bulk_reply = self.stage[0..out];
        return @intCast(out);
    }

    pub fn getcwd(self: *Client, io: std.Io, want: u32) i64 {
        _ = io;
        _ = want;
        self.bulk_reply = self.cwd.items;
        return @intCast(self.cwd.items.len);
    }

    pub fn chdir(self: *Client, io: std.Io, dirfd: i64, path: []const u8) i64 {
        _ = io;
        const abs = self.resolve(dirfd, path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        const node = self.lookupNode(abs) catch return -Errno.NOENT;
        const a = self.vfs.getattr(self.io, node) catch return self.lastErrno(Errno.IO);
        if (a.attr.mode & 0o170000 != 0o040000) return -Errno.NOTDIR;
        self.cwd.clearRetainingCapacity();
        self.cwd.appendSlice(self.alloc, abs) catch return -Errno.NOSPC;
        return 0;
    }

    pub fn access(self: *Client, io: std.Io, dirfd: i64, path: []const u8, mode: u32) i64 {
        _ = io;
        const abs = self.resolveFollow(dirfd, path, true, false) catch |err| return resolveErr(err);
        defer self.alloc.free(abs);
        const node = self.lookupNode(abs) catch return -Errno.NOENT;
        self.vfs.access(self.io, node, mode) catch return self.lastErrno(Errno.ACCES);
        return 0;
    }

    pub fn readlink(self: *Client, io: std.Io, dirfd: i64, path: []const u8, want: u32) i64 {
        _ = io;
        const abs = self.resolveFollow(dirfd, path, false, false) catch |err| return resolveErr(err);
        defer self.alloc.free(abs);
        const node = self.lookupNode(abs) catch return -Errno.NOENT;
        const payload = self.vfs.readlink(self.io, node) catch return self.lastErrno(Errno.INVAL);
        const n = @min(payload.len, want);
        self.bulk_reply = payload[0..n];
        return @intCast(n);
    }

    /// chmodPath applies a mode to the file at `path` (client-absolute).
    pub fn chmodPath(self: *Client, io: std.Io, path: []const u8, mode: u32) i64 {
        _ = io;
        const abs = self.resolveFollow(at_fdcwd, path, true, false) catch |err| return resolveErr(err);
        defer self.alloc.free(abs);
        const node = self.lookupNode(abs) catch return -Errno.NOENT;
        _ = self.vfs.setattr(self.io, node, .{ .valid = virtiofs.Fatr.mode, .mode = mode }) catch return self.lastErrno(Errno.IO);
        self.generation +%= 1;
        return 0;
    }

    /// chmod applies a mode to an open descriptor.
    pub fn chmod(self: *Client, io: std.Io, fd: i64, mode: u32) i64 {
        _ = io;
        const f = self.fds.get(fd) orelse return -Errno.BADF;
        _ = self.vfs.setattr(self.io, f.nodeid, .{ .valid = virtiofs.Fatr.mode, .mode = mode }) catch return self.lastErrno(Errno.IO);
        self.generation +%= 1;
        return 0;
    }

    /// truncatePath sets the length of the file at `path` (client-absolute).
    pub fn truncatePath(self: *Client, io: std.Io, path: []const u8, len: u64) i64 {
        _ = io;
        const node = self.lookupNode(path) catch return -Errno.NOENT;
        _ = self.vfs.setattr(self.io, node, .{ .valid = virtiofs.Fatr.size, .size = len }) catch return self.lastErrno(Errno.IO);
        self.generation +%= 1;
        return 0;
    }

    /// symlink creates a symbolic link at `path` whose contents are `target`.
    pub fn symlink(self: *Client, io: std.Io, target: []const u8, dirfd: i64, path: []const u8) i64 {
        _ = io;
        const abs = self.resolve(dirfd, path) catch return -Errno.NOMEM;
        defer self.alloc.free(abs);
        const sp = splitPath(abs);
        const pid = self.lookupNode(sp.parent) catch return -Errno.NOENT;
        _ = self.vfs.symlink(self.io, pid, sp.name, target) catch return self.lastErrno(Errno.IO);
        self.invalidate();
        return 0;
    }

    /// link creates a hard link at `new_path` naming `old_path`'s node.
    pub fn link(self: *Client, io: std.Io, old_path: []const u8, new_path: []const u8) i64 {
        _ = io;
        const old = self.resolve(at_fdcwd, old_path) catch return -Errno.NOMEM;
        defer self.alloc.free(old);
        const new_abs = self.resolve(at_fdcwd, new_path) catch return -Errno.NOMEM;
        defer self.alloc.free(new_abs);
        const old_node = self.lookupNode(old) catch return -Errno.NOENT;
        const sp = splitPath(new_abs);
        const pid = self.lookupNode(sp.parent) catch return -Errno.NOENT;
        _ = self.vfs.link(self.io, old_node, pid, sp.name) catch return self.lastErrno(Errno.IO);
        self.invalidate();
        return 0;
    }

    // -- mutations -----------------------------------------------------------

    pub fn mkdir(self: *Client, io: std.Io, dirfd: i64, path: []const u8, mode: u32) i64 {
        _ = io;
        const abs = self.resolveFollow(dirfd, path, false, true) catch |err| return resolveErr(err);
        defer self.alloc.free(abs);
        const sp = splitPath(abs);
        const pid = self.lookupNode(sp.parent) catch return -Errno.NOENT;
        const e = self.vfs.mkdir(self.io, pid, sp.name, mode) catch return self.lastErrno(Errno.IO);
        self.generation +%= 1;
        self.rememberMode(e.nodeid, e.attr.mode);
        self.cacheNode(abs, e.nodeid);
        return 0;
    }

    pub fn unlink(self: *Client, io: std.Io, dirfd: i64, path: []const u8) i64 {
        return self.remove(io, dirfd, path, false);
    }

    pub fn rmdir(self: *Client, io: std.Io, dirfd: i64, path: []const u8) i64 {
        return self.remove(io, dirfd, path, true);
    }

    fn remove(self: *Client, io: std.Io, dirfd: i64, path: []const u8, is_dir: bool) i64 {
        _ = io;
        const abs = self.resolveFollow(dirfd, path, false, false) catch |err| return resolveErr(err);
        defer self.alloc.free(abs);
        const sp = splitPath(abs);
        const pid = self.lookupNode(sp.parent) catch return -Errno.NOENT;
        if (is_dir) {
            self.vfs.rmdir(self.io, pid, sp.name) catch return self.lastErrno(Errno.IO);
        } else {
            self.vfs.unlink(self.io, pid, sp.name) catch return self.lastErrno(Errno.IO);
        }
        self.invalidate();
        return 0;
    }

    pub fn rename(self: *Client, io: std.Io, old_path: []const u8, new_path: []const u8) i64 {
        _ = io;
        const old = self.resolveFollow(at_fdcwd, old_path, false, false) catch |err| return resolveErr(err);
        defer self.alloc.free(old);
        const new = self.resolveFollow(at_fdcwd, new_path, false, true) catch |err| return resolveErr(err);
        defer self.alloc.free(new);
        const osp = splitPath(old);
        const nsp = splitPath(new);
        const opid = self.lookupNode(osp.parent) catch return -Errno.NOENT;
        const npid = self.lookupNode(nsp.parent) catch return -Errno.NOENT;
        self.vfs.rename(self.io, opid, osp.name, npid, nsp.name, 0) catch return self.lastErrno(Errno.IO);
        self.invalidate();
        return 0;
    }
};

/// linuxType maps a FUSE dirent type (DT_*) to the Linux d_type.
fn linuxType(fuse_type: u32) u8 {
    return switch (fuse_type) {
        1 => 2, // fifo
        2 => 1, // chr
        4 => 4, // dir
        6 => 3, // blk
        8 => 8, // reg
        10 => 10, // lnk
        12 => 12, // sock
        else => 0, // unknown
    };
}

/// normalizeAlloc returns `path` with `.`/`..` resolved and a leading slash.
fn normalizeAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    defer parts.deinit(alloc);
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |p| {
        if (std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
        try parts.append(alloc, p);
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    if (parts.items.len == 0) {
        try out.append(alloc, '/');
        return out.toOwnedSlice(alloc);
    }
    for (parts.items) |p| {
        try out.append(alloc, '/');
        try out.appendSlice(alloc, p);
    }
    return out.toOwnedSlice(alloc);
}
