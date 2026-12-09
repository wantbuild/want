//! vhost_fs.zig is an in-process vhost-user-fs backend: QEMU attaches a guest
//! virtio-fs device to it (via `vhost-user-fs-pci`/`vhost-user-fs-device` on a
//! unix socket) and the backend serves FUSE requests out of one host
//! directory. It replaces the external `virtiofsd` daemon.
//!
//! The transport is the standard vhost-user protocol (see `vhost_user.zig`):
//! negotiate features and the `CONFIG` protocol feature, map the guest memory
//! from `SET_MEM_TABLE`, record the two virtqueues (0 = hiprio, 1 = the one
//! request queue), and then drain the request ring. Each chain is one FUSE
//! request: device-readable descriptors hold `fuse_in_header` plus arguments,
//! device-writable descriptors hold `fuse_out_header` plus the reply. The
//! backend parses the header, serves the op against the share directory, and
//! returns the chain used.
//!
//! This first cut is read-only: LOOKUP/GETATTR/OPEN/READ/OPENDIR/READDIR/
//! READLINK/STATFS/ACCESS and the no-op FSYNC/FLUSH are implemented; the
//! mutating operations answer `ENOSYS`. It is enough for a snapshot or cache
//! share, not (yet) for an output or drive share.
//!
//! Request paths are resolved relative to the share root and never escape it:
//! lookup names are a single component and `..`/absolute paths are refused, so
//! a guest cannot name a file outside the directory it was given. Symlink
//! targets are returned verbatim (READLINK) and are not followed, because the
//! read-only operations that could follow them (OPEN) refuse non-regular
//! files.

const std = @import("std");
const linux = std.os.linux;
const vhost_user = @import("vhost_user.zig");
const wantfs = @import("wantfs");
const stores = @import("stores");
const fs = @import("fs.zig");

// ---- virtio-fs / vhost-user constants -------------------------------------

/// VIRTIO_F_VERSION_1: the backend speaks modern virtio.
const VIRTIO_F_VERSION_1: u64 = 1 << 32;
/// VIRTIO_FS_F_NOTIFICATION: the device may send driver notifications. We
/// never do, but advertising it is what QEMU's vhost-user-fs expects.
const VIRTIO_FS_F_NOTIFICATION: u64 = 1 << 0;
const VHOST_USER_F_PROTOCOL_FEATURES = vhost_user.VHOST_USER_F_PROTOCOL_FEATURES;
const VHOST_USER_PROTOCOL_F_CONFIG = vhost_user.VHOST_USER_PROTOCOL_F_CONFIG;

/// virtio-fs has a high-priority queue (0) and one or more request queues
/// starting at 1. This backend serves one request queue.
const MAX_QUEUE_NUM: usize = 2;
const hiprio_queue: usize = 0;
const request_queue: usize = 1;
const num_request_queues: u32 = 1;

/// FsConfig is `struct virtio_fs_config`.
const FsConfig = extern struct {
    tag: [36]u8 = @splat(0),
    num_request_queues: u32 = 0,
};

/// The largest guest request we reassemble and the largest reply we build.
/// A write request is `fuse_in_header + fuse_write_in + data`, so `max_in`
/// carries the header and args past `max_reply`.
const max_reply: usize = 1 << 20;
const max_in: usize = max_reply + (1 << 12);

// ---- FUSE wire ------------------------------------------------------------

const fuse_major: u32 = 7;
const fuse_minor: u32 = 31;
const root_nodeid: u64 = 1;
const in_header_bytes: usize = 40;
const out_header_bytes: usize = 16;

const Opcode = enum(u32) {
    lookup = 1,
    forget = 2,
    getattr = 3,
    setattr = 4,
    readlink = 5,
    symlink = 6,
    mknod = 8,
    mkdir = 9,
    unlink = 10,
    rmdir = 11,
    rename = 12,
    link = 13,
    open = 14,
    read = 15,
    write = 16,
    statfs = 17,
    release = 18,
    fsync = 20,
    flush = 25,
    init = 26,
    opendir = 27,
    readdir = 28,
    releasedir = 29,
    fsyncdir = 30,
    access = 34,
    create = 35,
    interrupt = 36,
    destroy = 38,
    batch_forget = 42,
    rename2 = 45,
    lseek = 46,
    _,
};

const err_ok: i32 = 0;
const err_perm: i32 = -1;
const err_noent: i32 = -2;
const err_io: i32 = -5;
const err_badf: i32 = -9;
const err_acces: i32 = -13;
const err_notdir: i32 = -20;
const err_isdir: i32 = -21;
const err_inval: i32 = -22;
const err_nosys: i32 = -38;

/// `fuse_init_out.flags` bits we support.
const fuse_big_writes: u32 = 1 << 5;
const fuse_max_pages: u32 = 1 << 22;

/// `fuse_setattr_in.valid` bits we act on.
const fatr_mode: u32 = 1 << 0;
const fatr_uid: u32 = 1 << 1;
const fatr_gid: u32 = 1 << 2;
const fatr_size: u32 = 1 << 3;
const fatr_atime: u32 = 1 << 4;
const fatr_mtime: u32 = 1 << 5;
const fatr_fh: u32 = 1 << 6;
const fatr_ctime: u32 = 1 << 10;

/// Linux `O_*` bits carried in `fuse_open_in.flags` (asm-generic numbering).
const o_accmode: u32 = 3;
const o_wronly: u32 = 1;
const o_rdwr: u32 = 2;
const o_creat: u32 = 0o100;
const o_excl: u32 = 0o200;
const o_trunc: u32 = 0o1000;

const InHeader = extern struct {
    len: u32 = 0,
    opcode: u32 = 0,
    unique: u64 = 0,
    nodeid: u64 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    pid: u32 = 0,
    total_extlen: u16 = 0,
    padding: u16 = 0,
};

const OutHeader = extern struct {
    len: u32 = 0,
    err: i32 = 0,
    unique: u64 = 0,
};

const Attr = extern struct {
    ino: u64 = 0,
    size: u64 = 0,
    blocks: u64 = 0,
    atime: u64 = 0,
    mtime: u64 = 0,
    ctime: u64 = 0,
    atimensec: u32 = 0,
    mtimensec: u32 = 0,
    ctimensec: u32 = 0,
    mode: u32 = 0,
    nlink: u32 = 1,
    uid: u32 = 0,
    gid: u32 = 0,
    rdev: u32 = 0,
    blksize: u32 = 4096,
    flags: u32 = 0,
};

const EntryOut = extern struct {
    nodeid: u64 = 0,
    generation: u64 = 0,
    entry_valid: u64 = 0,
    attr_valid: u64 = 0,
    entry_valid_nsec: u32 = 0,
    attr_valid_nsec: u32 = 0,
    attr: Attr = .{},
};

const AttrOut = extern struct {
    attr_valid: u64 = 0,
    attr_valid_nsec: u32 = 0,
    dummy: u32 = 0,
    attr: Attr = .{},
};

const ForgetIn = extern struct {
    nlookup: u64 = 0,
};

const ForgetOne = extern struct {
    nodeid: u64 = 0,
    nlookup: u64 = 0,
};

const BatchForgetIn = extern struct {
    count: u32 = 0,
    dummy: u32 = 0,
};

const GetattrIn = extern struct {
    getattr_flags: u32 = 0,
    dummy: u32 = 0,
    fh: u64 = 0,
};

const OpenIn = extern struct {
    flags: u32 = 0,
    open_flags: u32 = 0,
};

const OpenOut = extern struct {
    fh: u64 = 0,
    open_flags: u32 = 0,
    backing_id: i32 = 0,
};

const ReadIn = extern struct {
    fh: u64 = 0,
    offset: u64 = 0,
    size: u32 = 0,
    read_flags: u32 = 0,
    lock_owner: u64 = 0,
    flags: u32 = 0,
    padding: u32 = 0,
};

const LseekIn = extern struct {
    fh: u64 = 0,
    offset: u64 = 0,
    whence: u32 = 0,
    padding: u32 = 0,
};

const LseekOut = extern struct {
    offset: u64 = 0,
};

const ReleaseIn = extern struct {
    fh: u64 = 0,
    flags: u32 = 0,
    release_flags: u32 = 0,
    lock_owner: u64 = 0,
};

const AccessIn = extern struct {
    mask: u32 = 0,
    padding: u32 = 0,
};

const WriteIn = extern struct {
    fh: u64 = 0,
    offset: u64 = 0,
    size: u32 = 0,
    write_flags: u32 = 0,
    lock_owner: u64 = 0,
    flags: u32 = 0,
    padding: u32 = 0,
};

const WriteOut = extern struct {
    size: u32 = 0,
    padding: u32 = 0,
};

const SetattrIn = extern struct {
    valid: u32 = 0,
    padding: u32 = 0,
    fh: u64 = 0,
    size: u64 = 0,
    lock_owner: u64 = 0,
    atime: u64 = 0,
    mtime: u64 = 0,
    ctime: u64 = 0,
    atimensec: u32 = 0,
    mtimensec: u32 = 0,
    ctimensec: u32 = 0,
    mode: u32 = 0,
    unused4: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    unused5: u32 = 0,
};

const CreateIn = extern struct {
    flags: u32 = 0,
    mode: u32 = 0,
    umask: u32 = 0,
    open_flags: u32 = 0,
};

const CreateOut = extern struct {
    entry: EntryOut = .{},
    open: OpenOut = .{},
};

