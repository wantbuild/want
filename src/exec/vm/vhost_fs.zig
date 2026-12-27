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

/// virtio-fs has a high-priority queue (0) and `request_queue_count` request
/// queues starting at 1. QEMU's `num-request-queues` property and the guest's
/// `virtio_fs_config` must name the same count; the executor sets the QEMU
/// property from `request_queue_count` in `qemu.Share`.
pub const request_queue_count: u32 = 5;
const MAX_QUEUE_NUM: usize = request_queue_count + 1;
const hiprio_queue: usize = 0;
const request_queue: usize = 1;

/// DAX is deliberately not implemented. A Linux guest negotiates
/// FUSE_MAP_ALIGNMENT and sends SETUPMAPPING/REMOVEMAPPING only when the
/// virtio device advertises a VIRTIO_FS_SHMCAP_ID_CACHE shared-memory region,
/// and mainline QEMU's vhost-user-fs device cannot: it has no cache/DAX
/// property and never carried the window. A backend cannot create it. Linux
/// DAX therefore needs a QEMU patched to expose the window (a later project;
/// see stdlib/os/dnu/svc/VIRTIOFS_PERF.md). The page cache and writeback cache
/// below are what make builds fast in the meantime.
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
//
// The protocol lives in the shared virtiofs module so the in-process and
// vhost-user paths see one definition. Only the transport (vhost-user rings)
// and the host filesystem backend are local to this file.

const virtiofs = @import("dnu/svc").virtiofs;

const fuse_major: u32 = virtiofs.kernel_major;
const fuse_minor: u32 = 31;
const root_nodeid: u64 = virtiofs.root_nodeid;
const in_header_bytes: usize = virtiofs.in_header_bytes;
const out_header_bytes: usize = virtiofs.out_header_bytes;

const Opcode = virtiofs.Opcode;

const err_ok: i32 = virtiofs.Errno.ok;
const err_perm: i32 = virtiofs.Errno.perm;
const err_noent: i32 = virtiofs.Errno.noent;
const err_io: i32 = virtiofs.Errno.io;
const err_nomem: i32 = virtiofs.Errno.nomem;
const err_badf: i32 = virtiofs.Errno.badf;
const err_acces: i32 = virtiofs.Errno.acces;
const err_notdir: i32 = virtiofs.Errno.notdir;
const err_isdir: i32 = virtiofs.Errno.isdir;
const err_inval: i32 = virtiofs.Errno.inval;
const err_nosys: i32 = virtiofs.Errno.nosys;

/// `fuse_init_out.flags` bits we support.
const fuse_big_writes: u32 = virtiofs.Flags.big_writes;
const fuse_max_pages: u32 = virtiofs.Flags.max_pages;
const fuse_do_readdirplus: u32 = virtiofs.Flags.do_readdirplus;
const fuse_readdirplus_auto: u32 = virtiofs.Flags.readdirplus_auto;
const fuse_async_dio: u32 = virtiofs.Flags.async_dio;
const fuse_writeback_cache: u32 = virtiofs.Flags.writeback_cache;
const fuse_parallel_dirops: u32 = virtiofs.Flags.parallel_dirops;
const fuse_cache_symlinks: u32 = virtiofs.Flags.cache_symlinks;

/// supported_flags is what the backend offers the guest in INIT. The writeback
/// cache lets the kernel coalesce dirty pages into larger sequential flushes
/// instead of one FUSE_WRITE per small write, which is the dominant write cost
/// for a build; the rest remove round trips from repeated metadata and direct
/// I/O. Each is only correct because the FUSE service writes through to the
/// host as it goes (FLUSH/FSYNC are no-ops over data that is already durable).
/// Writeback may issue READ on O_WRONLY handles to fill partial pages before
/// flushing writes; the overlay opens writable upper files read-write so
/// those reads succeed.
const supported_flags: u32 = fuse_big_writes | fuse_max_pages |
    fuse_do_readdirplus | fuse_readdirplus_auto | fuse_async_dio |
    fuse_writeback_cache | fuse_parallel_dirops | fuse_cache_symlinks;

/// attr_timeout and entry_timeout are the seconds the kernel may cache an
/// attribute or a lookup result. The guest is the only writer and invalidates
/// its own cache on mutation, so a short positive timeout removes the GETATTR
/// and LOOKUP storm that running a program generates, without ever serving a
/// stale attribute across a guest write.
const attr_timeout: u64 = 1;
const entry_timeout: u64 = 1;

/// `fuse_setattr_in.valid` bits we act on.
const fatr_mode: u32 = virtiofs.Fatr.mode;
const fatr_uid: u32 = virtiofs.Fatr.uid;
const fatr_gid: u32 = virtiofs.Fatr.gid;
const fatr_size: u32 = virtiofs.Fatr.size;
const fatr_atime: u32 = virtiofs.Fatr.atime;
const fatr_mtime: u32 = virtiofs.Fatr.mtime;
const fatr_fh: u32 = virtiofs.Fatr.fh;
const fatr_ctime: u32 = virtiofs.Fatr.ctime;

/// Linux `O_*` bits carried in `fuse_open_in.flags` (asm-generic numbering).
const o_accmode: u32 = 3;
const o_wronly: u32 = 1;
const o_rdwr: u32 = 2;
const o_creat: u32 = 0o100;
const o_excl: u32 = 0o200;
const o_trunc: u32 = 0o1000;

const InHeader = virtiofs.InHeader;
const OutHeader = virtiofs.OutHeader;
const Attr = virtiofs.Attr;
const EntryOut = virtiofs.EntryOut;
const AttrOut = virtiofs.AttrOut;
const ForgetIn = virtiofs.ForgetIn;
const ForgetOne = virtiofs.ForgetOne;
const BatchForgetIn = virtiofs.BatchForgetIn;
const GetattrIn = virtiofs.GetattrIn;
const OpenIn = virtiofs.OpenIn;
const OpenOut = virtiofs.OpenOut;
const ReadIn = virtiofs.ReadIn;
const LseekIn = virtiofs.LseekIn;
const LseekOut = virtiofs.LseekOut;
const FsyncIn = virtiofs.FsyncIn;
const FallocateIn = virtiofs.FallocateIn;
const CopyFileRangeIn = virtiofs.CopyFileRangeIn;
const CopyFileRangeOut = virtiofs.CopyFileRangeOut;
const ReleaseIn = virtiofs.ReleaseIn;
const AccessIn = virtiofs.AccessIn;
const WriteIn = virtiofs.WriteIn;
const WriteOut = virtiofs.WriteOut;
const SetattrIn = virtiofs.SetattrIn;
const CreateIn = virtiofs.CreateIn;
const CreateOut = virtiofs.CreateOut;
const MknodIn = virtiofs.MknodIn;
const MkdirIn = virtiofs.MkdirIn;
const RenameIn = virtiofs.RenameIn;
const LinkIn = virtiofs.LinkIn;
const Rename2In = virtiofs.Rename2In;
const InitIn = virtiofs.InitIn;
const InitOut = virtiofs.InitOut;
const Kstatfs = virtiofs.Kstatfs;
const StatfsOut = virtiofs.StatfsOut;
const Dirent = virtiofs.Dirent;
const dirent_name_offset = virtiofs.dirent_name_offset;
const direntplus_name_offset = virtiofs.direntplus_name_offset;

