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
    root: std.Io.Dir,
    nodes: std.AutoHashMapUnmanaged(u64, *Node) = .empty,
    by_path: std.StringHashMapUnmanaged(u64) = .empty,
    files: std.AutoHashMapUnmanaged(u64, std.Io.File) = .empty,
    dirs: std.AutoHashMapUnmanaged(u64, DirHandle) = .empty,
    next_node: u64 = 2,
    next_fh: u64 = 1,

    const Node = struct {
        /// path is the node's path relative to the share root; "" is the root.
        path: []u8,
        nlookup: u64,
    };

    const DirHandle = struct {
        entries: []Entry,
    };

    const Entry = struct {
        name: []u8,
        ino: u64,
        type: u32,
    };

    fn init(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !Fs {
        var fs = Fs{
            .alloc = alloc,
            .io = io,
            .root = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }),
        };
        const root = try alloc.create(Node);
        root.* = .{ .path = try alloc.dupe(u8, ""), .nlookup = 1 };
        try fs.nodes.put(alloc, root_nodeid, root);
        try fs.by_path.put(alloc, root.path, root_nodeid);
        return fs;
    }

    fn deinit(self: *Fs) void {
        var it = self.nodes.valueIterator();
        while (it.next()) |n| {
            self.alloc.free(n.*.path);
            self.alloc.destroy(n.*);
        }
        self.nodes.deinit(self.alloc);
        self.by_path.deinit(self.alloc);
        var fit = self.files.valueIterator();
        while (fit.next()) |f| f.close(self.io);
        self.files.deinit(self.alloc);
        var dit = self.dirs.valueIterator();
        while (dit.next()) |d| {
            for (d.entries) |e| self.alloc.free(e.name);
            self.alloc.free(d.entries);
        }
        self.dirs.deinit(self.alloc);
        self.root.close(self.io);
    }

    /// relOf is the path `statFile`/`openFile` should use for a node path; the
    /// empty root path becomes ".".
    fn relOf(path: []const u8) []const u8 {
        return if (path.len == 0) "." else path;
    }

    fn node(self: *Fs, id: u64) ?*Node {
        return self.nodes.get(id);
    }

    /// register turns an allocated relative path into a node id, deduping by
    /// path. It takes ownership of `path` on success (freeing it on a dedup
    /// hit) and counts the lookup. On error the caller still owns `path`.
    fn register(self: *Fs, path: []u8) !u64 {
        if (self.by_path.get(path)) |id| {
            self.alloc.free(path);
            if (self.nodes.get(id)) |n| n.nlookup += 1;
            return id;
        }
        const id = self.next_node;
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
        self.next_node = id + 1;
        return id;
    }

    /// forget drops one lookup, freeing the node at zero.
    fn forget(self: *Fs, id: u64, n: u64) void {
        const node_ptr = self.nodes.get(id) orelse return;
        if (n < node_ptr.nlookup) {
            node_ptr.nlookup -= n;
            return;
        }
        self.invalidate(id);
    }

    /// invalidate removes one cached node outright.
    fn invalidate(self: *Fs, id: u64) void {
        const node_ptr = self.nodes.get(id) orelse return;
        _ = self.by_path.remove(node_ptr.path);
        _ = self.nodes.remove(id);
        self.alloc.free(node_ptr.path);
        self.alloc.destroy(node_ptr);
    }

    /// invalidateSubtree removes every cached node at `prefix` or below it.
    /// It is used after unlink/rmdir/rename, where cached paths go stale.
    fn invalidateSubtree(self: *Fs, prefix: []const u8) void {
        var doomed: std.ArrayListUnmanaged(u64) = .empty;
        defer doomed.deinit(self.alloc);
        var it = self.nodes.iterator();
        while (it.next()) |e| {
            const p = e.value_ptr.*.path;
            if (p.len == prefix.len and std.mem.eql(u8, p, prefix)) {
                doomed.append(self.alloc, e.key_ptr.*) catch {};
            } else if (p.len > prefix.len and std.mem.startsWith(u8, p, prefix) and p[prefix.len] == '/') {
                doomed.append(self.alloc, e.key_ptr.*) catch {};
            }
        }
        for (doomed.items) |id| self.invalidate(id);
    }

    fn childPath(self: *Fs, parent: *const Node, name: []const u8) ![]u8 {
        if (parent.path.len == 0) return self.alloc.dupe(u8, name);
        return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ parent.path, name });
    }

    fn addFile(self: *Fs, f: std.Io.File) u64 {
        const fh = self.next_fh;
        self.next_fh += 1;
        self.files.put(self.alloc, fh, f) catch {};
        return fh;
    }

    fn attrFromStat(st: std.Io.File.Stat, ino: u64) Attr {
        const kind_mode: u32 = switch (st.kind) {
            .directory => 0o040000,
            .sym_link => 0o120000,
            .character_device => 0o020000,
            .block_device => 0o060000,
            .named_pipe => 0o010000,
            .unix_domain_socket => 0o140000,
            else => 0o100000,
        };
        const size: u64 = if (st.kind == .directory) 0 else st.size;
        const at = st.atime orelse std.Io.Timestamp.zero;
        return .{
            .ino = ino,
            .size = size,
            .blocks = (size + 511) / 512,
            .atime = @intCast(@max(at.toSeconds(), 0)),
            .mtime = @intCast(@max(st.mtime.toSeconds(), 0)),
            .ctime = @intCast(@max(st.ctime.toSeconds(), 0)),
            .atimensec = nsecOf(at),
            .mtimensec = nsecOf(st.mtime),
            .ctimensec = nsecOf(st.ctime),
            .mode = kind_mode | (st.permissions.toMode() & 0o7777),
            .nlink = @intCast(st.nlink),
            .blksize = @intCast(st.block_size),
        };
    }

    fn nsecOf(t: std.Io.Timestamp) u32 {
        const ns = @mod(t.nanoseconds, std.time.ns_per_s);
        return @intCast(@max(ns, 0));
    }

    /// statNode is `getattr` for one node: lstat the path and translate it.
    fn statNode(self: *Fs, id: u64, out: *Attr) i32 {
        const n = self.node(id) orelse return err_noent;
        const st = self.root.statFile(self.io, relOf(n.path), .{ .follow_symlinks = false }) catch |e| return errnoOf(e);
        out.* = attrFromStat(st, id);
        return 0;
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

/// Config parameterizes one share.
pub const Config = struct {
    /// root_path is the absolute host directory to serve.
    root_path: []const u8,
    /// tag is the virtio-fs tag the guest mounts (fs0, root, ...).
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
    outs: [16][]u8 = undefined,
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
            .fs = try Fs.init(alloc, io, cfg.root_path),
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
                const st = self.fs.root.statFile(self.fs.io, path, .{ .follow_symlinks = false }) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                const id = self.fs.register(path) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                var e: EntryOut = .{ .nodeid = id };
                e.attr = Fs.attrFromStat(st, id);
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
                const got = self.fs.root.readLink(self.fs.io, Fs.relOf(n.path), buf) catch |e| return .{ .err = errnoOf(e) };
                return .{ .len = got };
            },
            .open => {
                if (args.len < @sizeOf(OpenIn)) return .{ .err = err_inval };
                const oi = get(OpenIn, args, 0);
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                const st = self.fs.root.statFile(self.fs.io, Fs.relOf(n.path), .{ .follow_symlinks = false }) catch |e| return .{ .err = errnoOf(e) };
                if (st.kind == .directory) return .{ .err = err_isdir };
                if (st.kind != .file) return .{ .err = err_inval };
                const mode: std.Io.Dir.OpenFileOptions.Mode = switch (oi.flags & o_accmode) {
                    o_wronly => .write_only,
                    o_rdwr => .read_write,
                    else => .read_only,
                };
                const f = self.fs.root.openFile(self.fs.io, Fs.relOf(n.path), .{ .mode = mode, .allow_directory = false }) catch |e| return .{ .err = errnoOf(e) };
                if (oi.flags & o_trunc != 0 and mode != .read_only) f.setLength(self.fs.io, 0) catch {};
                const fh = self.fs.addFile(f);
                put(OpenOut, self.out_buf, out_header_bytes, .{ .fh = fh });
                return .{ .len = @sizeOf(OpenOut) };
            },
            .read => {
                if (args.len < @sizeOf(ReadIn)) return .{ .err = err_inval };
                const ri = get(ReadIn, args, 0);
                const f = self.fs.files.get(ri.fh) orelse return .{ .err = err_badf };
                const cap = @min(@min(self.out_cap, self.out_buf.len) -| out_header_bytes, ri.size);
                const buf = self.out_buf[out_header_bytes..][0..cap];
                const got = f.readPositionalAll(self.fs.io, buf, ri.offset) catch |e| return .{ .err = errnoOf(e) };
                return .{ .len = got };
            },
            .release => {
                if (args.len < @sizeOf(ReleaseIn)) return .{ .err = err_inval };
                const ri = get(ReleaseIn, args, 0);
                if (self.fs.files.fetchRemove(ri.fh)) |kv| kv.value.close(self.fs.io);
                return .{};
            },
            .flush, .fsync, .fsyncdir => return .{},
            .opendir => {
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                const st = self.fs.root.statFile(self.fs.io, Fs.relOf(n.path), .{ .follow_symlinks = false }) catch |e| return .{ .err = errnoOf(e) };
                if (st.kind != .directory) return .{ .err = err_notdir };

                var dir = self.fs.root.openDir(self.fs.io, Fs.relOf(n.path), .{ .iterate = true }) catch |e| return .{ .err = errnoOf(e) };
                defer dir.close(self.fs.io);
                var list: std.ArrayListUnmanaged(Fs.Entry) = .empty;
                var it = dir.iterate();
                while (it.next(self.fs.io) catch null) |entry| {
                    const name = self.fs.alloc.dupe(u8, entry.name) catch continue;
                    list.append(self.fs.alloc, .{
                        .name = name,
                        .ino = entry.inode,
                        .type = typeOf(entry.kind),
                    }) catch {
                        self.fs.alloc.free(name);
                        continue;
                    };
                }
                const entries = list.toOwnedSlice(self.fs.alloc) catch {
                    for (list.items) |e| self.fs.alloc.free(e.name);
                    list.deinit(self.fs.alloc);
                    return .{ .err = err_io };
                };
                const fh = self.fs.next_fh;
                self.fs.next_fh += 1;
                self.fs.dirs.put(self.fs.alloc, fh, .{ .entries = entries }) catch return .{ .err = err_io };
                put(OpenOut, self.out_buf, out_header_bytes, .{ .fh = fh });
                return .{ .len = @sizeOf(OpenOut) };
            },
            .readdir => {
                if (args.len < @sizeOf(ReadIn)) return .{ .err = err_inval };
                const ri = get(ReadIn, args, 0);
                const dh = self.fs.dirs.getPtr(ri.fh) orelse return .{ .err = err_badf };
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                const st = self.fs.root.statFile(self.fs.io, Fs.relOf(n.path), .{ .follow_symlinks = false }) catch |e| return .{ .err = errnoOf(e) };
                const cap = @min(self.out_cap, self.out_buf.len) -| out_header_bytes;
                const out = self.out_buf[out_header_bytes..][0..cap];
                return .{ .len = self.emitDirents(dh, st.inode, ri.offset, out) };
            },
            .releasedir => {
                if (args.len < @sizeOf(ReleaseIn)) return .{ .err = err_inval };
                const ri = get(ReleaseIn, args, 0);
                if (self.fs.dirs.fetchRemove(ri.fh)) |kv| {
                    for (kv.value.entries) |e| self.fs.alloc.free(e.name);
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
                self.fs.root.access(self.fs.io, Fs.relOf(n.path), .{}) catch |e| return .{ .err = errnoOf(e) };
                return .{};
            },
            .setattr => {
                if (args.len < @sizeOf(SetattrIn)) return .{ .err = err_inval };
                const si = get(SetattrIn, args, 0);
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (si.valid & fatr_size != 0) {
                    if (self.fs.files.get(si.fh)) |f| {
                        f.setLength(self.fs.io, si.size) catch |e| return .{ .err = errnoOf(e) };
                    } else {
                        const f = self.fs.root.openFile(self.fs.io, Fs.relOf(n.path), .{ .mode = .write_only, .allow_directory = false }) catch |e| return .{ .err = errnoOf(e) };
                        defer f.close(self.fs.io);
                        f.setLength(self.fs.io, si.size) catch |e| return .{ .err = errnoOf(e) };
                    }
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
                const f = self.fs.files.get(wi.fh) orelse return .{ .err = err_badf };
                const data = args[@sizeOf(WriteIn)..];
                const n = @min(data.len, wi.size);
                f.writePositionalAll(self.fs.io, data[0..n], wi.offset) catch |e| return .{ .err = errnoOf(e) };
                put(WriteOut, self.out_buf, out_header_bytes, .{ .size = @intCast(n) });
                return .{ .len = @sizeOf(WriteOut) };
            },
            .create => {
                if (args.len < @sizeOf(CreateIn)) return .{ .err = err_inval };
                const ci = get(CreateIn, args, 0);
                const name = cstr(args, @sizeOf(CreateIn)) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!validName(name)) return .{ .err = err_inval };
                const path = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                const mode: std.Io.Dir.OpenFileOptions.Mode = switch (ci.flags & o_accmode) {
                    o_wronly => .write_only,
                    o_rdwr => .read_write,
                    else => .read_only,
                };
                const f = self.fs.root.createFile(self.fs.io, path, .{ .read = mode != .write_only, .truncate = true, .exclusive = ci.flags & o_excl != 0 }) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                const st = f.stat(self.fs.io) catch {
                    self.fs.alloc.free(path);
                    f.close(self.fs.io);
                    return .{ .err = err_io };
                };
                const id = self.fs.register(path) catch |e| {
                    self.fs.alloc.free(path);
                    f.close(self.fs.io);
                    return .{ .err = errnoOf(e) };
                };
                const co = CreateOut{
                    .entry = .{ .nodeid = id, .attr = Fs.attrFromStat(st, id) },
                    .open = .{ .fh = self.fs.addFile(f) },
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
                const f = self.fs.root.createFile(self.fs.io, path, .{ .read = true, .truncate = false, .exclusive = true }) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                f.close(self.fs.io);
                const st = self.fs.root.statFile(self.fs.io, path, .{ .follow_symlinks = false }) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                const id = self.fs.register(path) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                put(EntryOut, self.out_buf, out_header_bytes, .{ .nodeid = id, .attr = Fs.attrFromStat(st, id) });
                return .{ .len = @sizeOf(EntryOut) };
            },
            .mkdir => {
                if (args.len < @sizeOf(MkdirIn)) return .{ .err = err_inval };
                const name = cstr(args, @sizeOf(MkdirIn)) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!validName(name)) return .{ .err = err_inval };
                const path = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                self.fs.root.createDir(self.fs.io, path, .default_dir) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                const st = self.fs.root.statFile(self.fs.io, path, .{ .follow_symlinks = false }) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                const id = self.fs.register(path) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                put(EntryOut, self.out_buf, out_header_bytes, .{ .nodeid = id, .attr = Fs.attrFromStat(st, id) });
                return .{ .len = @sizeOf(EntryOut) };
            },
            .unlink => {
                const name = cstr(args, 0) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!validName(name)) return .{ .err = err_inval };
                const path = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                defer self.fs.alloc.free(path);
                self.fs.root.deleteFile(self.fs.io, path) catch |e| return .{ .err = errnoOf(e) };
                self.fs.invalidateSubtree(path);
                return .{};
            },
            .rmdir => {
                const name = cstr(args, 0) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!validName(name)) return .{ .err = err_inval };
                const path = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                defer self.fs.alloc.free(path);
                self.fs.root.deleteDir(self.fs.io, path) catch |e| return .{ .err = errnoOf(e) };
                self.fs.invalidateSubtree(path);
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
                self.fs.root.rename(oldpath, self.fs.root, newpath, self.fs.io) catch |e| return .{ .err = errnoOf(e) };
                self.fs.invalidateSubtree(oldpath);
                return .{};
            },
            .symlink => {
                const name = cstr(args, 0) orelse return .{ .err = err_inval };
                const target = cstr(args, name.len + 1) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!validName(name)) return .{ .err = err_inval };
                const path = self.fs.childPath(parent, name) catch return .{ .err = err_io };
                self.fs.root.symLink(self.fs.io, target, path, .{}) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                const st = self.fs.root.statFile(self.fs.io, path, .{ .follow_symlinks = false }) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                const id = self.fs.register(path) catch |e| {
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                put(EntryOut, self.out_buf, out_header_bytes, .{ .nodeid = id, .attr = Fs.attrFromStat(st, id) });
                return .{ .len = @sizeOf(EntryOut) };
            },
            else => return .{ .err = err_nosys },
        }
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

fn typeOf(kind: std.Io.File.Kind) u32 {
    return switch (kind) {
        .named_pipe => 1,
        .character_device => 2,
        .directory => 4,
        .block_device => 6,
        .file => 8,
        .sym_link => 10,
        .unix_domain_socket => 12,
        else => 0,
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
    _ = &Fs.invalidateSubtree;
}

test "serves lookup, read, create, write, and readdir over a directory" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hi there" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);

    var backend = try Backend.init(a, io, .{ .root_path = path_buf[0..n], .tag = "fs0" });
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
    _ = backend.dispatch(.releasedir, .{ .nodeid = root_nodeid }, std.mem.asBytes(&ReleaseIn{ .fh = dir.fh }));
}