const MknodIn = extern struct {
    mode: u32 = 0,
    rdev: u32 = 0,
    umask: u32 = 0,
    padding: u32 = 0,
};

const MkdirIn = extern struct {
    mode: u32 = 0,
    umask: u32 = 0,
};

const RenameIn = extern struct {
    newdir: u64 = 0,
};

const LinkIn = extern struct {
    oldnodeid: u64 = 0,
};

const Rename2In = extern struct {
    newdir: u64 = 0,
    flags: u32 = 0,
    padding: u32 = 0,
};

const InitIn = extern struct {
    major: u32 = 0,
    minor: u32 = 0,
    max_readahead: u32 = 0,
    flags: u32 = 0,
    flags2: u32 = 0,
    unused: [11]u32 = @splat(0),
};

const InitOut = extern struct {
    major: u32 = 0,
    minor: u32 = 0,
    max_readahead: u32 = 0,
    flags: u32 = 0,
    max_background: u16 = 0,
    congestion_threshold: u16 = 0,
    max_write: u32 = 0,
    time_gran: u32 = 0,
    max_pages: u16 = 0,
    map_alignment: u16 = 0,
    flags2: u32 = 0,
    max_stack_depth: u32 = 0,
    request_timeout: u16 = 0,
    unused: [11]u16 = @splat(0),
};

const Kstatfs = extern struct {
    blocks: u64 = 0,
    bfree: u64 = 0,
    bavail: u64 = 0,
    files: u64 = 0,
    ffree: u64 = 0,
    bsize: u32 = 4096,
    namelen: u32 = 255,
    frsize: u32 = 4096,
    padding: u32 = 0,
    spare: [6]u32 = @splat(0),
};

const StatfsOut = extern struct {
    st: Kstatfs = .{},
};

const Dirent = extern struct {
    ino: u64 = 0,
    off: u64 = 0,
    namelen: u32 = 0,
    type: u32 = 0,
};

const dirent_name_offset: usize = 24;

fn get(comptime T: type, buf: []const u8, off: usize) T {
    var v: T = undefined;
    @memcpy(std.mem.asBytes(&v), buf[off..][0..@sizeOf(T)]);
    return v;
}

fn put(comptime T: type, buf: []u8, off: usize, v: T) void {
    @memcpy(buf[off..][0..@sizeOf(T)], std.mem.asBytes(&v));
}

fn cstr(buf: []const u8, off: usize) ?[]const u8 {
    if (off > buf.len) return null;
    const rest = buf[off..];
    const end = std.mem.indexOfScalar(u8, rest, 0) orelse return null;
    return rest[0..end];
}

/// validName reports whether `name` is a single, non-special path component.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 255) return false;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return true;
}

// ---- the filesystem -------------------------------------------------------