const get = virtiofs.get;
const put = virtiofs.put;
const cstr = virtiofs.cstr;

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
    /// sockets records paths created as AF_UNIX sockets. FUSE has no native
    /// socket inode type, so the host side holds a regular placeholder while
    /// the guest sees a socket inode. The guest kernel keeps the bound socket
    /// state in the inode, so a stable node id is all lookup/connect need.
    sockets: std.StringHashMapUnmanaged(void) = .empty,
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
        var sit = self.sockets.keyIterator();
        while (sit.next()) |k| self.alloc.free(k.*);
        self.sockets.deinit(self.alloc);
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

    /// nodeIsDir reports whether `id` names a directory. FUSE handlers that
    /// take a parent nodeid use this to reject non-directory parents with
    /// ENOTDIR instead of letting host path operations decide.
    fn nodeIsDir(self: *Fs, id: u64) bool {
        const n = self.node(id) orelse return false;
        var st: fs.Stat = .{};
        if (self.statPath(n.path, &st) != 0) return false;
        return st.kind == 1;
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

    /// writeFhVectored writes successive slices at successive offsets. It is
    /// how a write from the guest's own pages reaches the overlay without an
    /// intermediate copy; the result is the same as one write of the
    /// concatenation.
    fn writeFhVectored(self: *Fs, fh: u64, slices: []const []const u8, offset: u64) i64 {
        const h = self.files.get(fh) orelse return err_badf;
        var off = offset;
        var total: i64 = 0;
        for (slices) |s| {
            if (s.len == 0) continue;
            const n = self.entries[h.entry].ovl.writeRel(h.fd, s, off);
            if (n < 0) return n;
            off += @intCast(n);
            total += n;
        }
        return total;
    }

    fn closeFh(self: *Fs, fh: u64) void {
        if (self.files.fetchRemove(fh)) |kv| _ = self.entries[kv.value.entry].ovl.closeRel(kv.value.fd);
    }

    fn fstatFh(self: *Fs, fh: u64, out: *fs.Stat) i64 {
        const h = self.files.get(fh) orelse return err_badf;
        return self.entries[h.entry].ovl.fstatRel(h.fd, out);
    }

    fn lseekFh(self: *Fs, fh: u64, offset: i64, whence: u32) i64 {
        const h = self.files.get(fh) orelse return err_badf;
        return self.entries[h.entry].ovl.lseekRel(h.fd, offset, whence);
    }

    fn fsyncFh(self: *Fs, fh: u64) i64 {
        const h = self.files.get(fh) orelse return err_badf;
        return self.entries[h.entry].ovl.fsyncRel(h.fd);
    }

    fn fallocateFh(self: *Fs, fh: u64, offset: u64, length: u64, mode: u32) i64 {
        const h = self.files.get(fh) orelse return err_badf;
        return self.entries[h.entry].ovl.fallocateRel(h.fd, offset, length, mode);
    }

    fn statPath(self: *Fs, path: []const u8, out: *fs.Stat) i32 {
        // The share root itself is synthesized: no mount owns the empty path
        // (a mount table holds only the named submounts), but the kernel must
        // be able to stat and traverse the root to reach them.
        if (self.route(path)) |r| {
            const rc = self.entries[r.entry].ovl.statRel(r.rel, out);
            if (rc == 0) {
                if (self.sockets.contains(path)) {
                    out.kind = 6;
                    out.mode = 0o140000 | (out.mode & 0o7777);
                    out.size = 0;
                }
                return 0;
            }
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
        if (self.route(path)) |r| try self.entries[r.entry].ovl.listRelTyped(r.rel, names, kinds, null, false);
        var sit = self.sockets.keyIterator();
        while (sit.next()) |k| {
            const key = k.*;
            const child = if (path.len == 0)
                key
            else if (key.len > path.len and std.mem.startsWith(u8, key, path) and key[path.len] == '/')
                key[path.len + 1 ..]
            else
                continue;
            if (std.mem.indexOfScalar(u8, child, '/') != null) continue;
            try kinds.put(self.alloc, child, 6);
        }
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
        const rc = self.entries[r.entry].ovl.unlinkRel(r.rel);
        if (rc == 0) self.unmarkSocket(path);
        return rc;
    }
    fn rmdirPath(self: *Fs, path: []const u8) i32 {
        const r = self.route(path) orelse return err_noent;
        return self.entries[r.entry].ovl.rmdirRel(r.rel);
    }
    fn renamePath(self: *Fs, old: []const u8, new: []const u8) i32 {
        const ro = self.route(old) orelse return err_noent;
        const rn = self.route(new) orelse return err_noent;
        if (ro.entry != rn.entry) return err_nosys; // cross-mount rename: unsupported
        const rc = self.entries[ro.entry].ovl.renameRel(ro.rel, rn.rel);
        if (rc == 0) self.renameSocket(old, new);
        return rc;
    }

    fn markSocket(self: *Fs, path: []const u8) !void {
        if (self.sockets.contains(path)) return;
        const key = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(key);
        try self.sockets.put(self.alloc, key, {});
    }

    fn unmarkSocket(self: *Fs, path: []const u8) void {
        if (self.sockets.fetchRemove(path)) |kv| self.alloc.free(kv.key);
    }

    fn renameSocket(self: *Fs, old: []const u8, new: []const u8) void {
        const had_old = self.sockets.contains(old);
        if (self.sockets.fetchRemove(new)) |kv| self.alloc.free(kv.key);
        if (!had_old) return;
        if (self.sockets.fetchRemove(old)) |kv| self.alloc.free(kv.key);
        const key = self.alloc.dupe(u8, new) catch return;
        self.sockets.put(self.alloc, key, {}) catch self.alloc.free(key);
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
        // Report the overlay's inode (the host inode for upper files, a
        // stable content-derived value for lower files). The node table gives
        // each path its own FUSE node id, but hard-linked paths share this
        // inode, so stat-based clients (git clone) observe a real hardlink.
        return .{
            .ino = if (st.ino != 0) st.ino else ino,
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

/// Scratch is one request chain's working state: the staged request bytes, the
/// guest's descriptor views, and the reply buffer. One exists per request
/// queue, so queue workers never share it.
const Scratch = struct {
    in_buf: []u8,
    /// in_len is how many bytes `gather` actually staged in `in_buf`. A WRITE
    /// stages only the header and `fuse_write_in`; its payload stays in the
    /// guest's own descriptors (`ins`) for a direct host write.
    in_len: usize = 0,
    out_buf: []u8,
    /// outs and n_outs are the current chain's writable descriptors, filled by
    /// `gather` and consumed by `finish`.
    /// One header plus up to 256 data pages, with one spare descriptor.
    outs: [258][]u8 = undefined,
    n_outs: usize = 0,
    out_cap: usize = 0,
    /// ins and n_ins are the current chain's readable descriptors, in order,
    /// as host views of guest memory. They let a write hand its data to the
    /// service without copying it into `in_buf` first. write_slices is scratch
    /// for the pieces of one write.
    ins: [258][]u8 = undefined,
    n_ins: usize = 0,
    write_slices: [258][]const u8 = undefined,
    /// direct_payload is set by a dispatch that wrote the reply payload
    /// straight into `outs` instead of `out_buf`, so `finish` copies only the
    /// header. It is cleared in `gather` for every request.
    direct_payload: bool = false,

    fn init(alloc: std.mem.Allocator) !Scratch {
        return .{
            .in_buf = try alloc.alloc(u8, max_in),
            .out_buf = try alloc.alloc(u8, max_reply + out_header_bytes),
        };
    }

    fn deinit(self: *Scratch, alloc: std.mem.Allocator) void {
        alloc.free(self.in_buf);
        alloc.free(self.out_buf);
    }
};

/// Backend is one connected share: the guest memory, the virtqueues, and the
/// filesystem. One `Backend` is shared by every request-queue worker; the
/// per-queue working state lives in each worker's `Scratch`. `dispatch` takes
/// `lock` because `fs` is not yet thread-safe on its own.
const Backend = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    mem: vhost_user.GuestMem,
    vrings: [MAX_QUEUE_NUM]vhost_user.Vring = @splat(.{}),
    config: FsConfig = .{},
    fs: Fs,
    /// lock guards the shared service. Read-only operations (GETATTR, READ,
    /// WRITE, ...) take it shared so their host I/O runs concurrently across
    /// queues; operations that add or remove nodes and handles take it
    /// exclusively. Per-file state (the lower `wantfs.File` cache) has its own
    /// lock in `Overlay.Fd`.
    lock: std.Io.RwLock = .init,

    fn init(alloc: std.mem.Allocator, io: std.Io, cfg: Config) !Backend {
        var config = FsConfig{ .num_request_queues = request_queue_count };
        const n = @min(cfg.tag.len, config.tag.len);
        @memcpy(config.tag[0..n], cfg.tag[0..n]);
        return .{
            .alloc = alloc,
            .io = io,
            .mem = .{ .alloc = alloc },
            .config = config,
            .fs = try Fs.init(alloc, io, cfg.ro, cfg.mounts),
        };
    }

    fn deinit(self: *Backend) void {
        for (&self.vrings) |*v| v.close();
        self.mem.deinit();
        self.fs.deinit();
    }

    /// gather walks a descriptor chain, staging the readable request header and
    /// arguments in `in_buf` and recording the writable ones in `outs`. The
    /// full readable descriptors also stay available as views in `ins`; a WRITE
    /// only stages its headers so its payload is never copied through `in_buf`.
    fn gather(self: *Backend, sc: *Scratch, v: *vhost_user.Vring, head: u16) bool {
        var idx = head;
        var staged: usize = 0;
        var stage_limit: usize = sc.in_buf.len;
        sc.in_len = 0;
        sc.n_outs = 0;
        sc.out_cap = 0;
        sc.n_ins = 0;
        sc.direct_payload = false;
        const write_stage_limit = in_header_bytes + @sizeOf(WriteIn);
        var hops: usize = 0;
        while (hops < 256) : (hops += 1) {
            const d = v.descAt(&self.mem, idx) orelse return false;
            // The descriptor's whole [addr, addr+len) range must lie inside a
            // single mapped region; regionForGpa returns how many bytes are
            // left from addr to the region end, and a longer descriptor is
            // rejected before any slice is formed.
            const view = self.mem.regionForGpa(d.addr) orelse return false;
            if (view.len < d.len) return false;
            const base = view.ptr[0..d.len];
            if (d.flags & vhost_user.VRING_DESC_F_WRITE != 0) {
                if (sc.n_outs == sc.outs.len) return false;
                sc.outs[sc.n_outs] = base;
                sc.n_outs += 1;
                sc.out_cap += d.len;
            } else {
                if (sc.n_ins == sc.ins.len) return false;
                sc.ins[sc.n_ins] = base;
                sc.n_ins += 1;
                var src = base;
                while (src.len > 0 and staged < stage_limit) {
                    const need_header = staged < in_header_bytes;
                    const limit = if (need_header) @min(stage_limit, in_header_bytes) else stage_limit;
                    const n = @min(src.len, limit - staged);
                    @memcpy(sc.in_buf[staged..][0..n], src[0..n]);
                    staged += n;
                    src = src[n..];
                    if (need_header and staged >= in_header_bytes) {
                        const hdr = get(InHeader, sc.in_buf, 0);
                        if (@as(Opcode, @fromBackingInt(hdr.opcode)) == .write)
                            stage_limit = @min(stage_limit, write_stage_limit);
                    }
                }
            }
            if (d.flags & vhost_user.VRING_DESC_F_NEXT == 0) break;
            idx = d.next;
        }
        sc.in_len = staged;
        return staged > 0;
    }

    fn handle(self: *Backend, sc: *Scratch, v: *vhost_user.Vring, head: u16) void {
        if (!self.gather(sc, v, head) or sc.in_len < in_header_bytes) {
            v.addUsed(&self.mem, head, 0);
            return;
        }
        const in = get(InHeader, sc.in_buf, 0);
        const body = sc.in_buf[0..@min(@as(usize, in.len), sc.in_len)];
        if (body.len < in_header_bytes) {
            v.addUsed(&self.mem, head, 0);
            return;
        }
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

        const r = self.dispatch(sc, op, in, args);
        self.finish(sc, v, head, in.unique, r.err, r.len);
    }

    const Reply = struct { err: i32 = err_ok, len: usize = 0 };

    fn dispatch(self: *Backend, sc: *Scratch, op: Opcode, in: InHeader, args: []const u8) Reply {
        // Operations that only read file data take the lock shared, so their
        // host I/O overlaps across queue workers; operations that add/remove
        // nodes or handles take it exclusively. Transport work (gather, the
        // reply copy in finish) runs outside the lock.
        const exclusive = switch (op) {
            .lookup,
            .setattr,
            .mknod,
            .mkdir,
            .unlink,
            .rmdir,
            .rename,
            .rename2,
            .link,
            .symlink,
            .open,
            .opendir,
            .create,
            .release,
            .releasedir,
            .readdir,
            .readdirplus,
            .fallocate,
            .copy_file_range,
            => true,
            else => false,
        };
        if (exclusive) {
            self.lock.lockUncancelable(self.io);
        } else {
            self.lock.lockSharedUncancelable(self.io);
        }
        defer if (exclusive) self.lock.unlock(self.io) else self.lock.unlockShared(self.io);
        switch (op) {
            .init => {
                if (args.len < @sizeOf(InitIn)) return .{ .err = err_inval };
                const ii = get(InitIn, args, 0);
                const out = InitOut{
                    .major = fuse_major,
                    .minor = @min(ii.minor, fuse_minor),
                    .max_readahead = ii.max_readahead,
                    .flags = ii.flags & supported_flags,
                    .max_background = 12,
                    .congestion_threshold = 9,
                    .max_write = max_reply,
                    .time_gran = 1,
                    .max_pages = 256,
                };
                put(InitOut, sc.out_buf, out_header_bytes, out);
                return .{ .len = @sizeOf(InitOut) };
            },
            .destroy => return .{},
            .lookup => {
                if (in.nodeid == 0) return .{ .err = err_inval };
                const name = cstr(args, 0) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!self.fs.nodeIsDir(in.nodeid)) return .{ .err = err_notdir };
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
                var e: EntryOut = .{ .nodeid = id, .entry_valid = entry_timeout, .attr_valid = attr_timeout };
                e.attr = Fs.attrFromOverlay(st, id);
                put(EntryOut, sc.out_buf, out_header_bytes, e);
                return .{ .len = @sizeOf(EntryOut) };
            },
            .getattr => {
                var a: Attr = .{};
                const r = self.fs.statNode(in.nodeid, &a);
                if (r != 0) return .{ .err = r };
                put(AttrOut, sc.out_buf, out_header_bytes, .{ .attr_valid = attr_timeout, .attr = a });
                return .{ .len = @sizeOf(AttrOut) };
            },
            .readlink => {
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                const cap = @min(sc.out_cap, sc.out_buf.len) -| out_header_bytes;
                const buf = sc.out_buf[out_header_bytes..][0..cap];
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
                put(OpenOut, sc.out_buf, out_header_bytes, .{ .fh = fh });
                return .{ .len = @sizeOf(OpenOut) };
            },
            .read => {
                if (args.len < @sizeOf(ReadIn)) return .{ .err = err_inval };
                const ri = get(ReadIn, args, 0);
                // With writable descriptors in hand (`handle`), read straight
                // into the guest's pages rather than staging through out_buf;
                // finish then writes only the header. Tests and callers with no
                // descriptors take the out_buf path.
                if (sc.n_outs == 0) {
                    const cap = @min(sc.out_buf.len - out_header_bytes, ri.size);
                    const buf = sc.out_buf[out_header_bytes..][0..cap];
                    const got = self.fs.readFh(ri.fh, buf, ri.offset);
                    if (got < 0) return .{ .err = @intCast(got) };
                    return .{ .len = @intCast(got) };
                }
                const got = self.readIntoOuts(sc, ri.fh, ri.offset, ri.size);
                if (got < 0) return .{ .err = @intCast(got) };
                sc.direct_payload = true;
                return .{ .len = @intCast(got) };
            },
            .release => {
                if (args.len < @sizeOf(ReleaseIn)) return .{ .err = err_inval };
                const ri = get(ReleaseIn, args, 0);
                self.fs.closeFh(ri.fh);
                return .{};
            },
            .flush => return .{},
            .fsync, .fsyncdir => {
                if (args.len < @sizeOf(FsyncIn)) return .{ .err = err_inval };
                const fi = get(FsyncIn, args, 0);
                const r = self.fs.fsyncFh(fi.fh);
                if (r != 0) return .{ .err = @intCast(r) };
                return .{};
            },
            .opendir => {
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                var st: fs.Stat = .{};
                const sr = self.fs.statPath(n.path, &st);
                if (sr != 0) return .{ .err = sr };
                if (st.kind != 1) return .{ .err = err_notdir };

                const fh = self.fs.next_fh;
                self.fs.next_fh += 1;
                self.fs.dirs.put(self.fs.alloc, fh, .{ .entries = &.{} }) catch return .{ .err = err_io };
                put(OpenOut, sc.out_buf, out_header_bytes, .{ .fh = fh });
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
                const cap = @min(sc.out_cap, sc.out_buf.len) -| out_header_bytes;
                const out = sc.out_buf[out_header_bytes..][0..cap];
                return .{ .len = self.emitDirents(dh, in.nodeid, ri.offset, out) };
            },
            .readdirplus => {
                if (args.len < @sizeOf(ReadIn)) return .{ .err = err_inval };
                const ri = get(ReadIn, args, 0);
                const dh = self.fs.dirs.getPtr(ri.fh) orelse return .{ .err = err_badf };
                const n = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (ri.offset == 0) {
                    const fresh = self.buildDirEntries(n) catch return .{ .err = err_io };
                    for (dh.entries) |e| {
                        self.fs.forget(e.ino, 1);
                        self.fs.alloc.free(e.name);
                    }
                    self.fs.alloc.free(dh.entries);
                    dh.entries = fresh;
                }
                const cap = @min(sc.out_cap, sc.out_buf.len) -| out_header_bytes;
                const out = sc.out_buf[out_header_bytes..][0..cap];
                return .{ .len = self.emitDirentsPlus(dh, in.nodeid, ri.offset, out) };
            },
            .lseek => {
                if (args.len < @sizeOf(LseekIn)) return .{ .err = err_inval };
                const li = get(LseekIn, args, 0);
                // A directory open has no byte offsets: Zig's walker rewinds
                // with SEEK_SET and the kernel carries the cookie in later
                // READDIR, so echoing the offset is enough.
                if (self.fs.dirs.get(li.fh) != null) {
                    if (li.whence != 0) return .{ .err = err_inval };
                    put(LseekOut, sc.out_buf, out_header_bytes, .{ .offset = li.offset });
                    return .{ .len = @sizeOf(LseekOut) };
                }
                const r = self.fs.lseekFh(li.fh, @bitCast(li.offset), li.whence);
                if (r < 0) return .{ .err = @intCast(r) };
                put(LseekOut, sc.out_buf, out_header_bytes, .{ .offset = @intCast(r) });
                return .{ .len = @sizeOf(LseekOut) };
            },
            .fallocate => {
                if (args.len < @sizeOf(FallocateIn)) return .{ .err = err_inval };
                const fi = get(FallocateIn, args, 0);
                const r = self.fs.fallocateFh(fi.fh, fi.offset, fi.length, fi.mode);
                if (r < 0) return .{ .err = @intCast(r) };
                return .{};
            },
            .copy_file_range => {
                if (args.len < @sizeOf(CopyFileRangeIn)) return .{ .err = err_inval };
                const ci = get(CopyFileRangeIn, args, 0);
                // The reply is eight bytes, so out_buf's payload area is free
                // scratch for the copy. This is a server-side copy: the data
                // never crosses the virtqueue.
                const scratch = sc.out_buf[out_header_bytes..];
                var copied: u64 = 0;
                while (copied < ci.len) {
                    const want = @min(ci.len - copied, scratch.len);
                    const n = self.fs.readFh(ci.fh_in, scratch[0..@intCast(want)], ci.off_in + copied);
                    if (n < 0) return .{ .err = @intCast(n) };
                    if (n == 0) break;
                    const wrote = self.fs.writeFh(ci.fh_out, scratch[0..@intCast(n)], ci.off_out + copied);
                    if (wrote < 0) return .{ .err = @intCast(wrote) };
                    copied += @intCast(wrote);
                    if (wrote != n) break;
                }
                put(CopyFileRangeOut, sc.out_buf, out_header_bytes, .{ .bytes_copied = copied });
                return .{ .len = @sizeOf(CopyFileRangeOut) };
            },
            .syncfs => return .{},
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
                put(StatfsOut, sc.out_buf, out_header_bytes, .{ .st = .{} });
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
                put(AttrOut, sc.out_buf, out_header_bytes, .{ .attr_valid = attr_timeout, .attr = a });
                return .{ .len = @sizeOf(AttrOut) };
            },
            .write => {
                if (args.len < @sizeOf(WriteIn)) return .{ .err = err_inval };
                const wi = get(WriteIn, args, 0);
                // With readable descriptors in hand (`handle`), pass their
                // pages to the service instead of the copy the gather staged
                // in `in_buf`. Tests and direct callers use the staged bytes.
                const wrote = if (sc.n_ins > 0)
                    self.fs.writeFhVectored(wi.fh, self.writeSlices(sc, wi.size), wi.offset)
                else blk: {
                    const data = args[@sizeOf(WriteIn)..];
                    const n = @min(data.len, wi.size);
                    break :blk self.fs.writeFh(wi.fh, data[0..n], wi.offset);
                };
                if (wrote < 0) return .{ .err = @intCast(wrote) };
                put(WriteOut, sc.out_buf, out_header_bytes, .{ .size = @intCast(wrote) });
                return .{ .len = @sizeOf(WriteOut) };
            },
            .create => {
                if (args.len < @sizeOf(CreateIn)) return .{ .err = err_inval };
                const ci = get(CreateIn, args, 0);
                const name = cstr(args, @sizeOf(CreateIn)) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!self.fs.nodeIsDir(in.nodeid)) return .{ .err = err_notdir };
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
                    .entry = .{ .nodeid = id, .entry_valid = entry_timeout, .attr_valid = attr_timeout, .attr = Fs.attrFromOverlay(st, id) },
                    .open = .{ .fh = self.fs.addFile(cr.entry, fd) },
                };
                put(CreateOut, sc.out_buf, out_header_bytes, co);
                return .{ .len = @sizeOf(CreateOut) };
            },
            .mknod => {
                if (args.len < @sizeOf(MknodIn)) return .{ .err = err_inval };
                const mi = get(MknodIn, args, 0);
                const name = cstr(args, @sizeOf(MknodIn)) orelse return .{ .err = err_inval };
                // Regular files and AF_UNIX sockets are supported; devices,
                // fifos, and block specials are out of scope.
                const type_bits = mi.mode & 0o170000;
                const is_socket = type_bits == 0o140000;
                if (type_bits != 0o100000 and !is_socket) return .{ .err = err_nosys };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!self.fs.nodeIsDir(in.nodeid)) return .{ .err = err_notdir };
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
                if (is_socket) self.fs.markSocket(path) catch {
                    self.fs.alloc.free(path);
                    return .{ .err = err_nomem };
                };
                _ = self.fs.setModePath(path, mi.mode);
                var st: fs.Stat = .{};
                const sr = self.fs.statPath(path, &st);
                if (sr != 0) {
                    if (is_socket) self.fs.unmarkSocket(path);
                    self.fs.alloc.free(path);
                    return .{ .err = sr };
                }
                const id = self.fs.register(path) catch |e| {
                    if (is_socket) self.fs.unmarkSocket(path);
                    self.fs.alloc.free(path);
                    return .{ .err = errnoOf(e) };
                };
                put(EntryOut, sc.out_buf, out_header_bytes, .{ .nodeid = id, .entry_valid = entry_timeout, .attr_valid = attr_timeout, .attr = Fs.attrFromOverlay(st, id) });
                return .{ .len = @sizeOf(EntryOut) };
            },
            .mkdir => {
                if (args.len < @sizeOf(MkdirIn)) return .{ .err = err_inval };
                const name = cstr(args, @sizeOf(MkdirIn)) orelse return .{ .err = err_inval };
                const mk = get(MkdirIn, args, 0);
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!self.fs.nodeIsDir(in.nodeid)) return .{ .err = err_notdir };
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
                put(EntryOut, sc.out_buf, out_header_bytes, .{ .nodeid = id, .entry_valid = entry_timeout, .attr_valid = attr_timeout, .attr = Fs.attrFromOverlay(st, id) });
                return .{ .len = @sizeOf(EntryOut) };
            },
            .unlink => {
                const name = cstr(args, 0) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!self.fs.nodeIsDir(in.nodeid)) return .{ .err = err_notdir };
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
                if (!self.fs.nodeIsDir(in.nodeid)) return .{ .err = err_notdir };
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
                if (!self.fs.nodeIsDir(in.nodeid) or !self.fs.nodeIsDir(newdir)) return .{ .err = err_notdir };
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
                if (!self.fs.nodeIsDir(in.nodeid)) return .{ .err = err_notdir };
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
                put(EntryOut, sc.out_buf, out_header_bytes, .{ .nodeid = id, .entry_valid = entry_timeout, .attr_valid = attr_timeout, .attr = Fs.attrFromOverlay(st, id) });
                return .{ .len = @sizeOf(EntryOut) };
            },
            .symlink => {
                const name = cstr(args, 0) orelse return .{ .err = err_inval };
                const target = cstr(args, name.len + 1) orelse return .{ .err = err_inval };
                const parent = self.fs.node(in.nodeid) orelse return .{ .err = err_noent };
                if (!self.fs.nodeIsDir(in.nodeid)) return .{ .err = err_notdir };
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
                put(EntryOut, sc.out_buf, out_header_bytes, .{ .nodeid = id, .entry_valid = entry_timeout, .attr_valid = attr_timeout, .attr = Fs.attrFromOverlay(st, id) });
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

    /// emitDirentsPlus is emitDirents with a full `fuse_entry_out` per record:
    /// one round trip for a listing plus the lookups that would otherwise
    /// follow it. It costs a stat per entry, which is the trade READDIRPLUS
    /// makes for directory-heavy work like path resolution and globbing.
    fn emitDirentsPlus(self: *Backend, dh: *Fs.DirHandle, self_ino: u64, offset: u64, out: []u8) usize {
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
            const node = self.fs.node(ino) orelse continue;
            var st: fs.Stat = .{};
            const sr = self.fs.statPath(node.path, &st);
            if (sr != 0) continue;
            const reclen = std.mem.alignForward(usize, direntplus_name_offset + name.len, 8);
            if (written + reclen > out.len) break;
            const entry = EntryOut{ .nodeid = ino, .entry_valid = entry_timeout, .attr_valid = attr_timeout, .attr = Fs.attrFromOverlay(st, ino) };
            put(EntryOut, out, written, entry);
            put(Dirent, out, written + @sizeOf(EntryOut), .{ .ino = ino, .off = index + 1, .namelen = @intCast(name.len), .type = typ });
            @memcpy(out[written + direntplus_name_offset ..][0..name.len], name);
            @memset(out[written + direntplus_name_offset + name.len .. written + reclen], 0);
            written += reclen;
        }
        return written;
    }

    fn finish(self: *Backend, sc: *Scratch, v: *vhost_user.Vring, head: u16, unique: u64, err: i32, payload_len: usize) void {
        var total = out_header_bytes + payload_len;
        var code = err;
        if (total > sc.out_cap) {
            total = out_header_bytes;
            code = err_io;
        }
        put(OutHeader, sc.out_buf, 0, .{ .len = @intCast(total), .err = code, .unique = unique });
        // A direct reply already has its payload in `outs`; only the header is
        // still in out_buf and has to be copied over.
        const copy_end: usize = if (sc.direct_payload) out_header_bytes else total;
        var off: usize = 0;
        for (sc.outs[0..sc.n_outs]) |s| {
            if (off >= copy_end) break;
            const n = @min(s.len, copy_end - off);
            @memcpy(s[0..n], sc.out_buf[off..][0..n]);
            off += n;
        }
        v.addUsed(&self.mem, head, @intCast(total));
    }

    /// writeSlices returns the pieces of a WRITE request's data from the
    /// guest's readable descriptors, skipping the request header and the write
    /// header, up to `want` bytes. The pieces borrow `ins`, which `gather`
    /// refreshes for the next request.
    fn writeSlices(self: *Backend, sc: *Scratch, want: u32) []const []const u8 {
        _ = self;
        var skip: usize = in_header_bytes + @sizeOf(WriteIn);
        var remaining: usize = want;
        var count: usize = 0;
        var i: usize = 0;
        while (remaining > 0 and i < sc.n_ins) : (i += 1) {
            const s = sc.ins[i];
            if (skip >= s.len) {
                skip -= s.len;
                continue;
            }
            const data = s[skip..][0..@min(s.len - skip, remaining)];
            skip = 0;
            sc.write_slices[count] = data;
            count += 1;
            remaining -= data.len;
        }
        return sc.write_slices[0..count];
    }

    /// readIntoOuts reads the reply payload into the guest's writable
    /// descriptors, starting `out_header_bytes` in so `finish` can prepend the
    /// header. It returns the bytes read, or a negative errno.
    fn readIntoOuts(self: *Backend, sc: *Scratch, fh: u64, offset: u64, want: u32) i64 {
        var remaining: usize = @min(@as(usize, want), sc.out_cap -| out_header_bytes);
        var skip: usize = out_header_bytes;
        var file_off = offset;
        var total: usize = 0;
        var i: usize = 0;
        while (remaining > 0 and i < sc.n_outs) : (i += 1) {
            const s = sc.outs[i];
            if (skip >= s.len) {
                skip -= s.len;
                continue;
            }
            const dst = s[skip..][0..@min(s.len - skip, remaining)];
            skip = 0;
            const n = self.fs.readFh(fh, dst, file_off);
            if (n < 0) return n;
            if (n == 0) break;
            const got: usize = @intCast(n);
            file_off += got;
            total += got;
            remaining -= got;
        }
        return @intCast(total);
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
            .get_protocol_features => try vhost_user.sendU64Reply(conn, request, vhost_user.VHOST_USER_PROTOCOL_F_MQ | vhost_user.VHOST_USER_PROTOCOL_F_CONFIG),
            .set_protocol_features => {},
            .set_mem_table => try backend.mem.handleMemTable(body, fds[0..r.nfds]),
            .set_vring_num => {
                if (body.len >= 8) {
                    const index = std.mem.readInt(u32, body[0..4], .little);
                    const num = std.mem.readInt(u32, body[4..8], .little);
                    if (index < MAX_QUEUE_NUM) _ = backend.vrings[index].setNum(num);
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
                            backend.vrings[index].last_avail = @truncate(num);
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
            runWorkers(conn, &backend, stop_fd) catch {};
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

/// runWorkers serves the share with one thread per request queue. The caller's
/// thread answers vhost-user control messages and starts a worker when a queue
/// comes up; each worker drains its own kick eventfd and calls the shared
/// service. `stop_fd` ending or the connection closing stops everyone.
fn runWorkers(conn: i32, backend: *Backend, stop_fd: i32) !void {
    const shut_fd = try vhost_user.makeWakeFd();
    defer _ = linux.close(shut_fd);

    var workers: [MAX_QUEUE_NUM]Worker = undefined;
    var threads: [MAX_QUEUE_NUM]?std.Thread = @splat(null);
    var started: [MAX_QUEUE_NUM]bool = @splat(false);
    spawnReadyWorkers(backend, &workers, &threads, &started, shut_fd);

    const epfd = try vhost_user.checkRc(@intCast(linux.epoll_create1(linux.EPOLL.CLOEXEC)));
    defer _ = linux.close(epfd);
    try vhost_user.epollAdd(epfd, conn, linux.EPOLL.IN);
    try vhost_user.epollAdd(epfd, stop_fd, linux.EPOLL.IN);

    var events: [2]linux.epoll_event = undefined;
    while (true) {
        const n = linux.epoll_wait(epfd, &events, events.len, -1);
        if (linux.errno(n) == .INTR) continue;
        if (n <= 0) continue;
        var stop = false;
        for (events[0..@intCast(n)]) |ev| {
            if (ev.data.fd == stop_fd) {
                stop = true;
                break;
            }
            if (ev.data.fd == conn) {
                serviceControl(conn, backend) catch {
                    stop = true;
                    break;
                };
                spawnReadyWorkers(backend, &workers, &threads, &started, shut_fd);
            }
        }
        if (stop) break;
    }

    // A single eventfd write makes shut_fd readable for every worker's epoll.
    vhost_user.wake(shut_fd);
    for (started, 0..) |is, i| {
        if (!is) continue;
        if (threads[i]) |t| {
            t.join();
            workers[i].sc.deinit(backend.alloc);
        }
    }
}

/// Worker is one request queue's thread state: its own scratch and the shared
/// backend.
const Worker = struct {
    backend: *Backend,
    sc: Scratch,
    index: usize,
    shut_fd: i32,
};

/// spawnReadyWorkers starts a thread for every request queue that is enabled
/// and has both eventfds. Queues that come up later are started here too. A
/// queue whose scratch cannot be allocated or whose thread cannot be spawned is
/// skipped rather than aborting the whole share; the failure is a resource
/// exhaustion that the guest will observe as a stalled queue.
fn spawnReadyWorkers(
    backend: *Backend,
    workers: *[MAX_QUEUE_NUM]Worker,
    threads: *[MAX_QUEUE_NUM]?std.Thread,
    started: *[MAX_QUEUE_NUM]bool,
    shut_fd: i32,
) void {
    var index: usize = 1;
    while (index < MAX_QUEUE_NUM) : (index += 1) {
        if (started[index]) continue;
        const v = &backend.vrings[index];
        if (v.kick_fd < 0 or v.call_fd < 0 or !v.enabled) continue;
        const sc = Scratch.init(backend.alloc) catch continue;
        workers[index] = .{
            .backend = backend,
            .sc = sc,
            .index = index,
            .shut_fd = shut_fd,
        };
        started[index] = true;
        threads[index] = std.Thread.spawn(.{}, workerMain, .{&workers[index]}) catch {
            workers[index].sc.deinit(backend.alloc);
            started[index] = false;
            continue;
        };
    }
}

/// workerMain drains one queue until the shutdown eventfd is readable.
fn workerMain(worker: *Worker) void {
    const v = &worker.backend.vrings[worker.index];
    const epfd = vhost_user.checkRc(@intCast(linux.epoll_create1(linux.EPOLL.CLOEXEC))) catch return;
    defer _ = linux.close(epfd);
    vhost_user.epollAdd(epfd, v.kick_fd, linux.EPOLL.IN) catch return;
    vhost_user.epollAdd(epfd, worker.shut_fd, linux.EPOLL.IN) catch return;
    var events: [2]linux.epoll_event = undefined;
    while (true) {
        const n = linux.epoll_wait(epfd, &events, events.len, -1);
        if (linux.errno(n) == .INTR) continue;
        if (n <= 0) continue;
        for (events[0..@intCast(n)]) |ev| {
            if (ev.data.fd == worker.shut_fd) return;
            drain(worker.backend, &worker.sc, v);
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
        .get_protocol_features => try vhost_user.sendU64Reply(conn, request, vhost_user.VHOST_USER_PROTOCOL_F_MQ | vhost_user.VHOST_USER_PROTOCOL_F_CONFIG),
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
fn drain(backend: *Backend, sc: *Scratch, v: *vhost_user.Vring) void {
    var count: u64 = 0;
    _ = linux.read(v.kick_fd, std.mem.asBytes(&count).ptr, 8);
    while (v.popAvail(&backend.mem)) |head| backend.handle(sc, v, head);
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

test "init negotiates writeback caching and a positive attr timeout" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var backend = try Backend.init(a, io, .{ .mounts = &.{}, .ro = mem.ro(), .tag = "fs0" });
    defer backend.deinit();
    var sc = try Scratch.init(a);
    defer sc.deinit(a);
    sc.out_cap = sc.out_buf.len;

    const ii = InitIn{ .major = fuse_major, .minor = fuse_minor, .flags = supported_flags };
    const r = backend.dispatch(&sc, .init, .{ .nodeid = root_nodeid, .unique = 1 }, std.mem.asBytes(&ii));
    try std.testing.expectEqual(err_ok, r.err);
    const out = get(InitOut, sc.out_buf, out_header_bytes);
    try std.testing.expect(out.flags & fuse_writeback_cache != 0);
    try std.testing.expect(out.flags & fuse_async_dio != 0);
    try std.testing.expect(out.flags & fuse_cache_symlinks != 0);
    try std.testing.expect(out.flags & fuse_do_readdirplus != 0);

    const e = EntryOut{ .entry_valid = entry_timeout, .attr_valid = attr_timeout };
    try std.testing.expectEqual(entry_timeout, e.entry_valid);
    const ao = AttrOut{ .attr_valid = attr_timeout };
    try std.testing.expectEqual(attr_timeout, ao.attr_valid);
}

test "the backend advertises its request queue count" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var backend = try Backend.init(a, io, .{ .mounts = &.{}, .ro = mem.ro(), .tag = "fs0" });
    defer backend.deinit();
    try std.testing.expectEqual(request_queue_count, backend.config.num_request_queues);
    try std.testing.expect(MAX_QUEUE_NUM == request_queue_count + 1);
}

test "readdirplus returns an entry and attr per dirent" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "hello" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);

    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var backend = try Backend.init(a, io, .{ .mounts = &.{.{ .dst = "/", .upper_path = path_buf[0..n] }}, .ro = mem.ro(), .tag = "fs0" });
    defer backend.deinit();
    var sc = try Scratch.init(a);
    defer sc.deinit(a);
    sc.out_cap = sc.out_buf.len;

    var r = backend.dispatch(&sc, .opendir, .{ .nodeid = root_nodeid, .unique = 1 }, std.mem.asBytes(&OpenIn{}));
    try std.testing.expectEqual(err_ok, r.err);
    const dh = get(OpenOut, sc.out_buf, out_header_bytes);

    const ri = ReadIn{ .fh = dh.fh, .offset = 0, .size = 4096 };
    r = backend.dispatch(&sc, .readdirplus, .{ .nodeid = root_nodeid, .unique = 2 }, std.mem.asBytes(&ri));
    try std.testing.expectEqual(err_ok, r.err);
    const listing = sc.out_buf[out_header_bytes..][0..r.len];

    // Walk the `fuse_direntplus` records: entry, dirent, then name.
    var off: usize = 0;
    var saw_file = false;
    while (off < listing.len) {
        const entry = get(EntryOut, listing, off);
        const dent = get(Dirent, listing, off + @sizeOf(EntryOut));
        const name = listing[off + direntplus_name_offset ..][0..dent.namelen];
        if (std.mem.eql(u8, name, "f.txt")) {
            saw_file = true;
            try std.testing.expectEqual(@as(u64, 5), entry.attr.size);
            try std.testing.expect(entry.nodeid != 0);
        }
        off += std.mem.alignForward(usize, direntplus_name_offset + dent.namelen, 8);
    }
    try std.testing.expect(saw_file);
}

test "lseek, fallocate, and fsync over an open file" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.bin", .data = "abcdef" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);

    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var backend = try Backend.init(a, io, .{ .mounts = &.{.{ .dst = "/", .upper_path = path_buf[0..n] }}, .ro = mem.ro(), .tag = "fs0" });
    defer backend.deinit();
    var sc = try Scratch.init(a);
    defer sc.deinit(a);
    sc.out_cap = sc.out_buf.len;

    var name_args: [8]u8 = @splat(0);
    @memcpy(name_args[0..6], "f.bin\x00");
    var r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 1 }, name_args[0..6]);
    try std.testing.expectEqual(err_ok, r.err);
    const entry = get(EntryOut, sc.out_buf, out_header_bytes);
    try std.testing.expectEqual(@as(u64, 6), entry.attr.size);

    r = backend.dispatch(&sc, .open, .{ .nodeid = entry.nodeid, .unique = 2 }, std.mem.asBytes(&OpenIn{ .flags = 2 }));
    try std.testing.expectEqual(err_ok, r.err);
    const o = get(OpenOut, sc.out_buf, out_header_bytes);

    const fa = FallocateIn{ .fh = o.fh, .offset = 0, .length = 16, .mode = 0 };
    r = backend.dispatch(&sc, .fallocate, .{ .nodeid = entry.nodeid, .unique = 3 }, std.mem.asBytes(&fa));
    try std.testing.expectEqual(err_ok, r.err);
    r = backend.dispatch(&sc, .getattr, .{ .nodeid = entry.nodeid, .unique = 4 }, &.{});
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(@as(u64, 16), get(AttrOut, sc.out_buf, out_header_bytes).attr.size);

    const li = LseekIn{ .fh = o.fh, .offset = @bitCast(@as(i64, -4)), .whence = 2 };
    r = backend.dispatch(&sc, .lseek, .{ .nodeid = entry.nodeid, .unique = 5 }, std.mem.asBytes(&li));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(@as(u64, 12), get(LseekOut, sc.out_buf, out_header_bytes).offset);

    const fi = FsyncIn{ .fh = o.fh };
    r = backend.dispatch(&sc, .fsync, .{ .nodeid = entry.nodeid, .unique = 6 }, std.mem.asBytes(&fi));
    try std.testing.expectEqual(err_ok, r.err);
}

test "read fills the guest descriptors without staging" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "hello world" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);

    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var backend = try Backend.init(a, io, .{ .mounts = &.{.{ .dst = "/", .upper_path = path_buf[0..n] }}, .ro = mem.ro(), .tag = "fs0" });
    defer backend.deinit();
    var sc = try Scratch.init(a);
    defer sc.deinit(a);
    sc.out_cap = sc.out_buf.len;

    var name_args: [8]u8 = @splat(0);
    @memcpy(name_args[0..6], "f.txt\x00");
    var r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 1 }, name_args[0..6]);
    try std.testing.expectEqual(err_ok, r.err);
    const entry = get(EntryOut, sc.out_buf, out_header_bytes);
    r = backend.dispatch(&sc, .open, .{ .nodeid = entry.nodeid, .unique = 2 }, std.mem.asBytes(&OpenIn{}));
    try std.testing.expectEqual(err_ok, r.err);
    const o = get(OpenOut, sc.out_buf, out_header_bytes);

    // Two writable descriptors with a gap between the header and the payload.
    var buf: [64]u8 = @splat(0);
    sc.outs[0] = buf[0..32];
    sc.outs[1] = buf[32..64];
    sc.n_outs = 2;
    sc.out_cap = 64;
    sc.direct_payload = false;

    const ri = ReadIn{ .fh = o.fh, .offset = 6, .size = 5 };
    r = backend.dispatch(&sc, .read, .{ .nodeid = entry.nodeid, .unique = 3 }, std.mem.asBytes(&ri));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expect(sc.direct_payload);
    try std.testing.expectEqual(@as(usize, 5), r.len);
    try std.testing.expectEqualStrings("world", buf[out_header_bytes..][0..5]);
}