/// Fs is the share directory and the node/file tables that map FUSE's nodeid
/// and fh names onto host paths and open files.
const Fs = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// entries is the filesystem mount table, longest prefix first, with the
    /// root (prefix "") last so it catches every path no other mount owns.
    entries: []Entry,
    /// nodes owns the filesystem's stable inode table. Nodes live until the
    /// share is destroyed; FORGET and unlink never recycle their ids.
    nodes: std.AutoHashMapUnmanaged(u64, *Node) = .empty,
    /// by_path indexes the names currently attached to nodes.
    by_path: std.StringHashMapUnmanaged(u64) = .empty,
    /// files maps a FUSE file handle to the mount that owns it and the overlay
    /// descriptor it names.
    files: std.AutoHashMapUnmanaged(u64, FileHandle) = .empty,
    dirs: std.AutoHashMapUnmanaged(u64, DirHandle) = .empty,
    next_node: u64 = 2,
    next_fh: u64 = 1,

    const Node = struct {
        /// path is the node's path relative to the share root; "" is the root.
        path: []u8,
        nlookup: u64,
    };

    /// Entry is one mount: its guest path (no leading or trailing slash, "" for
    /// the root) and the overlay backing it.
    const Entry = struct {
        prefix: []u8,
        ovl: fs.Overlay,
        root: ?std.Io.Dir,
    };

    const FileHandle = struct { entry: usize, fd: i64 };

    const DirHandle = struct {
        entries: []DirEntry,
    };

    const DirEntry = struct {
        name: []u8,
        ino: u64,
        type: u32,
    };

    const Route = struct { entry: usize, rel: []const u8 };

    fn normPrefix(alloc: std.mem.Allocator, dst: []const u8) ![]u8 {
        var s = dst;
        while (s.len > 0 and s[0] == '/') s = s[1..];
        while (s.len > 0 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
        return alloc.dupe(u8, s);
    }

    fn init(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, mounts: []const Mount) !Fs {
        const entries = try alloc.alloc(Entry, mounts.len);
        var built: usize = 0;
        errdefer {
            for (entries[0..built]) |*e| {
                e.ovl.deinit();
                if (e.root) |r| r.close(io);
                alloc.free(e.prefix);
            }
            alloc.free(entries);
        }
        for (mounts, 0..) |m, i| {
            const root: ?std.Io.Dir = if (m.upper_path) |p| try std.Io.Dir.cwd().openDir(io, p, .{ .iterate = true }) else null;
            const ovl = try fs.Overlay.init(alloc, io, ro, m.lower, root);
            var ov = ovl;
            ov.read_only = m.read_only;
            entries[i] = .{ .prefix = try normPrefix(alloc, m.dst), .ovl = ov, .root = root };
            built += 1;
        }
        // Longest prefix first, so `route` picks the most specific mount; the
        // root (prefix "") is last and catches everything else.
        std.mem.sort(Entry, entries, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return a.prefix.len > b.prefix.len;
            }
        }.lt);
        var self = Fs{ .alloc = alloc, .io = io, .entries = entries };
        const root_node = try alloc.create(Node);
        root_node.* = .{ .path = try alloc.dupe(u8, ""), .nlookup = 1 };
        try self.nodes.put(alloc, root_nodeid, root_node);
        try self.by_path.put(alloc, root_node.path, root_nodeid);
        return self;
    }

    fn deinit(self: *Fs) void {
        var it = self.nodes.valueIterator();
        while (it.next()) |n| {
            self.alloc.free(n.*.path);
            self.alloc.destroy(n.*);
        }
        self.nodes.deinit(self.alloc);
        self.by_path.deinit(self.alloc);
        self.files.deinit(self.alloc);
        var dit = self.dirs.valueIterator();
        while (dit.next()) |d| {
            for (d.entries) |e| self.alloc.free(e.name);
            self.alloc.free(d.entries);
        }
        self.dirs.deinit(self.alloc);
        for (self.entries) |*e| {
            e.ovl.deinit();
            if (e.root) |r| r.close(self.io);
            self.alloc.free(e.prefix);
        }
        self.alloc.free(self.entries);
    }

    fn node(self: *Fs, id: u64) ?*Node {
        return self.nodes.get(id);
    }

    /// route returns the mount governing `path` (a guest-relative path, "" for
    /// the root) and the path relative to that mount's overlay root.
    fn route(self: *Fs, path: []const u8) ?Route {
        for (self.entries, 0..) |e, i| {
            if (e.prefix.len == 0) return .{ .entry = i, .rel = path };
            if (path.len == e.prefix.len and std.mem.eql(u8, path, e.prefix)) return .{ .entry = i, .rel = "" };
            if (path.len > e.prefix.len and std.mem.startsWith(u8, path, e.prefix) and path[e.prefix.len] == '/')
                return .{ .entry = i, .rel = path[e.prefix.len + 1 ..] };
        }
        return null;
    }

    /// register turns an allocated relative path into a stable node id,
    /// deduping by path. It takes ownership of `path` on success (freeing it
    /// on a dedup hit) and counts the lookup. On error the caller still owns
    /// `path`. Node ids are never recycled during the share's lifetime.
    fn register(self: *Fs, path: []u8) !u64 {
        if (self.by_path.get(path)) |id| {
            self.alloc.free(path);
            if (self.nodes.get(id)) |n| n.nlookup += 1;
            return id;
        }
        const id = self.next_node;
        self.next_node += 1;
        const n = try self.alloc.create(Node);
        n.* = .{ .path = path, .nlookup = 1 };
        self.nodes.put(self.alloc, id, n) catch |e| {
            self.alloc.destroy(n);
            return e;
        };
        self.by_path.put(self.alloc, n.path, id) catch |e| {
            _ = self.nodes.remove(id);
            self.alloc.destroy(n);
            return e;
        };
        return id;
    }

    /// forget drops lookup references but retains the node and its stable id.
    /// A later LOOKUP or READDIR therefore observes the same inode.
    fn forget(self: *Fs, id: u64, n: u64) void {
        const node_ptr = self.nodes.get(id) orelse return;
        node_ptr.nlookup -|= n;
    }

    /// detachSubtree removes names at `prefix` or below it without destroying
    /// their nodes. Recreating a name gets a new inode; open handles and
    /// outstanding FUSE references to an unlinked node keep their identity.
    fn detachSubtree(self: *Fs, prefix: []const u8) void {
        var it = self.nodes.iterator();
        while (it.next()) |e| {
            const p = e.value_ptr.*.path;
            if ((p.len == prefix.len and std.mem.eql(u8, p, prefix)) or
                (p.len > prefix.len and std.mem.startsWith(u8, p, prefix) and p[prefix.len] == '/'))
                _ = self.by_path.remove(p);
        }
    }

    /// moveSubtree attaches an entire renamed directory tree at its new path
    /// while preserving every node id. The destination's old names are first
    /// detached, matching rename's replacement semantics.
    fn moveSubtree(self: *Fs, old: []const u8, new: []const u8) !void {
        self.detachSubtree(new);
        var it = self.nodes.iterator();
        while (it.next()) |e| {
            const node_ptr = e.value_ptr.*;
            const p = node_ptr.path;
            const suffix = if (p.len == old.len and std.mem.eql(u8, p, old))
                p[p.len..]
            else if (p.len > old.len and std.mem.startsWith(u8, p, old) and p[old.len] == '/')
                p[old.len..]
            else
                continue;
            const moved = if (suffix.len == 0)
                try self.alloc.dupe(u8, new)
            else
                try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ new, suffix });
            _ = self.by_path.remove(p);
            node_ptr.path = moved;
            self.by_path.put(self.alloc, moved, e.key_ptr.*) catch |err| {
                self.alloc.free(p);
                return err;
            };
            self.alloc.free(p);
        }
    }

    fn childPath(self: *Fs, parent: *const Node, name: []const u8) ![]u8 {
        if (parent.path.len == 0) return self.alloc.dupe(u8, name);
        return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ parent.path, name });
    }

    fn childPathRel(self: *Fs, parent_path: []const u8, name: []const u8) ![]u8 {
        if (parent_path.len == 0) return self.alloc.dupe(u8, name);
        return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ parent_path, name });
    }

    fn addFile(self: *Fs, entry: usize, fd: i64) u64 {
        const fh = self.next_fh;
        self.next_fh += 1;
        self.files.put(self.alloc, fh, .{ .entry = entry, .fd = fd }) catch {};
        return fh;
    }

    fn readFh(self: *Fs, fh: u64, buf: []u8, offset: u64) i64 {
        const h = self.files.get(fh) orelse return err_badf;
        return self.entries[h.entry].ovl.readRel(h.fd, buf, offset);
    }

    fn writeFh(self: *Fs, fh: u64, bytes: []const u8, offset: u64) i64 {
        const h = self.files.get(fh) orelse return err_badf;
        return self.entries[h.entry].ovl.writeRel(h.fd, bytes, offset);
    }

    fn closeFh(self: *Fs, fh: u64) void {
        if (self.files.fetchRemove(fh)) |kv| _ = self.entries[kv.value.entry].ovl.closeRel(kv.value.fd);
    }

    fn fstatFh(self: *Fs, fh: u64, out: *fs.Stat) i64 {
        const h = self.files.get(fh) orelse return err_badf;
        return self.entries[h.entry].ovl.fstatRel(h.fd, out);
    }

    fn statPath(self: *Fs, path: []const u8, out: *fs.Stat) i32 {
        // The share root itself is synthesized: no mount owns the empty path
        // (a mount table holds only the named submounts), but the kernel must
        // be able to stat and traverse the root to reach them.
        if (self.route(path)) |r| {
            const rc = self.entries[r.entry].ovl.statRel(r.rel, out);
            if (rc == 0) return 0;
            if (rc != err_noent) return rc;
        }
        // A mount point's ancestors may be absent from the root layer (e.g. a
        // Debian base with no /etc/ssl). Synthesize them as directories so the
        // kernel can walk down to the mount; listPath already contributes the
        // child name.
        if (self.isMountAncestor(path)) {
            out.* = .{ .kind = 1, .mode = 0o040755 };
            return 0;
        }
        return err_noent;
    }

    /// isMountAncestor reports whether some mount's prefix is a strict
    /// descendant of `path` (so `path` is a directory on the way to it).
    fn isMountAncestor(self: *Fs, path: []const u8) bool {
        if (path.len == 0) return true;
        for (self.entries) |e| {
            if (e.prefix.len > path.len and std.mem.startsWith(u8, e.prefix, path) and e.prefix[path.len] == '/')
                return true;
        }
        return false;
    }

    /// statNode is `getattr` for one node: stat the path through the overlay
    /// and translate it.
    fn statNode(self: *Fs, id: u64, out: *Attr) i32 {
        const n = self.node(id) orelse return err_noent;
        var st: fs.Stat = .{};
        const r = self.statPath(n.path, &st);
        if (r != 0) return r;
        out.* = attrFromOverlay(st, id);
        return 0;
    }

    fn pushName(self: *Fs, names: *std.ArrayListUnmanaged([]const u8), name: []const u8) !void {
        for (names.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
        }
        try names.append(self.alloc, try self.alloc.dupe(u8, name));
    }

    /// listPath appends the names of `path`'s children: the owning mount's own
    /// entries plus the immediate names of any submount rooted under it.
    fn listPath(self: *Fs, path: []const u8, names: *std.ArrayListUnmanaged([]const u8), kinds: *std.StringHashMapUnmanaged(u8)) !void {
        if (self.route(path)) |r| try self.entries[r.entry].ovl.listRelTyped(r.rel, names, kinds);
        for (self.entries) |e| {
            if (e.prefix.len == 0) continue;
            if (path.len == 0) {
                const end = std.mem.indexOfScalar(u8, e.prefix, '/') orelse e.prefix.len;
                try self.pushName(names, e.prefix[0..end]);
                for (names.items) |name| if (std.mem.eql(u8, name, e.prefix[0..end])) {
                    try kinds.put(self.alloc, name, 1);
                    break;
                };
            } else if (e.prefix.len > path.len and std.mem.startsWith(u8, e.prefix, path) and e.prefix[path.len] == '/') {
                const rest = e.prefix[path.len + 1 ..];
                const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
                try self.pushName(names, rest[0..end]);
                for (names.items) |name| if (std.mem.eql(u8, name, rest[0..end])) {
                    try kinds.put(self.alloc, name, 1);
                    break;
                };
            }
        }
    }

    fn mkdirPath(self: *Fs, path: []const u8) i32 {
        const r = self.route(path) orelse return err_noent;
        return self.entries[r.entry].ovl.mkdirRel(r.rel);
    }
    fn setModePath(self: *Fs, path: []const u8, mode: u32) i32 {
        const r = self.route(path) orelse return err_noent;
        return self.entries[r.entry].ovl.setModeRel(r.rel, mode);
    }
    fn unlinkPath(self: *Fs, path: []const u8) i32 {
        const r = self.route(path) orelse return err_noent;
        return self.entries[r.entry].ovl.unlinkRel(r.rel);
    }
    fn rmdirPath(self: *Fs, path: []const u8) i32 {
        const r = self.route(path) orelse return err_noent;
        return self.entries[r.entry].ovl.rmdirRel(r.rel);
    }
    fn renamePath(self: *Fs, old: []const u8, new: []const u8) i32 {
        const ro = self.route(old) orelse return err_noent;
        const rn = self.route(new) orelse return err_noent;
        if (ro.entry != rn.entry) return err_nosys; // cross-mount rename: unsupported
        return self.entries[ro.entry].ovl.renameRel(ro.rel, rn.rel);
    }
    fn linkPath(self: *Fs, old: []const u8, new: []const u8) i32 {
        const ro = self.route(old) orelse return err_noent;
        const rn = self.route(new) orelse return err_noent;
        if (ro.entry != rn.entry) return err_nosys; // cross-mount link: unsupported
        return self.entries[ro.entry].ovl.linkRel(ro.rel, rn.rel);
    }
    fn readlinkPath(self: *Fs, path: []const u8, buf: []u8) i64 {
        const r = self.route(path) orelse return err_noent;
        return self.entries[r.entry].ovl.readlinkRel(r.rel, buf);
    }
    fn truncatePath(self: *Fs, path: []const u8, len: u64) i32 {
        const r = self.route(path) orelse return err_noent;
        return self.entries[r.entry].ovl.truncateRel(r.rel, len);
    }
    fn accessPath(self: *Fs, path: []const u8) i32 {
        const r = self.route(path) orelse return err_noent;
        return self.entries[r.entry].ovl.accessRel(r.rel);
    }
    fn symlinkPath(self: *Fs, target: []const u8, path: []const u8) i32 {
        const r = self.route(path) orelse return err_noent;
        return self.entries[r.entry].ovl.symlinkRel(target, r.rel);
    }

    fn attrFromOverlay(st: fs.Stat, ino: u64) Attr {
        const kind_mode: u32 = switch (st.kind) {
            1 => 0o040000, // directory
            2 => 0o120000, // symlink
            3 => 0o020000, // character device
            4 => 0o060000, // block device
            5 => 0o010000, // fifo
            6 => 0o140000, // socket
            else => 0o100000, // regular
        };
        return .{
            .ino = ino,
            .size = if (st.kind == 1) 0 else st.size,
            .blocks = (st.size + 511) / 512,
            .nlink = st.nlink,
            .mode = kind_mode | (st.mode & 0o7777),
            .uid = st.uid,
            .gid = st.gid,
        };
    }
};

fn errnoOf(e: anyerror) i32 {
    return switch (e) {
        error.FileNotFound, error.NotDir, error.BadPathName => err_noent,
        error.AccessDenied, error.PermissionDenied => err_acces,
        error.IsDir => err_isdir,
        error.NameTooLong => err_inval,
        else => err_io,
    };
}

// ---- the backend ----------------------------------------------------------

/// Mount is one entry in a machine's filesystem mount table: the guest path it
/// is mounted at and the overlay backing it.
pub const Mount = struct {
    /// dst is the guest-absolute mount point ("\/" for the root).
    dst: []const u8,
    /// lower is the read-only snapshot shadowed by the upper, or null.
    lower: ?wantfs.Segment = null,
    /// upper_path is the writable host directory, or null for read-only.
    upper_path: ?[]const u8 = null,
    /// read_only refuses every mutation (a read-only host directory).
    read_only: bool = false,
};

/// Config parameterizes one filesystem device: the mount table it serves and
/// the store its snapshot lowers are read from.
pub const Config = struct {
    /// mounts is the mount table; one entry should be the root at "/".
    mounts: []const Mount,
    /// ro reads the lower snapshots from the store.
    ro: stores.RO,
    /// tag is the virtio-fs tag the guest mounts (root, fs0, ...).
    tag: []const u8,
};

/// Backend is one connected share: the guest memory, the two vrings, and the
/// filesystem. It is single-threaded: one connection thread drains the request
/// ring and services control messages.
const Backend = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    mem: vhost_user.GuestMem,
    vrings: [MAX_QUEUE_NUM]vhost_user.Vring = .{ .{}, .{} },
    config: FsConfig = .{},
    fs: Fs,
    in_buf: []u8,
    out_buf: []u8,
    /// outs and n_outs are the current chain's writable descriptors, filled by
    /// `gather` and consumed by `finish`.
    /// One header plus up to 256 data pages, with one spare descriptor.
    outs: [258][]u8 = undefined,
    n_outs: usize = 0,
    out_cap: usize = 0,

    fn init(alloc: std.mem.Allocator, io: std.Io, cfg: Config) !Backend {
        var config = FsConfig{ .num_request_queues = num_request_queues };
        const n = @min(cfg.tag.len, config.tag.len);
        @memcpy(config.tag[0..n], cfg.tag[0..n]);
        return .{
            .alloc = alloc,
            .io = io,
            .mem = .{ .alloc = alloc },
            .config = config,
            .fs = try Fs.init(alloc, io, cfg.ro, cfg.mounts),
            .in_buf = try alloc.alloc(u8, max_in),
            .out_buf = try alloc.alloc(u8, max_reply + out_header_bytes),
        };
    }

    fn deinit(self: *Backend) void {
        for (&self.vrings) |*v| v.close();
        self.mem.deinit();
        self.fs.deinit();
        self.alloc.free(self.in_buf);
        self.alloc.free(self.out_buf);
    }

    /// gather walks a descriptor chain, copying readable descriptors into
    /// `in_buf` and recording the writable ones in `outs`.
    fn gather(self: *Backend, v: *vhost_user.Vring, head: u16) bool {
        var idx = head;
        var in_len: usize = 0;
        self.n_outs = 0;
        self.out_cap = 0;
        var hops: usize = 0;
        while (hops < 256) : (hops += 1) {
            const d = v.descAt(&self.mem, idx) orelse return false;
            const base = self.mem.regionForGpa(d.addr) orelse return false;
            if (d.flags & vhost_user.VRING_DESC_F_WRITE != 0) {
                if (self.n_outs == self.outs.len) return false;
                self.outs[self.n_outs] = base[0..d.len];
                self.n_outs += 1;
                self.out_cap += d.len;
            } else {
                const room = self.in_buf.len - in_len;
                const n = @min(d.len, room);
                @memcpy(self.in_buf[in_len..][0..n], base[0..n]);
                in_len += n;
            }
            if (d.flags & vhost_user.VRING_DESC_F_NEXT == 0) break;
            idx = d.next;
        }
        return in_len > 0;
    }

    fn handle(self: *Backend, v: *vhost_user.Vring, head: u16) void {
        if (!self.gather(v, head) or self.in_buf.len < in_header_bytes) {
            v.addUsed(&self.mem, head, 0);
            return;
        }
        const in = get(InHeader, self.in_buf, 0);
        const body = self.in_buf[0..@min(@as(usize, in.len), self.in_buf.len)];
        const args = body[in_header_bytes..];
        const op: Opcode = @fromBackingInt(@intCast(in.opcode));

        // FORGET, BATCH_FORGET, and INTERRUPT have no reply.
        switch (op) {
            .forget => {
                if (args.len >= @sizeOf(ForgetIn)) {
                    const f = get(ForgetIn, args, 0);
                    self.fs.forget(in.nodeid, f.nlookup);
                }
                v.addUsed(&self.mem, head, 0);
                return;
            },
            .batch_forget => {
                if (args.len >= @sizeOf(BatchForgetIn)) {
                    const bf = get(BatchForgetIn, args, 0);
                    var off: usize = @sizeOf(BatchForgetIn);
                    var i: u32 = 0;
                    while (i < bf.count and off + @sizeOf(ForgetOne) <= args.len) : (i += 1) {
                        const one = get(ForgetOne, args, off);
                        self.fs.forget(one.nodeid, one.nlookup);
                        off += @sizeOf(ForgetOne);
                    }
                }
                v.addUsed(&self.mem, head, 0);
                return;
            },
            .interrupt => {
                v.addUsed(&self.mem, head, 0);
                return;
            },
            else => {},
        }

        const r = self.dispatch(op, in, args);
        self.finish(v, head, in.unique, r.err, r.len);
    }

    const Reply = struct { err: i32 = err_ok, len: usize = 0 };

    fn dispatch(self: *Backend, op: Opcode, in: InHeader, args: []const u8) Reply {
        switch (op) {
            .init => {
                if (args.len < @sizeOf(InitIn)) return .{ .err = err_inval };
                const ii = get(InitIn, args, 0);
                const out = InitOut{
                    .major = fuse_major,
                    .minor = @min(ii.minor, fuse_minor),
                    .max_readahead = ii.max_readahead,
                    .flags = ii.flags & (fuse_big_writes | fuse_max_pages),
                    .max_background = 12,
                    .congestion_threshold = 9,
                    .max_write = max_reply,
                    .time_gran = 1,
                    .max_pages = 256,
                };
                put(InitOut, self.out_buf, out_header_bytes, out);
                return .{ .len = @sizeOf(InitOut) };
            },
            .destroy => return .{},
            .lookup => {
                if (in.nodeid == 0) return .{ .err = err_inval };
                const name = cstr(args, 0) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (name.len == 0 or name.len > 255 or std.mem.indexOfScalar(u8, name, '/') != null or
                    std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))
                    return .{ .err = err_inval };
                const path = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                var st: fs.Stat = .{};
                const r = self.fs.statPath(path, &st);
                if (r != 0) {
                    self.fs.alloc.free(path);
                    return .{ .err = r };
                }
                const id = self.fs.register(path) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                var e: EntryOut = .{ .nodeid = id };
                e.attr = Fs.attrFromOverlay(st, id);
                put(EntryOut, self.out_buf, out_header_bytes, e);
                return .{ .len = @sizeOf(EntryOut) };
            },
            .getattr => {
                var a: Attr = .{};
                const r = self.fs.statNode(in.nodeid, &a);
                if (r != 0) return .{ .err = r };
                put(AttrOut, self.out_buf, out_header_bytes, .{ .attr = a });
                return .{ .len = @sizeOf(AttrOut) };
            },
            .readlink => {
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                const cap = @min(self.out_cap, self.out_buf.len) -| out_header_bytes;
                const buf = self.out_buf[out_header_bytes..][0..cap];
                const got = self.fs.readlinkPath(n.path, buf);
                if (got < 0) return .{ .err = @intCast(got) };
                return .{ .len = @intCast(got) };
            },
            .open => {
                if (args.len < @sizeOf(OpenIn)) return .{ .err = err_inval };
                const oi = get(OpenIn, args, 0);
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                // openRel performs the authoritative type check while opening
                // the file. A separate statPath here rereads the same wantfs
                // metadata for every compiler input.
                const open_r = self.fs.route(n.path) orelse return .{ .err = err_noent };
                const fd = self.fs.entries[open_r.entry].ovl.openRel(open_r.rel, oi.flags);
                if (fd < 0) return .{ .err = @intCast(fd) };
                const fh = self.fs.addFile(open_r.entry, fd);
                put(OpenOut, self.out_buf, out_header_bytes, .{ .fh = fh });
                return .{ .len = @sizeOf(OpenOut) };
            },
            .read => {
                if (args.len < @sizeOf(ReadIn)) return .{ .err = err_inval };
                const ri = get(ReadIn, args, 0);
                const cap = @min(@min(self.out_cap, self.out_buf.len) -| out_header_bytes, ri.size);
                const buf = self.out_buf[out_header_bytes..][0..cap];
                const got = self.fs.readFh(ri.fh, buf, ri.offset);
                if (got < 0) return .{ .err = @intCast(got) };
                return .{ .len = @intCast(got) };
            },
            .release => {
                if (args.len < @sizeOf(ReleaseIn)) return .{ .err = err_inval };
                const ri = get(ReleaseIn, args, 0);
                self.fs.closeFh(ri.fh);
                return .{};
            },
            .flush, .fsync, .fsyncdir => return .{},
            .opendir => {
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                var st: fs.Stat = .{};
                const sr = self.fs.statPath(n.path, &st);
                if (sr != 0) return .{ .err = sr };
                if (st.kind != 1) return .{ .err = err_notdir };

                const fh = self.fs.next_fh;
                self.fs.next_fh += 1;
                self.fs.dirs.put(self.fs.alloc, fh, .{ .entries = &.{} }) catch return .{ .err = err_io };
                put(OpenOut, self.out_buf, out_header_bytes, .{ .fh = fh });
                return .{ .len = @sizeOf(OpenOut) };
            },
            .readdir => {
                if (args.len < @sizeOf(ReadIn)) return .{ .err = err_inval };
                const ri = get(ReadIn, args, 0);
                const dh = self.fs.dirs.getPtr(ri.fh) orelse return .{ .err = err_badf };
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (ri.offset == 0) {
                    // A directory may change after OPENDIR. Rebuild at every
                    // initial read/rewind so package walkers never hash the
                    // empty listing captured before extraction.
                    const fresh = self.buildDirEntries(n) catch return .{ .err = err_io };
                    for (dh.entries) |e| {
                        self.fs.forget(e.ino, 1);
                        self.fs.alloc.free(e.name);
                    }
                    self.fs.alloc.free(dh.entries);
                    dh.entries = fresh;
                }
                const cap = @min(self.out_cap, self.out_buf.len) -| out_header_bytes;
                const out = self.out_buf[out_header_bytes..][0..cap];
                return .{ .len = self.emitDirents(dh, in.nodeid, ri.offset, out) };
            },
            .lseek => {
                if (args.len < @sizeOf(LseekIn)) return .{ .err = err_inval };
                const li = get(LseekIn, args, 0);
                // Zig's directory walker rewinds with SEEK_SET before hashing.
                // The kernel carries the resulting cookie in later READDIR
                // requests, so accepting and returning it is sufficient.
                if (li.whence != 0) return .{ .err = err_inval };
                if (self.fs.dirs.get(li.fh) == null and self.fs.files.get(li.fh) == null)
                    return .{ .err = err_badf };
                put(LseekOut, self.out_buf, out_header_bytes, .{ .offset = li.offset });
                return .{ .len = @sizeOf(LseekOut) };
            },
            .releasedir => {
                if (args.len < @sizeOf(ReleaseIn)) return .{ .err = err_inval };
                const ri = get(ReleaseIn, args, 0);
                if (self.fs.dirs.fetchRemove(ri.fh)) |kv| {
                    for (kv.value.entries) |e| {
                        self.fs.forget(e.ino, 1);
                        self.fs.alloc.free(e.name);
                    }
                    self.fs.alloc.free(kv.value.entries);
                }
                return .{};
            },
            .statfs => {
                put(StatfsOut, self.out_buf, out_header_bytes, .{ .st = .{} });
                return .{ .len = @sizeOf(StatfsOut) };
            },
            .access => {
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (self.fs.accessPath(n.path) != 0) return .{ .err = err_noent };
                return .{};
            },
            .setattr => {
                if (args.len < @sizeOf(SetattrIn)) return .{ .err = err_inval };
                const si = get(SetattrIn, args, 0);
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (si.valid & fatr_size != 0) {
                    const rr = self.fs.truncatePath(n.path, si.size);
                    if (rr != 0) return .{ .err = rr };
                }
                if (si.valid & fatr_mode != 0) {
                    const mr = self.fs.setModePath(n.path, si.mode);
                    if (mr != 0) return .{ .err = mr };
                }
                var a: Attr = .{};
                const r = self.fs.statNode(in.nodeid, &a);
                if (r != 0) return .{ .err = r };
                put(AttrOut, self.out_buf, out_header_bytes, .{ .attr = a });
                return .{ .len = @sizeOf(AttrOut) };
            },
            .write => {
                if (args.len < @sizeOf(WriteIn)) return .{ .err = err_inval };
                const wi = get(WriteIn, args, 0);
                const data = args[@sizeOf(WriteIn)..];
                const n = @min(data.len, wi.size);
                const wrote = self.fs.writeFh(wi.fh, data[0..n], wi.offset);
                if (wrote < 0) return .{ .err = @intCast(wrote) };
                put(WriteOut, self.out_buf, out_header_bytes, .{ .size = @intCast(wrote) });
                return .{ .len = @sizeOf(WriteOut) };
            },
            .create => {
                if (args.len < @sizeOf(CreateIn)) return .{ .err = err_inval };
                const ci = get(CreateIn, args, 0);
                const name = cstr(args, @sizeOf(CreateIn)) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!validName(name)) return .{ .err = err_inval };
                const path = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                const cr = self.fs.route(path) orelse {
                    self.fs.alloc.free(path);
                    return .{ .err = err_noent };
                };
                const fd = self.fs.entries[cr.entry].ovl.openRel(cr.rel, ci.flags | o_creat | o_trunc);
                if (fd < 0) {
                    self.fs.alloc.free(path);
                    return .{ .err = @intCast(fd) };
                }
                _ = self.fs.setModePath(path, ci.mode);
                var st: fs.Stat = .{};
                const sr = self.fs.entries[cr.entry].ovl.fstatRel(fd, &st);
                if (sr != 0) {
                    self.fs.alloc.free(path);
                    _ = self.fs.entries[cr.entry].ovl.closeRel(fd);
                    return .{ .err = @intCast(sr) };
                }
                const id = self.fs.register(path) catch |e| {
                    self.fs.alloc.free(path);
                    _ = self.fs.entries[cr.entry].ovl.closeRel(fd);
                    return .{ .err = errnoOf(e) };
                };
                const co = CreateOut{
                    .entry = .{ .nodeid = id, .attr = Fs.attrFromOverlay(st, id) },
                    .open = .{ .fh = self.fs.addFile(cr.entry, fd) },
                };
                put(CreateOut, self.out_buf, out_header_bytes, co);
                return .{ .len = @sizeOf(CreateOut) };
            },
            .mknod => {
                if (args.len < @sizeOf(MknodIn)) return .{ .err = err_inval };
                const mi = get(MknodIn, args, 0);
                const name = cstr(args, @sizeOf(MknodIn)) orelse return .{ .err = err_inval };
                // Only regular files are created; devices/fifos are out of scope.
                if ((mi.mode & 0o170000) != 0o100000) return .{ .err = err_nosys };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!validName(name)) return .{ .err = err_inval };
                const path = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                const cr = self.fs.route(path) orelse {
                    self.fs.alloc.free(path);
                    return .{ .err = err_noent };
                };
                const fd = self.fs.entries[cr.entry].ovl.openRel(cr.rel, o_creat | o_excl);
                if (fd < 0) {
                    self.fs.alloc.free(path);
                    return .{ .err = @intCast(fd) };
                }
                _ = self.fs.entries[cr.entry].ovl.closeRel(fd);
                _ = self.fs.setModePath(path, mi.mode);
                var st: fs.Stat = .{};
                const sr = self.fs.statPath(path, &st);
                if (sr != 0) {
                    self.fs.alloc.free(path);
                    return .{ .err = sr };
                }
                const id = self.fs.register(path) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                put(EntryOut, self.out_buf, out_header_bytes, .{ .nodeid = id, .attr = Fs.attrFromOverlay(st, id) });
                return .{ .len = @sizeOf(EntryOut) };
            },
            .mkdir => {
                if (args.len < @sizeOf(MkdirIn)) return .{ .err = err_inval };
                const name = cstr(args, @sizeOf(MkdirIn)) orelse return .{ .err = err_inval };
                const mk = get(MkdirIn, args, 0);
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!validName(name)) return .{ .err = err_inval };
                const path = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                const mr = self.fs.mkdirPath(path);
                if (mr != 0) {
                    self.fs.alloc.free(path);
                    return .{ .err = mr };
                }
                _ = self.fs.setModePath(path, mk.mode);
                var st: fs.Stat = .{};
                const sr = self.fs.statPath(path, &st);
                if (sr != 0) {
                    self.fs.alloc.free(path);
                    return .{ .err = sr };
                }
                const id = self.fs.register(path) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                put(EntryOut, self.out_buf, out_header_bytes, .{ .nodeid = id, .attr = Fs.attrFromOverlay(st, id) });
                return .{ .len = @sizeOf(EntryOut) };
            },
            .unlink => {
                const name = cstr(args, 0) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!validName(name)) return .{ .err = err_inval };
                const path = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                defer self.fs.alloc.free(path);
                const rr = self.fs.unlinkPath(path);
                if (rr != 0) return .{ .err = rr };
                self.fs.detachSubtree(path);
                return .{};
            },
            .rmdir => {
                const name = cstr(args, 0) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!validName(name)) return .{ .err = err_inval };
                const path = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                defer self.fs.alloc.free(path);
                const rr = self.fs.rmdirPath(path);
                if (rr != 0) return .{ .err = rr };
                self.fs.detachSubtree(path);
                return .{};
            },
            .rename, .rename2 => {
                const base: usize = if (op == .rename2) blk: {
                    if (args.len < @sizeOf(Rename2In)) return .{ .err = err_inval };
                    break :blk @sizeOf(Rename2In);
                } else blk: {
                    if (args.len < @sizeOf(RenameIn)) return .{ .err = err_inval };
                    break :blk @sizeOf(RenameIn);
                };
                const newdir = if (op == .rename2) get(Rename2In, args, 0).newdir else get(RenameIn, args, 0).newdir;
                const oldname = cstr(args, base) orelse return .{ .err = err_inval };
                const newname = cstr(args, base + oldname.len + 1) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                const np = self.fs.node(newdir) orelse return .{ .err = err_noent };
                if (!validName(oldname) or !validName(newname)) return .{ .err = err_inval };
                const oldpath = self.fs.childPath(parent, oldname) catch return .{ .err = err_io };
                defer self.fs.alloc.free(oldpath);
                const newpath = self.fs.childPath(np, newname) catch return .{ .err = err_io };
                defer self.fs.alloc.free(newpath);
                const rr = self.fs.renamePath(oldpath, newpath);
                if (rr != 0) return .{ .err = rr };
                self.fs.moveSubtree(oldpath, newpath) catch return .{ .err = err_io };
                return .{};
            },
            .link => {
                if (args.len < @sizeOf(LinkIn)) return .{ .err = err_inval };
                const li = get(LinkIn, args, 0);
                const name = cstr(args, @sizeOf(LinkIn)) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                const old = self.fs.node(li.oldnodeid) orelse return .{ .err = err_noent };
                if (!validName(name)) return .{ .err = err_inval };
                const newpath = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                const rr = self.fs.linkPath(old.path, newpath);
                if (rr != 0) {
                    self.fs.alloc.free(newpath);
                    return .{ .err = rr };
                }
                var st: fs.Stat = .{};
                const sr = self.fs.statPath(newpath, &st);
                if (sr != 0) {
                    self.fs.alloc.free(newpath);
                    return .{ .err = sr };
                }
                const id = self.fs.register(newpath) catch |e| {
                    self.fs.alloc.free(newpath);
                    return .{ .err = errnoOf(e) };
                };
                put(EntryOut, self.out_buf, out_header_bytes, .{ .nodeid = id, .attr = Fs.attrFromOverlay(st, id) });
                return .{ .len = @sizeOf(EntryOut) };
            },
            .symlink => {
                const name = cstr(args, 0) orelse return .{ .err = err_inval };
                const target = cstr(args, name.len + 1) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!validName(name)) return .{ .err = err_inval };
                const path = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                const rr = self.fs.symlinkPath(target, path);
                if (rr != 0) {
                    self.fs.alloc.free(path);
                    return .{ .err = rr };
                }
                var st: fs.Stat = .{};
                const sr = self.fs.statPath(path, &st);
                if (sr != 0) {
                    self.fs.alloc.free(path);
                    return .{ .err = sr };
                }
                const id = self.fs.register(path) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                put(EntryOut, self.out_buf, out_header_bytes, .{ .nodeid = id, .attr = Fs.attrFromOverlay(st, id) });
                return .{ .len = @sizeOf(EntryOut) };
            },
            else => return .{ .err = err_nosys },
        }
    }

    /// buildDirEntries captures the current children of `n` with stable node
    /// ids and types. It is called at each initial READDIR or rewind.
    fn buildDirEntries(self: *Backend, n: *Fs.Node) ![]Fs.DirEntry {
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            for (names.items) |nm| self.fs.alloc.free(nm);
            names.deinit(self.fs.alloc);
        }
        var kinds: std.StringHashMapUnmanaged(u8) = .empty;
        defer kinds.deinit(self.fs.alloc);
        try self.fs.listPath(n.path, &names, &kinds);
        var list: std.ArrayListUnmanaged(Fs.DirEntry) = .empty;
        errdefer {
            for (list.items) |e| {
                self.fs.forget(e.ino, 1);
                self.fs.alloc.free(e.name);
            }
            list.deinit(self.fs.alloc);
        }
        for (names.items) |nm| {
            const name = try self.fs.alloc.dupe(u8, nm);
            const child = self.fs.childPathRel(n.path, name) catch |err| {
                self.fs.alloc.free(name);
                return err;
            };
            const id = self.fs.register(child) catch |err| {
                self.fs.alloc.free(child);
                self.fs.alloc.free(name);
                return err;
            };
            list.append(self.fs.alloc, .{ .name = name, .ino = id, .type = kindType(kinds.get(name) orelse 255) }) catch |err| {
                self.fs.forget(id, 1);
                self.fs.alloc.free(name);
                return err;
            };
        }
        return list.toOwnedSlice(self.fs.alloc);
    }

    /// emitDirents writes directory entries starting at cookie `offset`. Index
    /// 0 is ".", 1 is "..", and the real entries follow; each dirent's `off` is
    /// the next index, so the kernel can resume.
    fn emitDirents(self: *Backend, dh: *Fs.DirHandle, self_ino: u64, offset: u64, out: []u8) usize {
        _ = self;
        var written: usize = 0;
        const total: u64 = 2 + dh.entries.len;
        var index: u64 = offset;
        while (index < total) : (index += 1) {
            var name: []const u8 = undefined;
            var ino: u64 = 0;
            var typ: u32 = 0;
            if (index == 0) {
                name = ".";
                ino = self_ino;
                typ = 4;
            } else if (index == 1) {
                name = "..";
                ino = self_ino;
                typ = 4;
            } else {
                const e = dh.entries[@intCast(index - 2)];
                name = e.name;
                ino = e.ino;
                typ = e.type;
            }
            const reclen = std.mem.alignForward(usize, dirent_name_offset + name.len, 8);
            if (written + reclen > out.len) break;
            put(Dirent, out, written, .{ .ino = ino, .off = index + 1, .namelen = @intCast(name.len), .type = typ });
            @memcpy(out[written + dirent_name_offset ..][0..name.len], name);
            @memset(out[written + dirent_name_offset + name.len .. written + reclen], 0);
            written += reclen;
        }
        return written;
    }

    fn finish(self: *Backend, v: *vhost_user.Vring, head: u16, unique: u64, err: i32, payload_len: usize) void {
        var total = out_header_bytes + payload_len;
        var code = err;
        if (total > self.out_cap) {
            total = out_header_bytes;
            code = err_io;
        }
        put(OutHeader, self.out_buf, 0, .{ .len = @intCast(total), .err = code, .unique = unique });
        var off: usize = 0;
        for (self.outs[0..self.n_outs]) |s| {
            if (off >= total) break;
            const n = @min(s.len, total - off);
            @memcpy(s[0..n], self.out_buf[off..][0..n]);
            off += n;
        }
        v.addUsed(&self.mem, head, @intCast(total));
    }
};