test "write takes its data straight from the guest descriptors" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);

    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var backend = try Backend.init(a, io, .{ .mounts = &.{.{ .dst = "/", .upper_path = path_buf[0..n] }}, .ro = mem.ro(), .tag = "fs0" });
    defer backend.deinit();
    var sc = try Scratch.init(a);
    defer sc.deinit(a);
    sc.out_cap = sc.out_buf.len;

    var name_args: [8]u8 = @splat(0);
    @memcpy(name_args[0..6], "f.txt\x00");
    var r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 1 }, name_args[0..6]);
    try std.testing.expectEqual(err_ok, r.err);
    const entry = get(EntryOut, sc.out_buf, out_header_bytes);
    r = backend.dispatch(&sc, .open, .{ .nodeid = entry.nodeid, .unique = 2 }, std.mem.asBytes(&OpenIn{ .flags = 2 }));
    try std.testing.expectEqual(err_ok, r.err);
    const o = get(OpenOut, sc.out_buf, out_header_bytes);

    // A write request split across two readable descriptors: the first holds
    // the headers, the second the payload.
    const req_len = in_header_bytes + @sizeOf(WriteIn) + 11;
    var req: [128]u8 = @splat(0);
    put(InHeader, &req, 0, .{ .len = @intCast(req_len), .opcode = @backingInt(Opcode.write), .unique = 1, .nodeid = entry.nodeid });
    put(WriteIn, &req, in_header_bytes, .{ .fh = o.fh, .offset = 0, .size = 11 });
    @memcpy(req[in_header_bytes + @sizeOf(WriteIn) ..][0..11], "hello world");
    sc.ins[0] = req[0..24];
    sc.ins[1] = req[24..req_len];
    sc.n_ins = 2;

    r = backend.dispatch(&sc, .write, .{ .nodeid = entry.nodeid, .unique = 1 }, req[in_header_bytes..req_len]);
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(@as(u32, 11), get(WriteOut, sc.out_buf, out_header_bytes).size);

    const rri = ReadIn{ .fh = o.fh, .offset = 0, .size = 16 };
    r = backend.dispatch(&sc, .read, .{ .nodeid = entry.nodeid, .unique = 4 }, std.mem.asBytes(&rri));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqualStrings("hello world", sc.out_buf[out_header_bytes..][0..r.len]);
}