fn kindType(kind: u8) u32 {
    return switch (kind) {
        255 => 0, // DT_UNKNOWN
        1 => 4, // directory
        2 => 10, // symlink
        3 => 2, // character device
        4 => 6, // block device
        5 => 1, // fifo
        6 => 12, // socket
        else => 8, // regular
    };
}

// ---- vhost-user serve -----------------------------------------------------

/// serve accepts one frontend connection, negotiates, and serves the request
/// queue until `stop_fd` is readable. It is started as a thread by the
/// executor, one per share.
pub fn serve(alloc: std.mem.Allocator, io: std.Io, listener_fd: i32, cfg: Config, stop_fd: i32) !void {
    const conn = (try vhost_user.waitAccept(listener_fd, stop_fd)) orelse return;
    defer _ = linux.close(conn);

    var backend = try Backend.init(alloc, io, cfg);
    defer backend.deinit();

    var buf: [4096]u8 = undefined;
    var fds: [vhost_user.MAX_MEM_REGIONS]i32 = undefined;
    while (true) {
        const r = try vhost_user.recvMessage(conn, &buf, &fds);
        if (r.n < 12) return error.ShortMessage;
        const request = std.mem.readInt(u32, buf[0..4], .little);
        const size = std.mem.readInt(u32, buf[8..12], .little);
        if (r.n < 12 + size) return error.ShortMessage;
        const body = buf[12 .. 12 + size];
        const req: vhost_user.Req = @fromBackingInt(@intCast(request));

        switch (req) {
            .set_owner, .reset_owner => {},
            .get_features => try vhost_user.sendU64Reply(conn, request, features()),
            .set_features => {},
            .get_protocol_features => try vhost_user.sendU64Reply(conn, request, VHOST_USER_PROTOCOL_F_CONFIG),
            .set_protocol_features => {},
            .set_mem_table => try backend.mem.handleMemTable(body, fds[0..r.nfds]),
            .set_vring_num => {
                if (body.len >= 8) {
                    const index = std.mem.readInt(u32, body[0..4], .little);
                    const num = std.mem.readInt(u32, body[4..8], .little);
                    if (index < MAX_QUEUE_NUM) backend.vrings[index].num = num;
                }
            },
            .set_vring_addr => {
                if (body.len >= 40) {
                    const index = std.mem.readInt(u32, body[0..4], .little);
                    if (index < MAX_QUEUE_NUM) {
                        const v = &backend.vrings[index];
                        v.desc_addr = std.mem.readInt(u64, body[8..16], .little);
                        v.used_addr = std.mem.readInt(u64, body[16..24], .little);
                        v.avail_addr = std.mem.readInt(u64, body[24..32], .little);
                    }
                }
            },
            .set_vring_base, .set_vring_enable => {
                if (body.len >= 8) {
                    const index = std.mem.readInt(u32, body[0..4], .little);
                    const num = std.mem.readInt(u32, body[4..8], .little);
                    if (index < MAX_QUEUE_NUM) {
                        if (req == .set_vring_base) {
                            backend.vrings[index].last_avail = @intCast(num);
                        } else {
                            backend.vrings[index].enabled = num == 1;
                        }
                    }
                }
            },
            .set_vring_kick, .set_vring_call, .set_vring_err => {
                if (body.len >= 4 and r.nfds >= 1) {
                    const index = std.mem.readInt(u32, body[0..4], .little);
                    if (index < MAX_QUEUE_NUM) {
                        const v = &backend.vrings[index];
                        const slot: ?*i32 = if (req == .set_vring_call) &v.call_fd else if (req == .set_vring_kick) &v.kick_fd else null;
                        if (slot) |s| {
                            if (s.* >= 0) _ = linux.close(s.*);
                            s.* = fds[0];
                        } else {
                            _ = linux.close(fds[0]);
                        }
                    } else {
                        _ = linux.close(fds[0]);
                    }
                }
            },
            .get_vring_base => try vhost_user.sendU64Reply(conn, request, 0),
            .get_queue_num => try vhost_user.sendU64Reply(conn, request, MAX_QUEUE_NUM),
            .get_config => try handleGetConfig(conn, request, &backend.config, body),
            .set_config => {},
            else => {},
        }

        // Once both queues have their eventfds and the request queue is
        // enabled, move to the service loop. QEMU sends the vring setup when
        // the guest driver starts the device.
        if (backend.vrings[request_queue].kick_fd >= 0 and
            backend.vrings[request_queue].call_fd >= 0 and
            backend.vrings[request_queue].enabled)
        {
            serviceLoop(conn, &backend, stop_fd) catch {};
            return;
        }
    }
}

fn features() u64 {
    return VIRTIO_FS_F_NOTIFICATION | VIRTIO_F_VERSION_1 | VHOST_USER_F_PROTOCOL_FEATURES;
}

fn handleGetConfig(conn: i32, request: u32, config: *const FsConfig, body: []const u8) !void {
    if (body.len < 12) return error.ShortMessage;
    const offset = std.mem.readInt(u32, body[0..4], .little);
    const size = std.mem.readInt(u32, body[4..8], .little);
    const flags = std.mem.readInt(u32, body[8..12], .little);
    if (size > body.len - 12 or size > 64) return error.ShortMessage;

    const bytes = std.mem.asBytes(config);
    var data: [64]u8 = @splat(0);
    const dev_off: usize = if (offset >= vhost_user.VHOST_USER_CONFIG_OFFSET) offset - vhost_user.VHOST_USER_CONFIG_OFFSET else offset;
    if (dev_off < bytes.len) {
        const n = @min(size, bytes.len - dev_off);
        @memcpy(data[0..n], bytes[dev_off .. dev_off + n]);
    }

    var msg: [12 + 12 + 64]u8 = undefined;
    std.mem.writeInt(u32, msg[0..4], request, .little);
    std.mem.writeInt(u32, msg[4..8], vhost_user.VERSION_FLAG | vhost_user.REPLY_FLAG, .little);
    std.mem.writeInt(u32, msg[8..12], 12 + size, .little);
    std.mem.writeInt(u32, msg[12..16], offset, .little);
    std.mem.writeInt(u32, msg[16..20], size, .little);
    std.mem.writeInt(u32, msg[20..24], flags, .little);
    @memcpy(msg[24 .. 24 + size], data[0..size]);
    try vhost_user.sendMessage(conn, msg[0 .. 24 + size]);
}