test "copy_file_range copies server-side" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "src.txt", .data = "hello world" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dst.txt", .data = "" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);

    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var backend = try Backend.init(a, io, .{ .mounts = &.{.{ .dst = "/", .upper_path = path_buf[0..n] }}, .ro = mem.ro(), .tag = "fs0" });
    defer backend.deinit();
    var sc = try Scratch.init(a);
    defer sc.deinit(a);
    sc.out_cap = sc.out_buf.len;

    var name_args: [8]u8 = @splat(0);
    @memcpy(name_args[0..8], "src.txt\x00");
    var r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 1 }, name_args[0..8]);
    try std.testing.expectEqual(err_ok, r.err);
    const src = get(EntryOut, sc.out_buf, out_header_bytes);
    r = backend.dispatch(&sc, .open, .{ .nodeid = src.nodeid, .unique = 2 }, std.mem.asBytes(&OpenIn{}));
    try std.testing.expectEqual(err_ok, r.err);
    const src_open = get(OpenOut, sc.out_buf, out_header_bytes);

    @memcpy(name_args[0..8], "dst.txt\x00");
    r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 3 }, name_args[0..8]);
    try std.testing.expectEqual(err_ok, r.err);
    const dst = get(EntryOut, sc.out_buf, out_header_bytes);
    r = backend.dispatch(&sc, .open, .{ .nodeid = dst.nodeid, .unique = 4 }, std.mem.asBytes(&OpenIn{ .flags = 2 }));
    try std.testing.expectEqual(err_ok, r.err);
    const dst_open = get(OpenOut, sc.out_buf, out_header_bytes);

    const ci = CopyFileRangeIn{ .fh_in = src_open.fh, .fh_out = dst_open.fh, .len = 11 };
    r = backend.dispatch(&sc, .copy_file_range, .{ .nodeid = src.nodeid, .unique = 5 }, std.mem.asBytes(&ci));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(@as(u64, 11), get(CopyFileRangeOut, sc.out_buf, out_header_bytes).bytes_copied);

    const rri = ReadIn{ .fh = dst_open.fh, .offset = 0, .size = 16 };
    r = backend.dispatch(&sc, .read, .{ .nodeid = dst.nodeid, .unique = 6 }, std.mem.asBytes(&rri));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqualStrings("hello world", sc.out_buf[out_header_bytes..][0..r.len]);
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
    var sc = try Scratch.init(a);
    defer sc.deinit(a);
    sc.out_cap = sc.out_buf.len;

    // LOOKUP "images" at the root, then READDIR it: the nested mount's first
    // component ("base") must be listed.
    var in_args: [8]u8 = @splat(0);
    @memcpy(in_args[0..7], "images\x00");
    var r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 1 }, in_args[0..7]);
    try std.testing.expectEqual(err_ok, r.err);
    const images_id = get(EntryOut, sc.out_buf, out_header_bytes).nodeid;

    r = backend.dispatch(&sc, .opendir, .{ .nodeid = images_id, .unique = 2 }, std.mem.asBytes(&OpenIn{}));
    try std.testing.expectEqual(err_ok, r.err);
    const dh = get(OpenOut, sc.out_buf, out_header_bytes);
    const ri = ReadIn{ .fh = dh.fh, .offset = 0, .size = 1024 };
    r = backend.dispatch(&sc, .readdir, .{ .nodeid = images_id, .unique = 3 }, std.mem.asBytes(&ri));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expect(std.mem.indexOf(u8, sc.out_buf[out_header_bytes..][0..r.len], "base") != null);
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
    var sc = try Scratch.init(a);
    defer sc.deinit(a);
    sc.out_cap = sc.out_buf.len;

    // GETATTR root: a synthesized directory, not ENOENT.
    var r = backend.dispatch(&sc, .getattr, .{ .nodeid = root_nodeid, .unique = 1 }, &.{});
    try std.testing.expectEqual(err_ok, r.err);
    const root_attr = get(AttrOut, sc.out_buf, out_header_bytes).attr;
    try std.testing.expectEqual(@as(u32, 0o040000), root_attr.mode & 0o170000);

    // LOOKUP "in" at the root, then "url.txt" inside it.
    var in_args: [8]u8 = @splat(0);
    @memcpy(in_args[0..3], "in\x00");
    r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 2 }, in_args[0..3]);
    try std.testing.expectEqual(err_ok, r.err);
    const in_id = get(EntryOut, sc.out_buf, out_header_bytes).nodeid;

    var url_args: [16]u8 = @splat(0);
    @memcpy(url_args[0..8], "url.txt\x00");
    r = backend.dispatch(&sc, .lookup, .{ .nodeid = in_id, .unique = 3 }, url_args[0..8]);
    try std.testing.expectEqual(err_ok, r.err);
    const url_id = get(EntryOut, sc.out_buf, out_header_bytes).nodeid;

    r = backend.dispatch(&sc, .open, .{ .nodeid = url_id, .unique = 4 }, std.mem.asBytes(&OpenIn{}));
    try std.testing.expectEqual(err_ok, r.err);
    const opened = get(OpenOut, sc.out_buf, out_header_bytes);
    const ri = ReadIn{ .fh = opened.fh, .offset = 0, .size = 32 };
    r = backend.dispatch(&sc, .read, .{ .nodeid = url_id, .unique = 5 }, std.mem.asBytes(&ri));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqualStrings("http://example/", sc.out_buf[out_header_bytes..][0..r.len]);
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
    var sc = try Scratch.init(a);
    defer sc.deinit(a);
    sc.out_cap = sc.out_buf.len;

    // LOOKUP root "hello.txt".
    var lookup_args: [64]u8 = @splat(0);
    @memcpy(lookup_args[0..10], "hello.txt\x00");
    var r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 1 }, lookup_args[0..10]);
    try std.testing.expectEqual(err_ok, r.err);
    const entry = get(EntryOut, sc.out_buf, out_header_bytes);
    try std.testing.expectEqual(@as(u64, 8), entry.attr.size);
    const file_id = entry.nodeid;
    const file_ino = entry.attr.ino;

    // OPEN then READ the whole file.
    const oi = OpenIn{};
    r = backend.dispatch(&sc, .open, .{ .nodeid = file_id, .unique = 2 }, std.mem.asBytes(&oi));
    try std.testing.expectEqual(err_ok, r.err);
    const opened = get(OpenOut, sc.out_buf, out_header_bytes);

    const ri = ReadIn{ .fh = opened.fh, .offset = 0, .size = 64 };
    r = backend.dispatch(&sc, .read, .{ .nodeid = file_id, .unique = 3 }, std.mem.asBytes(&ri));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqualStrings("hi there", sc.out_buf[out_header_bytes..][0..r.len]);
    _ = backend.dispatch(&sc, .release, .{ .nodeid = file_id }, std.mem.asBytes(&ReleaseIn{ .fh = opened.fh }));

    // Open the directory before CREATE: the first READDIR must see entries
    // created after OPENDIR, not a stale snapshot.
    r = backend.dispatch(&sc, .opendir, .{ .nodeid = root_nodeid, .unique = 40 }, std.mem.asBytes(&OpenIn{}));
    try std.testing.expectEqual(err_ok, r.err);
    const early_dir = get(OpenOut, sc.out_buf, out_header_bytes);

    // CREATE a new file and WRITE to it.
    var create_args: [64]u8 = @splat(0);
    put(CreateIn, &create_args, 0, .{ .flags = 1 });
    @memcpy(create_args[@sizeOf(CreateIn)..][0..7], "new.txt");
    create_args[@sizeOf(CreateIn) + 7] = 0;
    r = backend.dispatch(&sc, .create, .{ .nodeid = root_nodeid, .unique = 4 }, create_args[0 .. @sizeOf(CreateIn) + 8]);
    try std.testing.expectEqual(err_ok, r.err);
    const made = get(CreateOut, sc.out_buf, out_header_bytes);

    var write_args: [64]u8 = @splat(0);
    put(WriteIn, &write_args, 0, .{ .fh = made.open.fh, .offset = 0, .size = 3 });
    @memcpy(write_args[@sizeOf(WriteIn)..][0..3], "abc");
    r = backend.dispatch(&sc, .write, .{ .nodeid = made.entry.nodeid, .unique = 5 }, write_args[0 .. @sizeOf(WriteIn) + 3]);
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(@as(u32, 3), get(WriteOut, sc.out_buf, out_header_bytes).size);
    _ = backend.dispatch(&sc, .release, .{ .nodeid = made.entry.nodeid }, std.mem.asBytes(&ReleaseIn{ .fh = made.open.fh }));

    // The new file is visible with its written size.
    var new_args: [64]u8 = @splat(0);
    @memcpy(new_args[0..8], "new.txt\x00");
    r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 6 }, new_args[0..8]);
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(@as(u64, 3), get(EntryOut, sc.out_buf, out_header_bytes).attr.size);

    r = backend.dispatch(&sc, .readdir, .{ .nodeid = root_nodeid, .unique = 41 }, std.mem.asBytes(&ReadIn{ .fh = early_dir.fh, .offset = 0, .size = 1024 }));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expect(std.mem.indexOf(u8, sc.out_buf[out_header_bytes..][0..r.len], "new.txt") != null);
    _ = backend.dispatch(&sc, .releasedir, .{ .nodeid = root_nodeid }, std.mem.asBytes(&ReleaseIn{ .fh = early_dir.fh }));

    // OPENDIR + READDIR sees both files.
    const dir_open: OpenIn = .{};
    r = backend.dispatch(&sc, .opendir, .{ .nodeid = root_nodeid, .unique = 7 }, std.mem.asBytes(&dir_open));
    try std.testing.expectEqual(err_ok, r.err);
    const dir = get(OpenOut, sc.out_buf, out_header_bytes);
    const dri = ReadIn{ .fh = dir.fh, .offset = 0, .size = 1024 };
    r = backend.dispatch(&sc, .readdir, .{ .nodeid = root_nodeid, .unique = 8 }, std.mem.asBytes(&dri));
    try std.testing.expectEqual(err_ok, r.err);
    const listing = sc.out_buf[out_header_bytes..][0..r.len];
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
    r = backend.dispatch(&sc, .lseek, .{ .nodeid = root_nodeid, .unique = 9 }, std.mem.asBytes(&LseekIn{ .fh = dir.fh, .offset = 0 }));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(@as(u64, 0), get(LseekOut, sc.out_buf, out_header_bytes).offset);
    r = backend.dispatch(&sc, .readdir, .{ .nodeid = root_nodeid, .unique = 10 }, std.mem.asBytes(&dri));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expect(std.mem.indexOf(u8, sc.out_buf[out_header_bytes..][0..r.len], "hello.txt") != null);
    _ = backend.dispatch(&sc, .releasedir, .{ .nodeid = root_nodeid }, std.mem.asBytes(&ReleaseIn{ .fh = dir.fh }));

    // Dropping every lookup reference must not recycle the inode. A rename
    // updates the node's name while retaining that same identity.
    backend.fs.forget(file_id, 1);
    var again_args: [64]u8 = @splat(0);
    @memcpy(again_args[0..10], "hello.txt\x00");
    r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 9 }, again_args[0..10]);
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(file_id, get(EntryOut, sc.out_buf, out_header_bytes).nodeid);

    var rename_args: [64]u8 = @splat(0);
    put(RenameIn, &rename_args, 0, .{ .newdir = root_nodeid });
    const rename_names = "hello.txt\x00renamed.txt\x00";
    @memcpy(rename_args[@sizeOf(RenameIn)..][0..rename_names.len], rename_names);
    r = backend.dispatch(&sc, .rename, .{ .nodeid = root_nodeid, .unique = 10 }, rename_args[0 .. @sizeOf(RenameIn) + rename_names.len]);
    try std.testing.expectEqual(err_ok, r.err);
    r = backend.dispatch(&sc, .getattr, .{ .nodeid = file_id, .unique = 11 }, &.{});
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expectEqual(file_ino, get(AttrOut, sc.out_buf, out_header_bytes).attr.ino);
}