/// serviceLoop drains kicked queues and answers control messages until
/// `stop_fd` is readable.
fn serviceLoop(conn: i32, backend: *Backend, stop_fd: i32) !void {
    const epfd = try vhost_user.checkRc(@intCast(linux.epoll_create1(linux.EPOLL.CLOEXEC)));
    defer _ = linux.close(epfd);
    try vhost_user.epollAdd(epfd, conn, linux.EPOLL.IN);
    try vhost_user.epollAdd(epfd, stop_fd, linux.EPOLL.IN);
    for (backend.vrings) |v| {
        if (v.kick_fd >= 0) try vhost_user.epollAdd(epfd, v.kick_fd, linux.EPOLL.IN);
    }

    var events: [8]linux.epoll_event = undefined;
    while (true) {
        const n = linux.epoll_wait(epfd, &events, events.len, -1);
        if (linux.errno(n) == .INTR) continue;
        if (n <= 0) continue;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const fd = events[i].data.fd;
            if (fd == stop_fd) return;
            if (fd == conn) {
                serviceControl(conn, backend) catch return;
                continue;
            }
            drain(backend, fd);
        }
    }
}

fn serviceControl(conn: i32, backend: *Backend) !void {
    var buf: [4096]u8 = undefined;
    var fds: [vhost_user.MAX_MEM_REGIONS]i32 = undefined;
    const r = vhost_user.recvMessage(conn, &buf, &fds) catch return error.PeerClosed;
    if (r.n < 12) return;
    const request = std.mem.readInt(u32, buf[0..4], .little);
    const size = std.mem.readInt(u32, buf[8..12], .little);
    if (r.n < 12 + size) return;
    const body = buf[12 .. 12 + size];
    const req: vhost_user.Req = @fromBackingInt(@intCast(request));
    switch (req) {
        .get_config => try handleGetConfig(conn, request, &backend.config, body),
        .get_features => try vhost_user.sendU64Reply(conn, request, features()),
        .get_protocol_features => try vhost_user.sendU64Reply(conn, request, VHOST_USER_PROTOCOL_F_CONFIG),
        .get_queue_num => try vhost_user.sendU64Reply(conn, request, MAX_QUEUE_NUM),
        .get_vring_base => try vhost_user.sendU64Reply(conn, request, 0),
        .set_vring_enable => {
            if (body.len >= 8) {
                const index = std.mem.readInt(u32, body[0..4], .little);
                const enable = std.mem.readInt(u32, body[4..8], .little);
                if (index < MAX_QUEUE_NUM) backend.vrings[index].enabled = enable == 1;
            }
        },
        .set_vring_kick, .set_vring_call, .set_vring_err => {
            if (body.len >= 4 and r.nfds >= 1) {
                const index = std.mem.readInt(u32, body[0..4], .little);
                var kept = false;
                if (index < MAX_QUEUE_NUM) {
                    const v = &backend.vrings[index];
                    const slot: ?*i32 = if (req == .set_vring_call) &v.call_fd else if (req == .set_vring_kick) &v.kick_fd else null;
                    if (slot) |s| {
                        if (s.* >= 0) _ = linux.close(s.*);
                        s.* = fds[0];
                        kept = true;
                    }
                }
                if (!kept) _ = linux.close(fds[0]);
            }
        },
        else => {},
    }
}

/// drain services one queue's kicked chain(s).
pub fn drain(backend: *Backend, kick_fd: i32) void {
    var count: u64 = 0;
    _ = linux.read(kick_fd, std.mem.asBytes(&count).ptr, 8);

    var index: usize = 0;
    while (index < MAX_QUEUE_NUM) : (index += 1) {
        if (backend.vrings[index].kick_fd != kick_fd) continue;
        const v = &backend.vrings[index];
        while (v.popAvail(&backend.mem)) |head| backend.handle(v, head);
        return;
    }
}

test "fuse dirent layout" {
    try std.testing.expectEqual(@as(usize, 24), dirent_name_offset);
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(InHeader));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(OutHeader));
    // Force the server entry points and dispatch to be analyzed even though
    // the unit test does not run them.
    _ = &serve;
    _ = &drain;
    _ = &Backend.handle;
    _ = &Backend.dispatch;
    _ = &Backend.gather;
    _ = &Backend.finish;
    _ = &Backend.emitDirents;
    _ = &Fs.detachSubtree;
    _ = &Fs.moveSubtree;
}

test "nested submount appears under its parent directory" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "images");
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);

    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var writer = try wantfs.Writer.init(a, mem.wo());
    defer writer.deinit();
    try writer.putFile(io, "layer.tar", 0o100644, "x");
    var seg = try (try writer.flush(io)).clone(a);
    defer seg.deinit(a);

    var backend = try Backend.init(a, io, .{
        .mounts = &.{
            .{ .dst = "/", .upper_path = path_buf[0..n] },
            .{ .dst = "/images/base", .lower = seg, .read_only = true },
        },
        .ro = mem.ro(),
        .tag = "root",
    });
    defer backend.deinit();
    backend.out_cap = backend.out_buf.len;

    // LOOKUP "images" at the root, then READDIR it: the nested mount's first
    // component ("base") must be listed.
    var in_args: [8]u8 = @splat(0);
    @memcpy(in_args[0..7], "images\x00");
    var r = backend.dispatch(.lookup, .{ .nodeid = root_nodeid, .unique = 1 }, in_args[0..7]);
    try std.testing.expectEqual(err_ok, r.err);
    const images_id = get(EntryOut, backend.out_buf, out_header_bytes).nodeid;

    r = backend.dispatch(.opendir, .{ .nodeid = images_id, .unique = 2 }, std.mem.asBytes(&OpenIn{}));
    try std.testing.expectEqual(err_ok, r.err);
    const dh = get(OpenOut, backend.out_buf, out_header_bytes);
    const ri = ReadIn{ .fh = dh.fh, .offset = 0, .size = 1024 };
    r = backend.dispatch(.readdir, .{ .nodeid = images_id, .unique = 3 }, std.mem.asBytes(&ri));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expect(std.mem.indexOf(u8, backend.out_buf[out_header_bytes..][0..r.len], "base") != null);
}