// FUSE has no socket inode type; the backend keeps a regular placeholder and
// reports S_IFSOCK so the guest kernel can bind and connect AF_UNIX paths.
test "mknod creates a socket node and unlink removes it" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);

    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var backend = try Backend.init(a, io, .{ .mounts = &.{.{ .dst = "/", .upper_path = path_buf[0..n] }}, .ro = mem.ro(), .tag = "fs0" });
    defer backend.deinit();
    var sc = try Scratch.init(a);
    defer sc.deinit(a);
    sc.out_cap = sc.out_buf.len;

    var mknod_args: [64]u8 = @splat(0);
    put(MknodIn, &mknod_args, 0, .{ .mode = 0o140700 });
    @memcpy(mknod_args[@sizeOf(MknodIn)..][0..5], "sock\x00");
    var r = backend.dispatch(&sc, .mknod, .{ .nodeid = root_nodeid, .unique = 1 }, mknod_args[0 .. @sizeOf(MknodIn) + 5]);
    try std.testing.expectEqual(err_ok, r.err);
    const made = get(EntryOut, sc.out_buf, out_header_bytes);
    try std.testing.expectEqual(@as(u32, 0o140000), made.attr.mode & 0o170000);

    // A second lookup returns the same inode with socket type, which is what
    // the guest kernel needs to connect to the bound path.
    var lookup_args: [8]u8 = @splat(0);
    @memcpy(lookup_args[0..5], "sock\x00");
    r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 2 }, lookup_args[0..5]);
    try std.testing.expectEqual(err_ok, r.err);
    const found = get(EntryOut, sc.out_buf, out_header_bytes);
    try std.testing.expectEqual(made.nodeid, found.nodeid);
    try std.testing.expectEqual(@as(u32, 0o140000), found.attr.mode & 0o170000);

    // READDIR reports the socket type as well.
    r = backend.dispatch(&sc, .opendir, .{ .nodeid = root_nodeid, .unique = 3 }, std.mem.asBytes(&OpenIn{}));
    try std.testing.expectEqual(err_ok, r.err);
    const dir = get(OpenOut, sc.out_buf, out_header_bytes);
    r = backend.dispatch(&sc, .readdir, .{ .nodeid = root_nodeid, .unique = 4 }, std.mem.asBytes(&ReadIn{ .fh = dir.fh, .offset = 0, .size = 1024 }));
    try std.testing.expectEqual(err_ok, r.err);
    try std.testing.expect(std.mem.indexOf(u8, sc.out_buf[out_header_bytes..][0..r.len], "sock") != null);
    _ = backend.dispatch(&sc, .releasedir, .{ .nodeid = root_nodeid }, std.mem.asBytes(&ReleaseIn{ .fh = dir.fh }));

    r = backend.dispatch(&sc, .unlink, .{ .nodeid = root_nodeid, .unique = 5 }, lookup_args[0..5]);
    try std.testing.expectEqual(err_ok, r.err);
    r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 6 }, lookup_args[0..5]);
    try std.testing.expectEqual(err_noent, r.err);
}