test "submounts are reachable through a synthesized root" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // A mount table with only a nested mount (no "/" entry): the share root
    // has no backing overlay, so the backend must still stat it as a directory
    // before the guest can traverse into "/in".
    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var writer = try wantfs.Writer.init(a, mem.wo());
    defer writer.deinit();
    try writer.putFile(io, "url.txt", 0o100644, "http://example/");
    var seg = try (try writer.flush(io)).clone(a);
    defer seg.deinit(a);

    var backend = try Backend.init(a, io, .{
        .mounts = &.{.{ .dst = "/in", .lower = seg, .read_only = true }},
        .ro = mem.ro(),
        .tag = "root",
    });
    defer backend.deinit();
    backend.out_cap = backend.out_buf.len;

    // GETATTR root: a synthesized directory, not ENOENT.
    var r = backend.dispatch(.getattr, .{ .nodeid = root_nodeid, .unique = 1 }, &.{});
    try std.testing.expectEqual(err_ok, r.err);
    const root_attr = get(AttrOut, backend.out_buf, out_header_bytes).attr;
    try std.testing.expectEqual(@as(u32, 0o040000), root_attr.mode & 0o170000);

    // LOOKUP "in" at the root, then "url.txt" inside it.
    var in_args: [8]u8 = @splat(0);
    @memcpy(in_args[0..3], "in\x00");
    r = backend.dispatch(.lookup, .{ .nodeid = root_nodeid, .unique = 2 }, in_args[0..3]);
    try std.testing.expectEqual(err_ok, r.err);
    const in_id = get(EntryOut, backend.out_buf, out_header_bytes).nodeid;

    var url_args: [16]u8 = @splat(0);
    @memcpy(url_args[0..8], "url.txt\x00");
    r = backend.dispatch(.lookup, .{ .nodeid = in_id, .unique = 3 }, url_args[0..8]);
    try std.testing.expectEqual(err_ok, r.err);
    const url_id = get(EntryOut, backend.out_buf, out_header_bytes).nodeid;

    r = backend.dispatch(.open, .{ .nodeid = url_id, .unique = 4 }, std.mem.asBytes(&OpenIn{}));
    try std.testing.expectEqual(err_ok, r.err);
    const opened = get(OpenOut, backend.out_buf, out_header_bytes);
    const ri = ReadIn{ .fh = opened.fh, .offset = 0, .size = 32 };
    r = backend.dispatch(.read, .{ .nodeid = url_id, .unique = 5 }, std.mem.asBytes(&ri));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqualStrings("http://example/", backend.out_buf[out_header_bytes..][0..r.len]);
}

test "serves lookup, read, create, write, and readdir over a directory" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hi there" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);

    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var backend = try Backend.init(a, io, .{ .mounts = &.{.{ .dst = "/", .upper_path = path_buf[0..n] }}, .ro = mem.ro(), .tag = "fs0" });
    defer backend.deinit();
    backend.out_cap = backend.out_buf.len;

    // LOOKUP root "hello.txt".
    var lookup_args: [64]u8 = @splat(0);
    @memcpy(lookup_args[0..10], "hello.txt\x00");
    var r = backend.dispatch(.lookup, .{ .nodeid = root_nodeid, .unique = 1 }, lookup_args[0..10]);
    try std.testing.expectEqual(err_ok, r.err);
    const entry = get(EntryOut, backend.out_buf, out_header_bytes);
    try std.testing.expectEqual(@as(u64, 8), entry.attr.size);
    const file_id = entry.nodeid;

    // OPEN then READ the whole file.
    const oi = OpenIn{};
    r = backend.dispatch(.open, .{ .nodeid = file_id, .unique = 2 }, std.mem.asBytes(&oi));
    try std.testing.expectEqual(err_ok, r.err);
    const opened = get(OpenOut, backend.out_buf, out_header_bytes);

    const ri = ReadIn{ .fh = opened.fh, .offset = 0, .size = 64 };
    r = backend.dispatch(.read, .{ .nodeid = file_id, .unique = 3 }, std.mem.asBytes(&ri));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqualStrings("hi there", backend.out_buf[out_header_bytes..][0..r.len]);
    _ = backend.dispatch(.release, .{ .nodeid = file_id }, std.mem.asBytes(&ReleaseIn{ .fh = opened.fh }));

    // Open the directory before CREATE: the first READDIR must see entries
    // created after OPENDIR, not a stale snapshot.
    r = backend.dispatch(.opendir, .{ .nodeid = root_nodeid, .unique = 40 }, std.mem.asBytes(&OpenIn{}));
    try std.testing.expectEqual(err_ok, r.err);
    const early_dir = get(OpenOut, backend.out_buf, out_header_bytes);

    // CREATE a new file and WRITE to it.
    var create_args: [64]u8 = @splat(0);
    put(CreateIn, &create_args, 0, .{ .flags = 1 });
    @memcpy(create_args[@sizeOf(CreateIn)..][0..7], "new.txt");
    create_args[@sizeOf(CreateIn) + 7] = 0;
    r = backend.dispatch(.create, .{ .nodeid = root_nodeid, .unique = 4 }, create_args[0 .. @sizeOf(CreateIn) + 8]);
    try std.testing.expectEqual(err_ok, r.err);
    const made = get(CreateOut, backend.out_buf, out_header_bytes);

    var write_args: [64]u8 = @splat(0);
    put(WriteIn, &write_args, 0, .{ .fh = made.open.fh, .offset = 0, .size = 3 });
    @memcpy(write_args[@sizeOf(WriteIn)..][0..3], "abc");
    r = backend.dispatch(.write, .{ .nodeid = made.entry.nodeid, .unique = 5 }, write_args[0 .. @sizeOf(WriteIn) + 3]);
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(@as(u32, 3), get(WriteOut, backend.out_buf, out_header_bytes).size);
    _ = backend.dispatch(.release, .{ .nodeid = made.entry.nodeid }, std.mem.asBytes(&ReleaseIn{ .fh = made.open.fh }));

    // The new file is visible with its written size.
    var new_args: [64]u8 = @splat(0);
    @memcpy(new_args[0..8], "new.txt\x00");
    r = backend.dispatch(.lookup, .{ .nodeid = root_nodeid, .unique = 6 }, new_args[0..8]);
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(@as(u64, 3), get(EntryOut, backend.out_buf, out_header_bytes).attr.size);

    r = backend.dispatch(.readdir, .{ .nodeid = root_nodeid, .unique = 41 }, std.mem.asBytes(&ReadIn{ .fh = early_dir.fh, .offset = 0, .size = 1024 }));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expect(std.mem.indexOf(u8, backend.out_buf[out_header_bytes..][0..r.len], "new.txt") != null);
    _ = backend.dispatch(.releasedir, .{ .nodeid = root_nodeid }, std.mem.asBytes(&ReleaseIn{ .fh = early_dir.fh }));

    // OPENDIR + READDIR sees both files.
    const dir_open: OpenIn = .{};
    r = backend.dispatch(.opendir, .{ .nodeid = root_nodeid, .unique = 7 }, std.mem.asBytes(&dir_open));
    try std.testing.expectEqual(err_ok, r.err);
    const dir = get(OpenOut, backend.out_buf, out_header_bytes);
    const dri = ReadIn{ .fh = dir.fh, .offset = 0, .size = 1024 };
    r = backend.dispatch(.readdir, .{ .nodeid = root_nodeid, .unique = 8 }, std.mem.asBytes(&dri));
    try std.testing.expectEqual(err_ok, r.err);
    const listing = backend.out_buf[out_header_bytes..][0..r.len];
    try std.testing.expect(std.mem.indexOf(u8, listing, "hello.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, listing, "new.txt") != null);
    var dent_off: usize = 0;
    var real_entries: usize = 0;
    while (dent_off < listing.len) {
        const dent = get(Dirent, listing, dent_off);
        try std.testing.expect(dent.ino != 0);
        if (dent.off > 2) real_entries += 1;
        dent_off += std.mem.alignForward(usize, dirent_name_offset + dent.namelen, 8);
    }
    try std.testing.expectEqual(@as(usize, 2), real_entries);

    // Directory walkers rewind before iterating again.
    r = backend.dispatch(.lseek, .{ .nodeid = root_nodeid, .unique = 9 }, std.mem.asBytes(&LseekIn{ .fh = dir.fh, .offset = 0 }));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(@as(u64, 0), get(LseekOut, backend.out_buf, out_header_bytes).offset);
    r = backend.dispatch(.readdir, .{ .nodeid = root_nodeid, .unique = 10 }, std.mem.asBytes(&dri));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expect(std.mem.indexOf(u8, backend.out_buf[out_header_bytes..][0..r.len], "hello.txt") != null);
    _ = backend.dispatch(.releasedir, .{ .nodeid = root_nodeid }, std.mem.asBytes(&ReleaseIn{ .fh = dir.fh }));

    // Dropping every lookup reference must not recycle the inode. A rename
    // updates the node's name while retaining that same identity.
    backend.fs.forget(file_id, 1);
    var again_args: [64]u8 = @splat(0);
    @memcpy(again_args[0..10], "hello.txt\x00");
    r = backend.dispatch(.lookup, .{ .nodeid = root_nodeid, .unique = 9 }, again_args[0..10]);
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(file_id, get(EntryOut, backend.out_buf, out_header_bytes).nodeid);

    var rename_args: [64]u8 = @splat(0);
    put(RenameIn, &rename_args, 0, .{ .newdir = root_nodeid });
    const rename_names = "hello.txt\x00renamed.txt\x00";
    @memcpy(rename_args[@sizeOf(RenameIn)..][0..rename_names.len], rename_names);
    r = backend.dispatch(.rename, .{ .nodeid = root_nodeid, .unique = 10 }, rename_args[0 .. @sizeOf(RenameIn) + rename_names.len]);
    try std.testing.expectEqual(err_ok, r.err);
    r = backend.dispatch(.getattr, .{ .nodeid = file_id, .unique = 11 }, &.{});
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(file_id, get(AttrOut, backend.out_buf, out_header_bytes).attr.ino);
}