test "gather rejects descriptors past the end of guest memory" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var backend = try Backend.init(a, io, .{ .mounts = &.{}, .ro = mem.ro(), .tag = "fs0" });
    defer backend.deinit();
    var sc = try Scratch.init(a);
    defer sc.deinit(a);

    // One page we own, registered as guest RAM so Backend.deinit unmaps it.
    const map = try std.posix.mmap(null, 4096, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    try backend.mem.regions.append(a, .{
        .gpa = 0x1000,
        .user_addr = @intFromPtr(map.ptr),
        .size = map.len,
        .base = map.ptr,
    });

    var v = vhost_user.Vring{
        .num = 4,
        .desc_addr = @intFromPtr(map.ptr),
        .avail_addr = @intFromPtr(map.ptr),
        .used_addr = @intFromPtr(map.ptr),
    };
    const descs: [*]vhost_user.VringDesc = @ptrCast(@alignCast(map.ptr));

    // A descriptor whose whole range fits is accepted.
    descs[0] = .{ .addr = 0x1000 + 4096 - 16, .len = 16, .flags = 0, .next = 0 };
    try std.testing.expect(backend.gather(&sc, &v, 0));

    // The same start with a length that runs past the region is rejected.
    descs[0] = .{ .addr = 0x1000 + 4096 - 16, .len = 64, .flags = 0, .next = 0 };
    try std.testing.expect(!backend.gather(&sc, &v, 0));

    // A next index outside the ring is rejected.
    descs[0] = .{ .addr = 0x1000, .len = 16, .flags = vhost_user.VRING_DESC_F_NEXT, .next = 10 };
    try std.testing.expect(!backend.gather(&sc, &v, 0));
}

test "non-directory parent nodes are rejected with ENOTDIR" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "x" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);

    var mem = stores.Mem.init(a);
    defer mem.deinit();
    var backend = try Backend.init(a, io, .{ .mounts = &.{.{ .dst = "/", .upper_path = path_buf[0..n] }}, .ro = mem.ro(), .tag = "fs0" });
    defer backend.deinit();
    var sc = try Scratch.init(a);
    defer sc.deinit(a);
    sc.out_cap = sc.out_buf.len;

    var name: [8]u8 = @splat(0);
    @memcpy(name[0..5], "file\x00");
    var r = backend.dispatch(&sc, .lookup, .{ .nodeid = root_nodeid, .unique = 1 }, name[0..5]);
    try std.testing.expectEqual(err_ok, r.err);
    const entry = get(EntryOut, sc.out_buf, out_header_bytes);

    // A LOOKUP whose parent is a regular file must fail with ENOTDIR rather
    // than building a path through it.
    @memcpy(name[0..5], "child");
    name[5] = 0;
    r = backend.dispatch(&sc, .lookup, .{ .nodeid = entry.nodeid, .unique = 2 }, name[0..6]);
    try std.testing.expectEqual(err_notdir, r.err);
}
