//! virtiofs is the guest's virtio-fs service: the FUSE protocol carried over a
//! virtio split ring, with a `Client` driver end, a `Server` device end, and
//! the `Service` a filesystem backend implements.
//!
//! Virtio-fs is the FUSE protocol: requests name inodes by `nodeid`, carry file handles, and
//! answer with `fuse_attr`/`fuse_entry_out`. So this module defines that
//! protocol itself, matching `include/uapi/linux/fuse.h` byte for byte, and a
//! `Service` whose methods take the FUSE operation's decoded arguments.
//!
//! Wire layout. Each FUSE request is one split-ring chain: a device-readable
//! buffer holding `fuse_in_header` followed by the operation's arguments, then
//! a device-writable buffer the device fills with `fuse_out_header` followed by
//! the operation's reply. The in-header's `len` is the readable buffer's
//! length; the out-header's `len` is how much of the writable buffer the device
//! wrote. Strings in requests (names, symlink targets) are NUL-terminated, as
//! FUSE defines them; directory entries carry an explicit `namelen`.
//!
//! The transport is `dev.virtio`. Queue 0 is the high-priority queue and queue
//! 1 is the request queue. The queues and the request/response buffers live in
//! memory the device can reach: on the in-guest path both ends share it and the
//! descriptor address is the pointer's value, while an MMIO driver passes the
//! guest physical addresses in.
//!
//! Notifications. The driver publishes to the available ring and either pokes
//! the MMIO transport or, when the device is in the same address space,
//! `futexWake`s the available word. The device `futexWake`s the used word after
//! `pushUsed`; an MMIO device instead raises its interrupt, which the kernel
//! routes to the used word so the same wait returns.

const std = @import("std");
const dev = @import("dnu/dev");
const virtio = dev.virtio;

/// Queue is re-exported so a caller that only needs to build one (a test, the
/// guest driver setup) does not have to depend on `dnu/dev` directly.
pub const Queue = virtio.Queue;

/// device_id is the virtio device id of a virtio-fs device.
pub const device_id: u32 = 26;

/// tag_max is the length of the filesystem tag in the device configuration.
pub const tag_max: usize = 36;

/// request_queue is the index of the (single) request queue. Queue 0 is the
/// high-priority queue, which this implementation configures but does not use.
pub const request_queue: u32 = 1;

/// hiprio_queue is the index of the high-priority queue.
pub const hiprio_queue: u32 = 0;

/// kernel_major and kernel_minor are the FUSE protocol version this module
/// speaks; a peer negotiates the minor down in `FUSE_INIT`.
pub const kernel_major: u32 = 7;
pub const kernel_minor: u32 = 45;

/// root_nodeid is the node id FUSE reserves for the filesystem root.
pub const root_nodeid: u64 = 1;

/// in_header_bytes is `sizeof(struct fuse_in_header)`.
pub const in_header_bytes: usize = 40;
/// out_header_bytes is `sizeof(struct fuse_out_header)`.
pub const out_header_bytes: usize = 16;

/// in_payload_offset and out_payload_offset are where the operation's
/// arguments start, after the header.
pub const in_payload_offset: usize = in_header_bytes;
pub const out_payload_offset: usize = out_header_bytes;

/// max_write is the largest write the server accepts in one request. It bounds
/// the request buffer a caller must provide.
pub const max_write: u32 = 1 << 20;

/// max_readahead is the readahead the server advertises.
pub const max_readahead: u32 = 1 << 16;

/// Layout is the fixed arrangement of a virtio-fs mount region in shared guest
/// memory: the request ring, then the driver's request buffer, then the device's
/// response buffer. The host and the guest agree on it so the host can find the
/// buffers the descriptors name. The region is `total` bytes and must be
/// 16-byte aligned.
pub const Layout = struct {
    /// num is the request ring's size in descriptors.
    pub const num: u16 = 64;
    /// ring_bytes is the ring's size, padded to keep the buffers aligned.
    pub const ring_bytes: usize = std.mem.alignForward(usize, virtio.Queue.size(num), 16);
    /// req_len is the request buffer's length: a write is the header plus the
    /// write header plus `max_write` bytes.
    pub const req_len: usize = max_write + 4096;
    /// resp_len is the response buffer's length.
    pub const resp_len: usize = max_write + 4096;
    /// total is the whole region's length.
    pub const total: usize = ring_bytes + req_len + resp_len;

    pub const req_off: usize = ring_bytes;
    pub const resp_off: usize = ring_bytes + req_len;

    pub fn ring(region: []u8) []u8 {
        return region[0..ring_bytes];
    }
    pub fn req(region: []u8) []u8 {
        return region[req_off..][0..req_len];
    }
    pub fn resp(region: []u8) []u8 {
        return region[resp_off..][0..resp_len];
    }
    /// reqAddr and respAddr are the guest physical addresses of the buffers
    /// when the region starts at `base`.
    pub fn reqAddr(base: u64) u64 {
        return base + req_off;
    }
    pub fn respAddr(base: u64) u64 {
        return base + resp_off;
    }
};

/// Flags is the bit set of `fuse_init_in.flags`/`fuse_init_out.flags`.
pub const Flags = struct {
    pub const async_read: u32 = 1 << 0;
    pub const posix_locks: u32 = 1 << 1;
    pub const atomic_o_trunc: u32 = 1 << 3;
    pub const big_writes: u32 = 1 << 5;
    pub const dont_mask: u32 = 1 << 6;
    pub const auto_inval_data: u32 = 1 << 12;
    pub const do_readdirplus: u32 = 1 << 13;
    pub const readdirplus_auto: u32 = 1 << 14;
    pub const async_dio: u32 = 1 << 15;
    pub const writeback_cache: u32 = 1 << 16;
    pub const parallel_dirops: u32 = 1 << 18;
    pub const max_pages: u32 = 1 << 22;
    pub const cache_symlinks: u32 = 1 << 23;
    pub const no_opendir_support: u32 = 1 << 24;
};

/// supported_flags is the feature set the server offers before negotiation.
pub const supported_flags: u32 = Flags.async_read | Flags.big_writes | Flags.max_pages;

/// Opcode is `enum fuse_opcode`. It is non-exhaustive so a peer's opcode this
/// build does not name arrives as a value and is rejected rather than trapping.
pub const Opcode = enum(u32) {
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
    setxattr = 21,
    getxattr = 22,
    listxattr = 23,
    removexattr = 24,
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
    fallocate = 43,
    readdirplus = 44,
    rename2 = 45,
    lseek = 46,
    copy_file_range = 47,
    syncfs = 50,
    statx = 52,
    _,
};

/// Errno holds the `fuse_out_header.error` codes: `ok` is success, and every
/// other value is the negative Linux errno.
pub const Errno = struct {
    pub const ok: i32 = 0;
    pub const perm: i32 = -1;
    pub const noent: i32 = -2;
    pub const io: i32 = -5;
    pub const badf: i32 = -9;
    pub const nomem: i32 = -12;
    pub const acces: i32 = -13;
    pub const exist: i32 = -17;
    pub const notdir: i32 = -20;
    pub const isdir: i32 = -21;
    pub const inval: i32 = -22;
    pub const nospc: i32 = -28;
    pub const rofs: i32 = -30;
    pub const nametoolong: i32 = -36;
    pub const nosys: i32 = -38;
    pub const notempty: i32 = -39;
    pub const opnotsupp: i32 = -95;
};

/// Attr is `struct fuse_attr`.
pub const Attr = extern struct {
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

/// Kstatfs is `struct fuse_kstatfs`.
pub const Kstatfs = extern struct {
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

/// InHeader is `struct fuse_in_header`.
pub const InHeader = extern struct {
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

/// OutHeader is `struct fuse_out_header`.
pub const OutHeader = extern struct {
    len: u32 = 0,
    err: i32 = 0,
    unique: u64 = 0,
};

pub const EntryOut = extern struct {
    nodeid: u64 = 0,
    generation: u64 = 0,
    entry_valid: u64 = 0,
    attr_valid: u64 = 0,
    entry_valid_nsec: u32 = 0,
    attr_valid_nsec: u32 = 0,
    attr: Attr = .{},
};

pub const AttrOut = extern struct {
    attr_valid: u64 = 0,
    attr_valid_nsec: u32 = 0,
    dummy: u32 = 0,
    attr: Attr = .{},
};

pub const ForgetIn = extern struct {
    nlookup: u64 = 0,
};

pub const ForgetOne = extern struct {
    nodeid: u64 = 0,
    nlookup: u64 = 0,
};

pub const BatchForgetIn = extern struct {
    count: u32 = 0,
    dummy: u32 = 0,
};

pub const GetattrIn = extern struct {
    getattr_flags: u32 = 0,
    dummy: u32 = 0,
    fh: u64 = 0,
};

pub const MknodIn = extern struct {
    mode: u32 = 0,
    rdev: u32 = 0,
    umask: u32 = 0,
    padding: u32 = 0,
};

pub const MkdirIn = extern struct {
    mode: u32 = 0,
    umask: u32 = 0,
};

pub const RenameIn = extern struct {
    newdir: u64 = 0,
};

pub const Rename2In = extern struct {
    newdir: u64 = 0,
    flags: u32 = 0,
    padding: u32 = 0,
};

pub const LinkIn = extern struct {
    oldnodeid: u64 = 0,
};

pub const SetattrIn = extern struct {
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

pub const OpenIn = extern struct {
    flags: u32 = 0,
    open_flags: u32 = 0,
};

pub const CreateIn = extern struct {
    flags: u32 = 0,
    mode: u32 = 0,
    umask: u32 = 0,
    open_flags: u32 = 0,
};

pub const OpenOut = extern struct {
    fh: u64 = 0,
    open_flags: u32 = 0,
    backing_id: i32 = 0,
};

pub const ReleaseIn = extern struct {
    fh: u64 = 0,
    flags: u32 = 0,
    release_flags: u32 = 0,
    lock_owner: u64 = 0,
};

pub const FlushIn = extern struct {
    fh: u64 = 0,
    unused: u32 = 0,
    padding: u32 = 0,
    lock_owner: u64 = 0,
};

pub const ReadIn = extern struct {
    fh: u64 = 0,
    offset: u64 = 0,
    size: u32 = 0,
    read_flags: u32 = 0,
    lock_owner: u64 = 0,
    flags: u32 = 0,
    padding: u32 = 0,
};

pub const WriteIn = extern struct {
    fh: u64 = 0,
    offset: u64 = 0,
    size: u32 = 0,
    write_flags: u32 = 0,
    lock_owner: u64 = 0,
    flags: u32 = 0,
    padding: u32 = 0,
};

pub const WriteOut = extern struct {
    size: u32 = 0,
    padding: u32 = 0,
};

pub const StatfsOut = extern struct {
    st: Kstatfs = .{},
};

pub const FsyncIn = extern struct {
    fh: u64 = 0,
    fsync_flags: u32 = 0,
    padding: u32 = 0,
};

pub const AccessIn = extern struct {
    mask: u32 = 0,
    padding: u32 = 0,
};

pub const InitIn = extern struct {
    major: u32 = 0,
    minor: u32 = 0,
    max_readahead: u32 = 0,
    flags: u32 = 0,
    flags2: u32 = 0,
    unused: [11]u32 = @splat(0),
};

pub const InitOut = extern struct {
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

pub const InterruptIn = extern struct {
    unique: u64 = 0,
};

pub const LseekIn = extern struct {
    fh: u64 = 0,
    offset: u64 = 0,
    whence: u32 = 0,
    padding: u32 = 0,
};

pub const LseekOut = extern struct {
    offset: u64 = 0,
};

pub const FallocateIn = extern struct {
    fh: u64 = 0,
    offset: u64 = 0,
    length: u64 = 0,
    mode: u32 = 0,
    padding: u32 = 0,
};

pub const CopyFileRangeIn = extern struct {
    fh_in: u64 = 0,
    off_in: u64 = 0,
    nodeid_out: u64 = 0,
    fh_out: u64 = 0,
    off_out: u64 = 0,
    len: u64 = 0,
    flags: u64 = 0,
};

pub const CopyFileRangeOut = extern struct {
    bytes_copied: u64 = 0,
};

/// CreateOut is a `FUSE_CREATE` reply: an entry then an open.
pub const CreateOut = extern struct {
    entry: EntryOut = .{},
    open: OpenOut = .{},
};

/// Dirent is `struct fuse_dirent` without its flexible `name`.
pub const Dirent = extern struct {
    ino: u64 = 0,
    off: u64 = 0,
    namelen: u32 = 0,
    type: u32 = 0,
};

/// dirent_name_offset is `offsetof(struct fuse_dirent, name)`.
pub const dirent_name_offset: usize = 24;

/// direntplus_name_offset is `offsetof(struct fuse_direntplus, dirent.name)`:
/// `fuse_entry_out` then `fuse_dirent`, then the name.
pub const direntplus_name_offset: usize = @sizeOf(EntryOut) + dirent_name_offset;

/// Fatr is the bit set of `fuse_setattr_in.valid`.
pub const Fatr = struct {
    pub const mode: u32 = 1 << 0;
    pub const uid: u32 = 1 << 1;
    pub const gid: u32 = 1 << 2;
    pub const size: u32 = 1 << 3;
    pub const atime: u32 = 1 << 4;
    pub const mtime: u32 = 1 << 5;
    pub const fh: u32 = 1 << 6;
    pub const atime_now: u32 = 1 << 7;
    pub const mtime_now: u32 = 1 << 8;
    pub const lockowner: u32 = 1 << 9;
    pub const ctime: u32 = 1 << 10;
};

// ---- byte helpers ---------------------------------------------------------

/// get copies a `T` out of `buf` at `off`. It never reads past `buf` and does
/// not require `buf` to be aligned.
pub fn get(comptime T: type, buf: []const u8, off: usize) T {
    var v: T = undefined;
    @memcpy(std.mem.asBytes(&v), buf[off..][0..@sizeOf(T)]);
    return v;
}

/// put copies `v` into `buf` at `off`.
pub fn put(comptime T: type, buf: []u8, off: usize, v: T) void {
    @memcpy(buf[off..][0..@sizeOf(T)], std.mem.asBytes(&v));
}

/// cstr returns the NUL-terminated string at `buf[off..]`, or null when there
/// is no NUL.
pub fn cstr(buf: []const u8, off: usize) ?[]const u8 {
    if (off > buf.len) return null;
    const rest = buf[off..];
    const end = std.mem.indexOfScalar(u8, rest, 0) orelse return null;
    return rest[0..end];
}

// ---- Service --------------------------------------------------------------

/// Service is a virtio-fs filesystem: the FUSE operations a `Server` calls on
/// behalf of the device. Every method returns a `fuse_out_header.error` code
/// (`Errno.ok` or a negative errno) and writes its reply to the out pointer.
/// The operations this first cut does not name (xattrs, locks, ioctls, statx,
/// ...) have no method, so the `Server` answers them with `Errno.nosys`.
pub const Service = struct {
    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        destroy: *const fn (ctx: ?*anyopaque) i32,
        lookup: *const fn (ctx: ?*anyopaque, parent: u64, name: []const u8, out: *EntryOut) i32,
        forget: *const fn (ctx: ?*anyopaque, nodeid: u64, nlookup: u64) void,
        getattr: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const GetattrIn, out: *AttrOut) i32,
        setattr: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const SetattrIn, out: *AttrOut) i32,
        readlink: *const fn (ctx: ?*anyopaque, nodeid: u64, out: []u8) i32,
        symlink: *const fn (ctx: ?*anyopaque, parent: u64, name: []const u8, target: []const u8, out: *EntryOut) i32,
        mknod: *const fn (ctx: ?*anyopaque, parent: u64, in: *const MknodIn, name: []const u8, out: *EntryOut) i32,
        mkdir: *const fn (ctx: ?*anyopaque, parent: u64, in: *const MkdirIn, name: []const u8, out: *EntryOut) i32,
        unlink: *const fn (ctx: ?*anyopaque, parent: u64, name: []const u8) i32,
        rmdir: *const fn (ctx: ?*anyopaque, parent: u64, name: []const u8) i32,
        rename: *const fn (ctx: ?*anyopaque, parent: u64, name: []const u8, newparent: u64, newname: []const u8, flags: u32) i32,
        link: *const fn (ctx: ?*anyopaque, nodeid: u64, newparent: u64, name: []const u8, out: *EntryOut) i32,
        open: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const OpenIn, out: *OpenOut) i32,
        opendir: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const OpenIn, out: *OpenOut) i32,
        read: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const ReadIn, out: []u8) i32,
        write: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const WriteIn, data: []const u8, out: *WriteOut) i32,
        readdir: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const ReadIn, out: []u8) i32,
        release: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const ReleaseIn) i32,
        releasedir: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const ReleaseIn) i32,
        flush: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const FlushIn) i32,
        fsync: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const FsyncIn) i32,
        statfs: *const fn (ctx: ?*anyopaque, nodeid: u64, out: *StatfsOut) i32,
        access: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const AccessIn) i32,
        create: *const fn (ctx: ?*anyopaque, parent: u64, in: *const CreateIn, name: []const u8, out: *CreateOut) i32,
        lseek: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const LseekIn, out: *LseekOut) i32,
        fallocate: *const fn (ctx: ?*anyopaque, nodeid: u64, in: *const FallocateIn) i32,
    };

    pub fn init(ctx: ?*anyopaque, vtable: *const VTable) Service {
        return .{ .ctx = ctx, .vtable = vtable };
    }
};

// ---- Server ---------------------------------------------------------------

/// Server is the device end: it attaches a `virtio.Device` to the request
/// queue, drains the driver's published chains, parses each FUSE request, calls
/// the `Service`, and returns the reply used.
pub const Server = struct {
    device: virtio.Device,
    service: Service,
    max_write: u32 = max_write,
    /// ram, when set, is the host's view of the guest's physical memory and
    /// ram_phys is the guest physical base it starts at. Descriptor addresses
    /// are then guest physical, so `slice` translates them; the in-process
    /// path leaves `ram` null and the addresses are plain pointers.
    ram: ?[*]u8 = null,
    ram_phys: u64 = 0,

    /// init attaches to the ring in `ring_mem`, which must hold `num`
    /// descriptors and already be initialized by a `Client` or `Queue`. The
    /// descriptor addresses are plain pointers (the two ends share memory).
    pub fn init(service: Service, ring_mem: []u8, num: u16) !Server {
        return .{
            .device = try virtio.Device.attach(ring_mem, num, 0),
            .service = service,
        };
    }

    /// initInRam is `init` for a device that reaches the guest through copied
    /// or mapped physical memory: descriptor addresses are guest physical and
    /// translate through `ram` (whose base is `ram_phys`).
    pub fn initInRam(service: Service, ring_mem: []u8, num: u16, ram: []u8, ram_phys: u64) !Server {
        return .{
            .device = try virtio.Device.attach(ring_mem, num, 0),
            .service = service,
            .ram = ram.ptr,
            .ram_phys = ram_phys,
        };
    }

    /// serve blocks until the transport is torn down, handling every request.
    pub fn serve(self: *Server, io: std.Io) !void {
        while (true) {
            const expect = @atomicLoad(u32, self.device.availWord(), .acquire);
            if (self.tryServeOne(io)) continue;
            try io.futexWait(u32, self.device.availWord(), expect);
        }
    }

    /// tryServeOne handles at most one published chain and reports whether it
    /// did. It wakes the used word so a parked driver returns.
    pub fn tryServeOne(self: *Server, io: std.Io) bool {
        const head = self.device.popAvail() orelse return false;
        self.handle(head);
        io.futexWake(u32, self.device.usedWord(), std.math.maxInt(u32));
        return true;
    }

    /// slice views the device-visible `addr`/`len` as a slice, translating a
    /// guest physical address when the device reaches the guest through `ram`.
    fn slice(self: *Server, addr: u64, len: u32) []u8 {
        if (self.ram) |mem| {
            const off: usize = @intCast(addr - self.ram_phys);
            return mem[off..][0..len];
        }
        return (@as([*]u8, @ptrFromInt(@as(usize, @intCast(addr)))))[0..len];
    }

    fn handle(self: *Server, head: u16) void {
        const req_desc = self.device.descAt(head);
        const req = self.slice(req_desc.addr, req_desc.len);
        if (req.len < in_header_bytes) {
            self.device.pushUsed(head, 0);
            return;
        }
        const in = get(InHeader, req, 0);
        const op: Opcode = @fromBackingInt(@intCast(in.opcode));
        // A request's body must at least hold the header it declares. A
        // shorter (malformed or stale-ring) request has no arguments to
        // parse; consume it with an empty used element instead of slicing
        // past the body.
        const body_len = @min(@as(usize, in.len), req.len);
        if (body_len < in_payload_offset) {
            self.device.pushUsed(head, 0);
            return;
        }
        const body = req[0..body_len];
        const args = body[in_payload_offset..];

        // FORGET and BATCH_FORGET have no reply: consume the chain with an
        // empty used element.
        switch (op) {
            .forget => {
                if (args.len >= @sizeOf(ForgetIn)) {
                    const f = get(ForgetIn, args, 0);
                    self.service.vtable.forget(self.service.ctx, in.nodeid, f.nlookup);
                }
                self.device.pushUsed(head, 0);
                return;
            },
            .batch_forget => {
                self.batchForget(args);
                self.device.pushUsed(head, 0);
                return;
            },
            .interrupt => {
                self.replyError(head, in.unique, Errno.ok);
                return;
            },
            else => {},
        }

        const resp_desc = self.device.descAt(req_desc.next);
        const resp = self.slice(resp_desc.addr, resp_desc.len);
        if (resp.len < out_header_bytes) {
            self.device.pushUsed(head, 0);
            return;
        }
        const out = resp[out_payload_offset..];
        const code = self.dispatch(op, in, args, out);
        if (code < 0) {
            self.replyError(head, in.unique, code);
            return;
        }
        const payload_len: usize = @intCast(code);
        const header = OutHeader{ .len = @intCast(out_payload_offset + payload_len), .err = 0, .unique = in.unique };
        put(OutHeader, resp, 0, header);
        self.device.pushUsed(head, header.len);
    }

    fn batchForget(self: *Server, args: []const u8) void {
        if (args.len < @sizeOf(BatchForgetIn)) return;
        const bf = get(BatchForgetIn, args, 0);
        var off: usize = @sizeOf(BatchForgetIn);
        var i: u32 = 0;
        while (i < bf.count and off + @sizeOf(ForgetOne) <= args.len) : (i += 1) {
            const one = get(ForgetOne, args, off);
            self.service.vtable.forget(self.service.ctx, one.nodeid, one.nlookup);
            off += @sizeOf(ForgetOne);
        }
    }

    /// dispatch calls the `Service`. It returns the reply payload length
    /// written into `out`, or a negative errno.
    fn dispatch(self: *Server, op: Opcode, in: InHeader, args: []const u8, out: []u8) i32 {
        const s = self.service;
        switch (op) {
            .init => {
                if (args.len < @sizeOf(InitIn)) return Errno.inval;
                const reply = self.initReply(get(InitIn, args, 0));
                put(InitOut, out, 0, reply);
                return @sizeOf(InitOut);
            },
            .destroy => return s.vtable.destroy(s.ctx),
            .lookup => {
                const name = cstr(args, 0) orelse return Errno.inval;
                var e: EntryOut = .{};
                const r = s.vtable.lookup(s.ctx, in.nodeid, name, &e);
                if (r < 0) return r;
                put(EntryOut, out, 0, e);
                return @sizeOf(EntryOut);
            },
            .getattr => {
                if (args.len < @sizeOf(GetattrIn)) return Errno.inval;
                const gi = get(GetattrIn, args, 0);
                var a: AttrOut = .{};
                const r = s.vtable.getattr(s.ctx, in.nodeid, &gi, &a);
                if (r < 0) return r;
                put(AttrOut, out, 0, a);
                return @sizeOf(AttrOut);
            },
            .setattr => {
                if (args.len < @sizeOf(SetattrIn)) return Errno.inval;
                const si = get(SetattrIn, args, 0);
                var a: AttrOut = .{};
                const r = s.vtable.setattr(s.ctx, in.nodeid, &si, &a);
                if (r < 0) return r;
                put(AttrOut, out, 0, a);
                return @sizeOf(AttrOut);
            },
            .readlink => return s.vtable.readlink(s.ctx, in.nodeid, out),
            .symlink => {
                const name = cstr(args, 0) orelse return Errno.inval;
                const target = cstr(args, name.len + 1) orelse return Errno.inval;
                var e: EntryOut = .{};
                const r = s.vtable.symlink(s.ctx, in.nodeid, name, target, &e);
                if (r < 0) return r;
                put(EntryOut, out, 0, e);
                return @sizeOf(EntryOut);
            },
            .mknod => {
                if (args.len < @sizeOf(MknodIn)) return Errno.inval;
                const mi = get(MknodIn, args, 0);
                const name = cstr(args, @sizeOf(MknodIn)) orelse return Errno.inval;
                var e: EntryOut = .{};
                const r = s.vtable.mknod(s.ctx, in.nodeid, &mi, name, &e);
                if (r < 0) return r;
                put(EntryOut, out, 0, e);
                return @sizeOf(EntryOut);
            },
            .mkdir => {
                if (args.len < @sizeOf(MkdirIn)) return Errno.inval;
                const mi = get(MkdirIn, args, 0);
                const name = cstr(args, @sizeOf(MkdirIn)) orelse return Errno.inval;
                var e: EntryOut = .{};
                const r = s.vtable.mkdir(s.ctx, in.nodeid, &mi, name, &e);
                if (r < 0) return r;
                put(EntryOut, out, 0, e);
                return @sizeOf(EntryOut);
            },
            .unlink => {
                const name = cstr(args, 0) orelse return Errno.inval;
                return s.vtable.unlink(s.ctx, in.nodeid, name);
            },
            .rmdir => {
                const name = cstr(args, 0) orelse return Errno.inval;
                return s.vtable.rmdir(s.ctx, in.nodeid, name);
            },
            .rename, .rename2 => {
                const base: usize = if (op == .rename2) blk: {
                    if (args.len < @sizeOf(Rename2In)) return Errno.inval;
                    break :blk @sizeOf(Rename2In);
                } else blk: {
                    if (args.len < @sizeOf(RenameIn)) return Errno.inval;
                    break :blk @sizeOf(RenameIn);
                };
                const newdir = if (op == .rename2) get(Rename2In, args, 0).newdir else get(RenameIn, args, 0).newdir;
                const flags: u32 = if (op == .rename2) get(Rename2In, args, 0).flags else 0;
                const name = cstr(args, base) orelse return Errno.inval;
                const newname = cstr(args, base + name.len + 1) orelse return Errno.inval;
                return s.vtable.rename(s.ctx, in.nodeid, name, newdir, newname, flags);
            },
            .link => {
                if (args.len < @sizeOf(LinkIn)) return Errno.inval;
                const li = get(LinkIn, args, 0);
                const name = cstr(args, @sizeOf(LinkIn)) orelse return Errno.inval;
                var e: EntryOut = .{};
                const r = s.vtable.link(s.ctx, li.oldnodeid, in.nodeid, name, &e);
                if (r < 0) return r;
                put(EntryOut, out, 0, e);
                return @sizeOf(EntryOut);
            },
            .open => {
                if (args.len < @sizeOf(OpenIn)) return Errno.inval;
                const oi = get(OpenIn, args, 0);
                var o: OpenOut = .{};
                const r = s.vtable.open(s.ctx, in.nodeid, &oi, &o);
                if (r < 0) return r;
                put(OpenOut, out, 0, o);
                return @sizeOf(OpenOut);
            },
            .opendir => {
                if (args.len < @sizeOf(OpenIn)) return Errno.inval;
                const oi = get(OpenIn, args, 0);
                var o: OpenOut = .{};
                const r = s.vtable.opendir(s.ctx, in.nodeid, &oi, &o);
                if (r < 0) return r;
                put(OpenOut, out, 0, o);
                return @sizeOf(OpenOut);
            },
            .read => {
                if (args.len < @sizeOf(ReadIn)) return Errno.inval;
                const ri = get(ReadIn, args, 0);
                const cap = @min(out.len, ri.size);
                return s.vtable.read(s.ctx, in.nodeid, &ri, out[0..cap]);
            },
            .write => {
                if (args.len < @sizeOf(WriteIn)) return Errno.inval;
                const wi = get(WriteIn, args, 0);
                const data = args[@sizeOf(WriteIn)..];
                const n = @min(data.len, wi.size);
                var wo: WriteOut = .{};
                const r = s.vtable.write(s.ctx, in.nodeid, &wi, data[0..n], &wo);
                if (r < 0) return r;
                put(WriteOut, out, 0, wo);
                return @sizeOf(WriteOut);
            },
            .readdir => {
                if (args.len < @sizeOf(ReadIn)) return Errno.inval;
                const ri = get(ReadIn, args, 0);
                const cap = @min(out.len, ri.size);
                return s.vtable.readdir(s.ctx, in.nodeid, &ri, out[0..cap]);
            },
            .release => {
                if (args.len < @sizeOf(ReleaseIn)) return Errno.inval;
                return s.vtable.release(s.ctx, in.nodeid, &get(ReleaseIn, args, 0));
            },
            .releasedir => {
                if (args.len < @sizeOf(ReleaseIn)) return Errno.inval;
                return s.vtable.releasedir(s.ctx, in.nodeid, &get(ReleaseIn, args, 0));
            },
            .flush => {
                if (args.len < @sizeOf(FlushIn)) return Errno.inval;
                return s.vtable.flush(s.ctx, in.nodeid, &get(FlushIn, args, 0));
            },
            .fsync, .fsyncdir => {
                if (args.len < @sizeOf(FsyncIn)) return Errno.inval;
                return s.vtable.fsync(s.ctx, in.nodeid, &get(FsyncIn, args, 0));
            },
            .statfs => {
                var so: StatfsOut = .{};
                const r = s.vtable.statfs(s.ctx, in.nodeid, &so);
                if (r < 0) return r;
                put(StatfsOut, out, 0, so);
                return @sizeOf(StatfsOut);
            },
            .access => {
                if (args.len < @sizeOf(AccessIn)) return Errno.inval;
                return s.vtable.access(s.ctx, in.nodeid, &get(AccessIn, args, 0));
            },
            .create => {
                if (args.len < @sizeOf(CreateIn)) return Errno.inval;
                const ci = get(CreateIn, args, 0);
                const name = cstr(args, @sizeOf(CreateIn)) orelse return Errno.inval;
                var co: CreateOut = .{};
                const r = s.vtable.create(s.ctx, in.nodeid, &ci, name, &co);
                if (r < 0) return r;
                put(CreateOut, out, 0, co);
                return @sizeOf(CreateOut);
            },
            .lseek => {
                if (args.len < @sizeOf(LseekIn)) return Errno.inval;
                var lo: LseekOut = .{};
                const r = s.vtable.lseek(s.ctx, in.nodeid, &get(LseekIn, args, 0), &lo);
                if (r < 0) return r;
                put(LseekOut, out, 0, lo);
                return @sizeOf(LseekOut);
            },
            .fallocate => {
                if (args.len < @sizeOf(FallocateIn)) return Errno.inval;
                return s.vtable.fallocate(s.ctx, in.nodeid, &get(FallocateIn, args, 0));
            },
            else => return Errno.nosys,
        }
    }

    fn initReply(self: *Server, in: InitIn) InitOut {
        return .{
            .major = kernel_major,
            .minor = @min(in.minor, kernel_minor),
            .max_readahead = @min(in.max_readahead, max_readahead),
            .flags = in.flags & supported_flags,
            .max_background = 12,
            .congestion_threshold = 9,
            .max_write = self.max_write,
            .time_gran = 1,
            .max_pages = 256,
        };
    }

    fn replyError(self: *Server, head: u16, unique: u64, code: i32) void {
        const req_desc = self.device.descAt(head);
        const resp_desc = self.device.descAt(req_desc.next);
        const resp = self.slice(resp_desc.addr, resp_desc.len);
        var len: u32 = 0;
        if (resp.len >= out_header_bytes) {
            const header = OutHeader{ .len = out_header_bytes, .err = code, .unique = unique };
            put(OutHeader, resp, 0, header);
            len = out_header_bytes;
        }
        self.device.pushUsed(head, len);
    }
};

// ---- Client ---------------------------------------------------------------

/// Error is what a client call reports beyond the transport's own errors.
pub const Error = error{
    /// The request queue has no free descriptors.
    QueueFull,
    /// A reply was malformed.
    BadReply,
    /// The server returned a negative errno.
    FuseError,
    /// The negotiated FUSE major version is not this one.
    BadVersion,
};

/// Client is the driver end: it fills the request buffer with a FUSE request,
/// publishes the chain, and returns the reply. It can be built over a bare
/// `virtio.Queue` (when the device is in the same address space and shares the
/// ring) or over `virtio.Mmio` (when the device is behind the transport).
pub const Client = struct {
    queue: virtio.Queue,
    mmio: ?*volatile virtio.Mmio = null,
    /// req is the device-readable request buffer; resp is the device-writable
    /// reply buffer. Their device-visible addresses are req_addr and resp_addr.
    req: []u8,
    resp: []u8,
    req_addr: u64,
    resp_addr: u64,
    event_idx: bool = false,
    /// same_process is true when the device shares the address space and wakes
    /// the driver through `usedWord`. When false (the device is another
    /// process, e.g. the host), `wait` polls instead of parking on a futex the
    /// device cannot reach.
    same_process: bool = true,
    unique: u64 = 1,
    /// reply is the last completed reply, header included.
    reply: []const u8 = &.{},
    /// last_err is the `fuse_out_header.error` of the last completed reply
    /// (0 on success, negative errno otherwise).
    last_err: i32 = 0,
    init_done: bool = false,
    negotiated: InitOut = .{},
    mutex: std.Io.Mutex = .init,

    /// init wraps an already-initialized queue and caller-owned buffers. The
    /// two buffers must not overlap.
    pub fn init(queue: virtio.Queue, req: []u8, resp: []u8, req_addr: u64, resp_addr: u64) Client {
        return .{ .queue = queue, .req = req, .resp = resp, .req_addr = req_addr, .resp_addr = resp_addr };
    }

    /// initAt is `init` plus the MMIO transport: it negotiates features,
    /// configures the request queue, and binds the client to it. `ring_mem`
    /// must be `virtio.Queue.size(num)` bytes and 16-byte aligned; `ring_addr`
    /// is its device-visible address. `req_addr` and `resp_addr` are the
    /// device-visible addresses of the two buffers.
    pub fn initAt(
        mmio: *volatile virtio.Mmio,
        ring_mem: []u8,
        num: u16,
        ring_addr: u64,
        req: []u8,
        resp: []u8,
        req_addr: u64,
        resp_addr: u64,
        event_idx: bool,
    ) !Client {
        const features = mmio.readDeviceFeatures();
        const want = features & (virtio.Feature.version_1 | virtio.Feature.ring_event_idx);
        if (want & virtio.Feature.version_1 == 0) return error.NotModern;

        mmio.writeStatus(0);
        mmio.writeStatus(virtio.Status.acknowledge);
        mmio.writeStatus(virtio.Status.acknowledge | virtio.Status.driver);
        mmio.writeDriverFeatures(want);
        mmio.writeStatus(virtio.Status.acknowledge | virtio.Status.driver | virtio.Status.features_ok);

        const queue = try virtio.Queue.init(ring_mem, num);
        try mmio.configure(request_queue, num, virtio.Queue.addrs(num, ring_addr));
        mmio.writeStatus(virtio.Status.acknowledge | virtio.Status.driver | virtio.Status.features_ok | virtio.Status.driver_ok);

        return .{
            .queue = queue,
            .mmio = mmio,
            .req = req,
            .resp = resp,
            .req_addr = req_addr,
            .resp_addr = resp_addr,
            .event_idx = event_idx and (want & virtio.Feature.ring_event_idx != 0),
        };
    }

    /// start performs the FUSE_INIT handshake and stores the negotiated reply.
    pub fn start(self: *Client, io: std.Io) !void {
        if (self.init_done) return;
        const ii = InitIn{
            .major = kernel_major,
            .minor = kernel_minor,
            .max_readahead = max_readahead,
            .flags = supported_flags,
        };
        const payload = try self.call(io, .init, root_nodeid, std.mem.asBytes(&ii));
        const reply = get(InitOut, payload, 0);
        if (reply.major != kernel_major) return error.BadVersion;
        self.negotiated = reply;
        self.init_done = true;
    }

    /// fill writes the in-header and `body` into `self.req` and returns the
    /// total request length.
    fn fill(self: *Client, opcode: Opcode, nodeid: u64, body: []const u8) usize {
        self.unique +%= 1;
        if (self.unique == 0) self.unique = 1;
        const hdr = InHeader{
            .len = @intCast(in_header_bytes + body.len),
            .opcode = @backingInt(opcode),
            .unique = self.unique,
            .nodeid = nodeid,
        };
        put(InHeader, self.req, 0, hdr);
        @memcpy(self.req[in_payload_offset..][0..body.len], body);
        self.last_err = 0;
        return in_header_bytes + body.len;
    }

    /// send fills and publishes one request of `body` bytes, without waiting.
    pub fn send(self: *Client, io: std.Io, opcode: Opcode, nodeid: u64, body: []const u8) !void {
        const req_len = self.fill(opcode, nodeid, body);
        return self.sendRaw(io, req_len);
    }

    /// sendRaw publishes the request already written into `self.req`.
    pub fn sendRaw(self: *Client, io: std.Io, req_len: usize) !void {
        const bufs = [_]virtio.Buf{
            .{ .addr = self.req_addr, .len = @intCast(req_len) },
            .{ .addr = self.resp_addr, .len = @intCast(self.resp.len), .device_writes = true },
        };
        const old = self.queue.availIdx();
        const head = self.queue.add(&bufs) orelse return error.QueueFull;
        self.queue.publish(head);
        if (self.queue.needKick(old, self.event_idx)) {
            if (self.mmio) |mmio| {
                mmio.notifyQueue(request_queue);
            } else {
                io.futexWake(u32, self.queue.availWord(), std.math.maxInt(u32));
            }
        }
    }

    /// poll takes a completed request if one is ready, storing the reply and
    /// returning it (header included), or null.
    pub fn poll(self: *Client) ?[]const u8 {
        const elem = self.queue.pop() orelse return null;
        self.queue.reclaim(@intCast(elem.id));
        self.reply = self.resp[0..elem.len];
        self.last_err = if (self.reply.len >= out_header_bytes) get(OutHeader, self.reply, 0).err else 0;
        return self.reply;
    }

    /// decode checks a reply's out-header and returns its payload.
    pub fn decode(reply: []const u8) ![]const u8 {
        if (reply.len < out_header_bytes) return error.BadReply;
        const hdr = get(OutHeader, reply, 0);
        if (hdr.err != 0) return error.FuseError;
        const end = @min(@as(usize, hdr.len), reply.len);
        if (end < out_header_bytes) return error.BadReply;
        return reply[out_payload_offset..end];
    }

    /// wait blocks on the used word until a reply arrives and returns its
    /// payload. When the device is in another process it polls instead, since
    /// the device cannot reach the driver's futex.
    fn wait(self: *Client, io: std.Io) ![]const u8 {
        while (true) {
            if (self.same_process) {
                const expect = @atomicLoad(u32, self.queue.usedWord(), .acquire);
                if (self.poll()) |reply| return decode(reply);
                io.futexWait(u32, self.queue.usedWord(), expect) catch {};
            } else {
                if (self.poll()) |reply| return decode(reply);
                std.atomic.spinLoopHint();
            }
        }
    }

    /// call sends one request and blocks for its reply, returning the payload.
    pub fn call(self: *Client, io: std.Io, opcode: Opcode, nodeid: u64, body: []const u8) ![]const u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.send(io, opcode, nodeid, body);
        return self.wait(io);
    }

    // ---- typed operations -------------------------------------------------

    pub fn lookup(self: *Client, io: std.Io, parent: u64, name: []const u8) !EntryOut {
        var buf: [512]u8 = undefined;
        if (name.len + 1 > buf.len) return error.NameTooLong;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        const payload = try self.call(io, .lookup, parent, buf[0 .. name.len + 1]);
        return get(EntryOut, payload, 0);
    }

    pub fn getattr(self: *Client, io: std.Io, nodeid: u64) !AttrOut {
        const gi = GetattrIn{};
        const payload = try self.call(io, .getattr, nodeid, std.mem.asBytes(&gi));
        return get(AttrOut, payload, 0);
    }

    pub fn setattr(self: *Client, io: std.Io, nodeid: u64, in: SetattrIn) !AttrOut {
        const payload = try self.call(io, .setattr, nodeid, std.mem.asBytes(&in));
        return get(AttrOut, payload, 0);
    }

    pub fn open(self: *Client, io: std.Io, nodeid: u64, flags: u32) !OpenOut {
        const oi = OpenIn{ .flags = flags };
        const payload = try self.call(io, .open, nodeid, std.mem.asBytes(&oi));
        return get(OpenOut, payload, 0);
    }

    pub fn opendir(self: *Client, io: std.Io, nodeid: u64) !OpenOut {
        const oi = OpenIn{};
        const payload = try self.call(io, .opendir, nodeid, std.mem.asBytes(&oi));
        return get(OpenOut, payload, 0);
    }

    pub fn release(self: *Client, io: std.Io, nodeid: u64, fh: u64) !void {
        const ri = ReleaseIn{ .fh = fh };
        _ = try self.call(io, .release, nodeid, std.mem.asBytes(&ri));
    }

    pub fn releasedir(self: *Client, io: std.Io, nodeid: u64, fh: u64) !void {
        const ri = ReleaseIn{ .fh = fh };
        _ = try self.call(io, .releasedir, nodeid, std.mem.asBytes(&ri));
    }

    /// read reads up to `size` bytes at `offset` and returns the payload.
    pub fn read(self: *Client, io: std.Io, nodeid: u64, fh: u64, offset: u64, size: u32) ![]const u8 {
        const ri = ReadIn{ .fh = fh, .offset = offset, .size = size };
        return self.call(io, .read, nodeid, std.mem.asBytes(&ri));
    }

    /// write writes `data` at `offset` and returns how many bytes the server
    /// accepted. The request is the write header followed by the data.
    pub fn write(self: *Client, io: std.Io, nodeid: u64, fh: u64, offset: u64, data: []const u8) !u32 {
        if (data.len > max_write) return error.WriteTooLarge;
        if (in_payload_offset + @sizeOf(WriteIn) + data.len > self.req.len) return error.WriteTooLarge;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.unique +%= 1;
        if (self.unique == 0) self.unique = 1;
        const wi = WriteIn{ .fh = fh, .offset = offset, .size = @intCast(data.len) };
        const hdr = InHeader{
            .len = @intCast(in_payload_offset + @sizeOf(WriteIn) + data.len),
            .opcode = @backingInt(Opcode.write),
            .unique = self.unique,
            .nodeid = nodeid,
        };
        put(InHeader, self.req, 0, hdr);
        put(WriteIn, self.req, in_payload_offset, wi);
        @memcpy(self.req[in_payload_offset + @sizeOf(WriteIn) ..][0..data.len], data);
        try self.sendRaw(io, in_payload_offset + @sizeOf(WriteIn) + data.len);
        const payload = try self.wait(io);
        return get(WriteOut, payload, 0).size;
    }

    /// readdir reads directory entries at `offset` and returns the raw bytes.
    pub fn readdir(self: *Client, io: std.Io, nodeid: u64, fh: u64, offset: u64, size: u32) ![]const u8 {
        const ri = ReadIn{ .fh = fh, .offset = offset, .size = size };
        return self.call(io, .readdir, nodeid, std.mem.asBytes(&ri));
    }

    pub fn mkdir(self: *Client, io: std.Io, parent: u64, name: []const u8, mode: u32) !EntryOut {
        var buf: [512]u8 = undefined;
        if (@sizeOf(MkdirIn) + name.len + 1 > buf.len) return error.NameTooLong;
        put(MkdirIn, &buf, 0, .{ .mode = mode });
        @memcpy(buf[@sizeOf(MkdirIn)..][0..name.len], name);
        buf[@sizeOf(MkdirIn) + name.len] = 0;
        const payload = try self.call(io, .mkdir, parent, buf[0 .. @sizeOf(MkdirIn) + name.len + 1]);
        return get(EntryOut, payload, 0);
    }

    pub fn create(self: *Client, io: std.Io, parent: u64, name: []const u8, flags: u32, mode: u32) !CreateOut {
        var buf: [512]u8 = undefined;
        if (@sizeOf(CreateIn) + name.len + 1 > buf.len) return error.NameTooLong;
        put(CreateIn, &buf, 0, .{ .flags = flags, .mode = mode });
        @memcpy(buf[@sizeOf(CreateIn)..][0..name.len], name);
        buf[@sizeOf(CreateIn) + name.len] = 0;
        const payload = try self.call(io, .create, parent, buf[0 .. @sizeOf(CreateIn) + name.len + 1]);
        return get(CreateOut, payload, 0);
    }

    pub fn unlink(self: *Client, io: std.Io, parent: u64, name: []const u8) !void {
        var buf: [512]u8 = undefined;
        if (name.len + 1 > buf.len) return error.NameTooLong;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        _ = try self.call(io, .unlink, parent, buf[0 .. name.len + 1]);
    }

    pub fn rmdir(self: *Client, io: std.Io, parent: u64, name: []const u8) !void {
        var buf: [512]u8 = undefined;
        if (name.len + 1 > buf.len) return error.NameTooLong;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        _ = try self.call(io, .rmdir, parent, buf[0 .. name.len + 1]);
    }

    pub fn statfs(self: *Client, io: std.Io, nodeid: u64) !StatfsOut {
        const payload = try self.call(io, .statfs, nodeid, &.{});
        return get(StatfsOut, payload, 0);
    }

    /// readlink returns the symlink target bytes.
    pub fn readlink(self: *Client, io: std.Io, nodeid: u64) ![]const u8 {
        return self.call(io, .readlink, nodeid, &.{});
    }

    /// access performs a permission check `mask` (R_OK|W_OK|X_OK).
    pub fn access(self: *Client, io: std.Io, nodeid: u64, mask: u32) !void {
        const ai = AccessIn{ .mask = mask };
        _ = try self.call(io, .access, nodeid, std.mem.asBytes(&ai));
    }

    /// symlink creates a symbolic link `name` under `parent` pointing at
    /// `target`.
    pub fn symlink(self: *Client, io: std.Io, parent: u64, name: []const u8, target: []const u8) !EntryOut {
        var buf: [1024]u8 = undefined;
        if (name.len + 1 + target.len + 1 > buf.len) return error.NameTooLong;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        @memcpy(buf[name.len + 1 ..][0..target.len], target);
        buf[name.len + 1 + target.len] = 0;
        const payload = try self.call(io, .symlink, parent, buf[0 .. name.len + 1 + target.len + 1]);
        return get(EntryOut, payload, 0);
    }

    /// link creates a hard link `name` under `newparent` to `oldnodeid`.
    pub fn link(self: *Client, io: std.Io, oldnodeid: u64, newparent: u64, name: []const u8) !EntryOut {
        var buf: [512]u8 = undefined;
        if (@sizeOf(LinkIn) + name.len + 1 > buf.len) return error.NameTooLong;
        put(LinkIn, &buf, 0, .{ .oldnodeid = oldnodeid });
        @memcpy(buf[@sizeOf(LinkIn)..][0..name.len], name);
        buf[@sizeOf(LinkIn) + name.len] = 0;
        const payload = try self.call(io, .link, newparent, buf[0 .. @sizeOf(LinkIn) + name.len + 1]);
        return get(EntryOut, payload, 0);
    }

    /// rename moves `name` under `parent` to `newname` under `newparent`.
    pub fn rename(self: *Client, io: std.Io, parent: u64, name: []const u8, newparent: u64, newname: []const u8, flags: u32) !void {
        var buf: [1088]u8 = undefined;
        const need = @sizeOf(Rename2In) + name.len + 1 + newname.len + 1;
        if (need > buf.len) return error.NameTooLong;
        put(Rename2In, &buf, 0, .{ .newdir = newparent, .flags = flags });
        @memcpy(buf[@sizeOf(Rename2In)..][0..name.len], name);
        buf[@sizeOf(Rename2In) + name.len] = 0;
        @memcpy(buf[@sizeOf(Rename2In) + name.len + 1 ..][0..newname.len], newname);
        buf[@sizeOf(Rename2In) + name.len + 1 + newname.len] = 0;
        _ = try self.call(io, .rename2, parent, buf[0..need]);
    }
};

// ---- Memory ---------------------------------------------------------------

fn trimLeadingSlashes(path: []const u8) []const u8 {
    var i: usize = 0;
    while (i < path.len and path[i] == '/') : (i += 1) {}
    return path[i..];
}

/// Memory is the default `Service`: an in-memory tree keyed by FUSE nodeid,
/// enough to exercise every operation this module implements without a host
/// filesystem. Root is nodeid 1.
pub const Memory = struct {
    a: std.mem.Allocator,
    nodes: std.AutoHashMapUnmanaged(u64, *Node) = .empty,
    fhs: std.AutoHashMapUnmanaged(u64, Fh) = .empty,
    next_node: u64 = 2,
    next_fh: u64 = 1,
    clock: u64 = 0,

    const Kind = enum { file, dir, symlink };

    const Node = struct {
        kind: Kind,
        mode: u32 = 0o755,
        uid: u32 = 0,
        gid: u32 = 0,
        data: std.ArrayListUnmanaged(u8) = .empty,
        target: []u8 = &.{},
        parent: u64 = 0,
        children: std.StringHashMapUnmanaged(u64) = .empty,
        nlookup: u64 = 0,
        nlink: u32 = 1,
    };

    const Fh = struct {
        nodeid: u64,
        dir: bool = false,
        off: u64 = 0,
        writable: bool = false,
    };

    pub fn init(a: std.mem.Allocator) !Memory {
        var m = Memory{ .a = a };
        const root = try m.a.create(Node);
        root.* = .{ .kind = .dir, .mode = 0o755, .nlink = 2 };
        try m.nodes.put(m.a, root_nodeid, root);
        return m;
    }

    pub fn deinit(self: *Memory) void {
        var it = self.nodes.valueIterator();
        while (it.next()) |n| self.freeNode(n.*);
        self.nodes.deinit(self.a);
        self.fhs.deinit(self.a);
    }

    pub fn service(self: *Memory) Service {
        return .init(self, &vtable);
    }

    /// putFile creates or replaces a regular file at the absolute `path`,
    /// creating any missing parent directories.
    pub fn putFile(self: *Memory, path: []const u8, data: []const u8) !void {
        var rest = trimLeadingSlashes(path);
        if (rest.len == 0) return error.InvalidPath;
        var parent: u64 = root_nodeid;
        while (true) {
            const slash = std.mem.indexOfScalar(u8, rest, '/');
            const name = if (slash) |at| rest[0..at] else rest;
            if (name.len == 0) return error.InvalidPath;
            if (slash == null) {
                if (self.child(parent, name)) |n| {
                    if (n.kind != .file) return error.NotFile;
                    n.data.clearRetainingCapacity();
                    try n.data.appendSlice(self.a, data);
                    return;
                }
                const rc = self.addNode(parent, name, .file, 0o644, &.{});
                if (rc < 0) return switch (rc) {
                    Errno.exist => error.PathAlreadyExists,
                    Errno.nomem => error.OutOfMemory,
                    else => error.InvalidPath,
                };
                const id = self.childId(parent, name) orelse return error.InvalidPath;
                try self.node(id).?.data.appendSlice(self.a, data);
                return;
            }
            if (self.child(parent, name)) |n| {
                if (n.kind != .dir) return error.NotDir;
            } else {
                const rc = self.addNode(parent, name, .dir, 0o755, &.{});
                if (rc < 0) return switch (rc) {
                    Errno.nomem => error.OutOfMemory,
                    else => error.InvalidPath,
                };
            }
            parent = self.childId(parent, name) orelse return error.InvalidPath;
            rest = trimLeadingSlashes(rest[slash.? + 1 ..]);
            if (rest.len == 0) return error.InvalidPath;
        }
    }

    /// getFile returns the contents of the regular file at `path`, or null.
    pub fn getFile(self: *Memory, path: []const u8) ?[]const u8 {
        var parent: u64 = root_nodeid;
        var rest = trimLeadingSlashes(path);
        if (rest.len == 0) return null;
        while (true) {
            const slash = std.mem.indexOfScalar(u8, rest, '/');
            const name = if (slash) |at| rest[0..at] else rest;
            const id = self.childId(parent, name) orelse return null;
            const n = self.node(id) orelse return null;
            if (slash == null) {
                if (n.kind != .file) return null;
                return n.data.items;
            }
            if (n.kind != .dir) return null;
            parent = id;
            rest = trimLeadingSlashes(rest[slash.? + 1 ..]);
            if (rest.len == 0) return null;
        }
    }

    const vtable = Service.VTable{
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

    fn mem(ctx: ?*anyopaque) *Memory {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn node(self: *Memory, id: u64) ?*Node {
        return self.nodes.get(id);
    }

    fn childId(self: *Memory, parent: u64, name: []const u8) ?u64 {
        const p = self.nodes.get(parent) orelse return null;
        return p.children.get(name);
    }

    fn child(self: *Memory, parent: u64, name: []const u8) ?*Node {
        const id = self.childId(parent, name) orelse return null;
        return self.nodes.get(id);
    }

    fn attrOf(self: *Memory, id: u64, n: *const Node) Attr {
        const size: u64 = switch (n.kind) {
            .file => n.data.items.len,
            .symlink => n.target.len,
            .dir => 0,
        };
        const typ: u32 = switch (n.kind) {
            .dir => 0o040000,
            .symlink => 0o120000,
            .file => 0o100000,
        };
        return .{
            .ino = id,
            .size = size,
            .blocks = (size + 511) / 512,
            .atime = self.clock,
            .mtime = self.clock,
            .ctime = self.clock,
            .mode = typ | (n.mode & 0o7777),
            .nlink = n.nlink,
            .uid = n.uid,
            .gid = n.gid,
            .blksize = 4096,
        };
    }

    fn entryOf(self: *Memory, id: u64, n: *const Node) EntryOut {
        return .{ .nodeid = id, .attr = self.attrOf(id, n) };
    }

    fn newFh(self: *Memory, id: u64, dir: bool, writable: bool) u64 {
        const fh = self.next_fh;
        self.next_fh += 1;
        self.fhs.put(self.a, fh, .{ .nodeid = id, .dir = dir, .writable = writable }) catch {};
        return fh;
    }

    /// addNode creates a child node under `parent`, returning 0 or an errno.
    fn addNode(self: *Memory, parent: u64, name: []const u8, kind: Kind, mode: u32, target: []const u8) i32 {
        const p = self.nodes.get(parent) orelse return Errno.noent;
        if (p.kind != .dir) return Errno.notdir;
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return Errno.inval;
        if (p.children.contains(name)) return Errno.exist;

        const n = self.a.create(Node) catch return Errno.nomem;
        n.* = .{ .kind = kind, .mode = mode, .parent = parent, .nlink = if (kind == .dir) 2 else 1 };
        if (target.len != 0) {
            n.target = self.a.dupe(u8, target) catch {
                self.a.destroy(n);
                return Errno.nomem;
            };
        }
        const id = self.next_node;
        self.nodes.put(self.a, id, n) catch {
            self.freeNode(n);
            return Errno.nomem;
        };
        const key = self.a.dupe(u8, name) catch {
            _ = self.nodes.remove(id);
            self.freeNode(n);
            return Errno.nomem;
        };
        p.children.put(self.a, key, id) catch {
            self.a.free(key);
            _ = self.nodes.remove(id);
            self.freeNode(n);
            return Errno.nomem;
        };
        self.next_node = id + 1;
        return 0;
    }

    /// removeNode detaches child `name` of `parent`, freeing the node once its
    /// last directory entry is gone.
    fn removeNode(self: *Memory, parent: u64, name: []const u8) i32 {
        const p = self.nodes.get(parent) orelse return Errno.noent;
        if (p.kind != .dir) return Errno.notdir;
        const entry = p.children.fetchRemove(name) orelse return Errno.noent;
        self.a.free(entry.key);
        const n = self.nodes.get(entry.value) orelse return Errno.noent;
        if (n.kind != .dir and n.nlink > 1) {
            n.nlink -= 1;
            return 0;
        }
        _ = self.nodes.fetchRemove(entry.value);
        self.freeNode(n);
        return 0;
    }

    fn freeNode(self: *Memory, n: *Node) void {
        self.a.free(n.target);
        n.data.deinit(self.a);
        var it = n.children.keyIterator();
        while (it.next()) |key| self.a.free(key.*);
        n.children.deinit(self.a);
        self.a.destroy(n);
    }

    fn destroyFn(ctx: ?*anyopaque) i32 {
        _ = ctx;
        return 0;
    }

    fn lookupFn(ctx: ?*anyopaque, parent: u64, name: []const u8, out: *EntryOut) i32 {
        const self = mem(ctx);
        if (std.mem.eql(u8, name, ".")) {
            const n = self.node(parent) orelse return Errno.noent;
            out.* = self.entryOf(parent, n);
            return 0;
        }
        if (std.mem.eql(u8, name, "..")) {
            const n = self.node(parent) orelse return Errno.noent;
            const pid = if (n.parent == 0) parent else n.parent;
            const pn = self.node(pid) orelse return Errno.noent;
            out.* = self.entryOf(pid, pn);
            return 0;
        }
        const id = self.childId(parent, name) orelse return Errno.noent;
        const n = self.node(id) orelse return Errno.noent;
        out.* = self.entryOf(id, n);
        return 0;
    }

    fn forgetFn(ctx: ?*anyopaque, nodeid: u64, nlookup: u64) void {
        const self = mem(ctx);
        if (self.node(nodeid)) |n| n.nlookup -|= nlookup;
    }

    fn getattrFn(ctx: ?*anyopaque, nodeid: u64, in: *const GetattrIn, out: *AttrOut) i32 {
        _ = in;
        const self = mem(ctx);
        const n = self.node(nodeid) orelse return Errno.noent;
        out.* = .{ .attr = self.attrOf(nodeid, n) };
        return 0;
    }

    fn setattrFn(ctx: ?*anyopaque, nodeid: u64, in: *const SetattrIn, out: *AttrOut) i32 {
        const self = mem(ctx);
        const n = self.node(nodeid) orelse return Errno.noent;
        if (in.valid & Fatr.size != 0 and n.kind == .file) {
            self.resizeData(n, @intCast(in.size)) orelse return Errno.nomem;
        }
        if (in.valid & Fatr.mode != 0) n.mode = in.mode & 0o7777;
        if (in.valid & Fatr.uid != 0) n.uid = in.uid;
        if (in.valid & Fatr.gid != 0) n.gid = in.gid;
        if (in.valid & (Fatr.atime | Fatr.mtime | Fatr.ctime | Fatr.atime_now | Fatr.mtime_now) != 0) self.clock +%= 1;
        out.* = .{ .attr = self.attrOf(nodeid, n) };
        return 0;
    }

    fn resizeData(self: *Memory, n: *Node, len: usize) ?void {
        const old = n.data.items.len;
        n.data.resize(self.a, len) catch return null;
        if (len > old) @memset(n.data.items[old..len], 0);
    }

    fn readlinkFn(ctx: ?*anyopaque, nodeid: u64, out: []u8) i32 {
        const self = mem(ctx);
        const n = self.node(nodeid) orelse return Errno.noent;
        if (n.kind != .symlink) return Errno.inval;
        const cap = @min(out.len, n.target.len);
        @memcpy(out[0..cap], n.target[0..cap]);
        return @intCast(cap);
    }

    fn symlinkFn(ctx: ?*anyopaque, parent: u64, name: []const u8, target: []const u8, out: *EntryOut) i32 {
        const self = mem(ctx);
        const r = self.addNode(parent, name, .symlink, 0o777, target);
        if (r < 0) return r;
        const id = self.childId(parent, name) orelse return Errno.noent;
        out.* = self.entryOf(id, self.node(id).?);
        return 0;
    }

    fn mknodFn(ctx: ?*anyopaque, parent: u64, in: *const MknodIn, name: []const u8, out: *EntryOut) i32 {
        const self = mem(ctx);
        const r = self.addNode(parent, name, .file, in.mode, &.{});
        if (r < 0) return r;
        const id = self.childId(parent, name) orelse return Errno.noent;
        out.* = self.entryOf(id, self.node(id).?);
        return 0;
    }

    fn mkdirFn(ctx: ?*anyopaque, parent: u64, in: *const MkdirIn, name: []const u8, out: *EntryOut) i32 {
        const self = mem(ctx);
        const r = self.addNode(parent, name, .dir, in.mode, &.{});
        if (r < 0) return r;
        const id = self.childId(parent, name) orelse return Errno.noent;
        out.* = self.entryOf(id, self.node(id).?);
        return 0;
    }

    fn unlinkFn(ctx: ?*anyopaque, parent: u64, name: []const u8) i32 {
        const self = mem(ctx);
        const c = self.child(parent, name) orelse return Errno.noent;
        if (c.kind == .dir) return Errno.isdir;
        return self.removeNode(parent, name);
    }

    fn rmdirFn(ctx: ?*anyopaque, parent: u64, name: []const u8) i32 {
        const self = mem(ctx);
        const c = self.child(parent, name) orelse return Errno.noent;
        if (c.kind != .dir) return Errno.notdir;
        if (c.children.count() != 0) return Errno.notempty;
        return self.removeNode(parent, name);
    }

    fn renameFn(ctx: ?*anyopaque, parent: u64, name: []const u8, newparent: u64, newname: []const u8, flags: u32) i32 {
        _ = flags;
        const self = mem(ctx);
        const id = self.childId(parent, name) orelse return Errno.noent;
        const c = self.node(id) orelse return Errno.noent;
        const np = self.nodes.get(newparent) orelse return Errno.noent;
        if (np.kind != .dir) return Errno.notdir;
        if (std.mem.eql(u8, name, newname) and parent == newparent) return 0;
        if (np.children.contains(newname)) {
            const existing = self.child(newparent, newname).?;
            if (existing.kind == .dir and existing.children.count() != 0) return Errno.notempty;
            _ = self.removeNode(newparent, newname);
        }
        const p = self.nodes.get(parent).?;
        const new_key = self.a.dupe(u8, newname) catch return Errno.nomem;
        const old = p.children.fetchRemove(name) orelse {
            self.a.free(new_key);
            return Errno.noent;
        };
        self.a.free(old.key);
        np.children.put(self.a, new_key, id) catch {
            self.a.free(new_key);
            return Errno.nomem;
        };
        if (c.kind == .dir) c.parent = newparent;
        return 0;
    }

    fn linkFn(ctx: ?*anyopaque, nodeid: u64, newparent: u64, name: []const u8, out: *EntryOut) i32 {
        const self = mem(ctx);
        const n = self.node(nodeid) orelse return Errno.noent;
        if (n.kind == .dir) return Errno.perm;
        const np = self.nodes.get(newparent) orelse return Errno.noent;
        if (np.kind != .dir) return Errno.notdir;
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return Errno.inval;
        if (np.children.contains(name)) return Errno.exist;
        const key = self.a.dupe(u8, name) catch return Errno.nomem;
        np.children.put(self.a, key, nodeid) catch {
            self.a.free(key);
            return Errno.nomem;
        };
        n.nlink += 1;
        out.* = self.entryOf(nodeid, n);
        return 0;
    }

    fn openFn(ctx: ?*anyopaque, nodeid: u64, in: *const OpenIn, out: *OpenOut) i32 {
        const self = mem(ctx);
        const n = self.node(nodeid) orelse return Errno.noent;
        if (n.kind == .dir) return Errno.isdir;
        if (n.kind == .symlink) return Errno.inval;
        out.* = .{ .fh = self.newFh(nodeid, false, in.flags & 3 != 0) };
        return 0;
    }

    fn opendirFn(ctx: ?*anyopaque, nodeid: u64, in: *const OpenIn, out: *OpenOut) i32 {
        _ = in;
        const self = mem(ctx);
        const n = self.node(nodeid) orelse return Errno.noent;
        if (n.kind != .dir) return Errno.notdir;
        out.* = .{ .fh = self.newFh(nodeid, true, false) };
        return 0;
    }

    fn readFn(ctx: ?*anyopaque, nodeid: u64, in: *const ReadIn, out: []u8) i32 {
        const self = mem(ctx);
        const n = self.node(nodeid) orelse return Errno.noent;
        if (n.kind == .dir) return Errno.isdir;
        if (in.offset >= n.data.items.len) return 0;
        const cap = @min(out.len, n.data.items.len - in.offset);
        @memcpy(out[0..cap], n.data.items[@intCast(in.offset)..][0..cap]);
        if (self.fhs.getPtr(in.fh)) |fh| fh.off = in.offset + cap;
        return @intCast(cap);
    }

    fn writeFn(ctx: ?*anyopaque, nodeid: u64, in: *const WriteIn, data: []const u8, out: *WriteOut) i32 {
        const self = mem(ctx);
        const n = self.node(nodeid) orelse return Errno.noent;
        if (n.kind == .dir) return Errno.isdir;
        const end = in.offset + data.len;
        if (end > n.data.items.len) {
            self.resizeData(n, @intCast(end)) orelse return Errno.nomem;
        }
        @memcpy(n.data.items[@intCast(in.offset)..][0..data.len], data);
        if (self.fhs.getPtr(in.fh)) |fh| fh.off = end;
        out.* = .{ .size = @intCast(data.len) };
        return 0;
    }

    fn readdirFn(ctx: ?*anyopaque, nodeid: u64, in: *const ReadIn, out: []u8) i32 {
        const self = mem(ctx);
        const n = self.node(nodeid) orelse return Errno.noent;
        if (n.kind != .dir) return Errno.notdir;

        // Entries: ".", "..", then children sorted by name. `in.offset` is the
        // index of the next entry and each dirent's `off` is the index after
        // it, the cookie FUSE expects.
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer names.deinit(self.a);
        var it = n.children.keyIterator();
        while (it.next()) |k| names.append(self.a, k.*) catch return Errno.nomem;
        const Ctx = struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        };
        std.mem.sort([]const u8, names.items, {}, Ctx.lessThan);

        var written: usize = 0;
        const total: u64 = 2 + names.items.len;
        var index: u64 = in.offset;
        while (index < total) : (index += 1) {
            var entry_name: []const u8 = undefined;
            var entry_ino: u64 = 0;
            var typ: u32 = 0;
            if (index == 0) {
                entry_name = ".";
                entry_ino = nodeid;
                typ = 4;
            } else if (index == 1) {
                entry_name = "..";
                entry_ino = if (n.parent == 0) nodeid else n.parent;
                typ = 4;
            } else {
                entry_name = names.items[@intCast(index - 2)];
                entry_ino = self.childId(nodeid, entry_name) orelse continue;
                typ = switch (self.node(entry_ino).?.kind) {
                    .dir => 4,
                    .file => 8,
                    .symlink => 10,
                };
            }
            const reclen = std.mem.alignForward(usize, dirent_name_offset + entry_name.len, 8);
            if (written + reclen > out.len) break;
            const d = Dirent{ .ino = entry_ino, .off = index + 1, .namelen = @intCast(entry_name.len), .type = typ };
            put(Dirent, out, written, d);
            @memcpy(out[written + dirent_name_offset ..][0..entry_name.len], entry_name);
            @memset(out[written + dirent_name_offset + entry_name.len .. written + reclen], 0);
            written += reclen;
        }
        if (self.fhs.getPtr(in.fh)) |fh| fh.off = in.offset;
        return @intCast(written);
    }

    fn releaseFn(ctx: ?*anyopaque, nodeid: u64, in: *const ReleaseIn) i32 {
        _ = nodeid;
        const self = mem(ctx);
        _ = self.fhs.remove(in.fh);
        return 0;
    }

    fn releasedirFn(ctx: ?*anyopaque, nodeid: u64, in: *const ReleaseIn) i32 {
        return releaseFn(ctx, nodeid, in);
    }

    fn flushFn(ctx: ?*anyopaque, nodeid: u64, in: *const FlushIn) i32 {
        _ = ctx;
        _ = nodeid;
        _ = in;
        return 0;
    }

    fn fsyncFn(ctx: ?*anyopaque, nodeid: u64, in: *const FsyncIn) i32 {
        _ = ctx;
        _ = nodeid;
        _ = in;
        return 0;
    }

    fn statfsFn(ctx: ?*anyopaque, nodeid: u64, out: *StatfsOut) i32 {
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

    fn accessFn(ctx: ?*anyopaque, nodeid: u64, in: *const AccessIn) i32 {
        _ = in;
        const self = mem(ctx);
        if (self.node(nodeid) == null) return Errno.noent;
        return 0;
    }

    fn createFn(ctx: ?*anyopaque, parent: u64, in: *const CreateIn, name: []const u8, out: *CreateOut) i32 {
        const self = mem(ctx);
        const r = self.addNode(parent, name, .file, in.mode, &.{});
        if (r < 0) return r;
        const id = self.childId(parent, name) orelse return Errno.noent;
        out.entry = self.entryOf(id, self.node(id).?);
        out.open = .{ .fh = self.newFh(id, false, in.flags & 3 != 0) };
        return 0;
    }

    fn lseekFn(ctx: ?*anyopaque, nodeid: u64, in: *const LseekIn, out: *LseekOut) i32 {
        const self = mem(ctx);
        const n = self.node(nodeid) orelse return Errno.noent;
        const size: i64 = switch (n.kind) {
            .file => @intCast(n.data.items.len),
            .symlink => @intCast(n.target.len),
            .dir => 0,
        };
        const base: i64 = switch (in.whence) {
            0 => 0,
            1 => if (self.fhs.get(in.fh)) |fh| @intCast(fh.off) else 0,
            2 => size,
            else => return Errno.inval,
        };
        const next = base + @as(i64, @intCast(in.offset));
        if (next < 0) return Errno.inval;
        out.* = .{ .offset = @intCast(next) };
        return 0;
    }

    fn fallocateFn(ctx: ?*anyopaque, nodeid: u64, in: *const FallocateIn) i32 {
        const self = mem(ctx);
        const n = self.node(nodeid) orelse return Errno.noent;
        if (n.kind == .dir) return Errno.isdir;
        const end = in.offset + in.length;
        if (end > n.data.items.len) self.resizeData(n, @intCast(end)) orelse return Errno.nomem;
        return 0;
    }
};

// ---- tests ----------------------------------------------------------------

test "wire layout matches fuse.h" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(InHeader));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(OutHeader));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(Attr));
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(EntryOut));
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(AttrOut));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(OpenOut));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(InitIn));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(InitOut));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(ReadIn));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(WriteIn));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(Kstatfs));
    try std.testing.expectEqual(@as(usize, 24), dirent_name_offset);
    try std.testing.expectEqual(@as(usize, 152), direntplus_name_offset);
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(CopyFileRangeIn));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(CopyFileRangeOut));
}

test "client and server exchange FUSE requests over one ring" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var mem = try Memory.init(a);
    defer mem.deinit();

    const num: u16 = 16;
    var ring: [virtio.Queue.size(num)]u8 align(16) = @splat(0);
    var req_buf: [4096]u8 = @splat(0);
    var resp_buf: [4096]u8 = @splat(0);

    const queue = try virtio.Queue.init(&ring, num);
    var client = Client.init(queue, &req_buf, &resp_buf, @intFromPtr(&req_buf), @intFromPtr(&resp_buf));
    var server = try Server.init(mem.service(), &ring, num);
    // INIT.
    {
        const ii = InitIn{ .major = kernel_major, .minor = kernel_minor, .max_readahead = max_readahead, .flags = supported_flags };
        try client.send(io, .init, root_nodeid, std.mem.asBytes(&ii));
        try std.testing.expect(server.tryServeOne(io));
        const payload = try Client.decode(client.poll().?);
        const out = get(InitOut, payload, 0);
        try std.testing.expectEqual(kernel_major, out.major);
        try std.testing.expectEqual(kernel_minor, out.minor);
    }

    // mkdir /d.
    var dir_id: u64 = 0;
    {
        var body: [64]u8 = @splat(0);
        put(MkdirIn, &body, 0, .{ .mode = 0o755 });
        @memcpy(body[@sizeOf(MkdirIn)..][0..1], "d");
        body[@sizeOf(MkdirIn) + 1] = 0;
        try client.send(io, .mkdir, root_nodeid, body[0 .. @sizeOf(MkdirIn) + 2]);
        try std.testing.expect(server.tryServeOne(io));
        const e = get(EntryOut, try Client.decode(client.poll().?), 0);
        try std.testing.expect(e.nodeid >= 2);
        dir_id = e.nodeid;
    }

    // create /d/f and write "hello".
    var file_id: u64 = 0;
    var fh: u64 = 0;
    {
        var body: [64]u8 = @splat(0);
        put(CreateIn, &body, 0, .{ .flags = 1, .mode = 0o644 });
        @memcpy(body[@sizeOf(CreateIn)..][0..1], "f");
        body[@sizeOf(CreateIn) + 1] = 0;
        try client.send(io, .create, dir_id, body[0 .. @sizeOf(CreateIn) + 2]);
        try std.testing.expect(server.tryServeOne(io));
        const co = get(CreateOut, try Client.decode(client.poll().?), 0);
        file_id = co.entry.nodeid;
        fh = co.open.fh;
        try std.testing.expect(file_id >= 3);
    }
    {
        var body: [64]u8 = @splat(0);
        put(WriteIn, &body, 0, .{ .fh = fh, .offset = 0, .size = 5 });
        @memcpy(body[@sizeOf(WriteIn)..][0..5], "hello");
        try client.send(io, .write, file_id, body[0 .. @sizeOf(WriteIn) + 5]);
        try std.testing.expect(server.tryServeOne(io));
        const wo = get(WriteOut, try Client.decode(client.poll().?), 0);
        try std.testing.expectEqual(@as(u32, 5), wo.size);
    }

    // read it back.
    {
        const ri = ReadIn{ .fh = fh, .offset = 0, .size = 16 };
        try client.send(io, .read, file_id, std.mem.asBytes(&ri));
        try std.testing.expect(server.tryServeOne(io));
        const payload = try Client.decode(client.poll().?);
        try std.testing.expectEqualStrings("hello", payload);
    }

    // getattr reports the five bytes.
    {
        try client.send(io, .getattr, file_id, std.mem.asBytes(&GetattrIn{}));
        try std.testing.expect(server.tryServeOne(io));
        const ao = get(AttrOut, try Client.decode(client.poll().?), 0);
        try std.testing.expectEqual(@as(u64, 5), ao.attr.size);
    }

    // readdir on /d yields ".", "..", and "f".
    {
        const ri = ReadIn{ .fh = 0, .offset = 0, .size = 1024 };
        try client.send(io, .readdir, dir_id, std.mem.asBytes(&ri));
        try std.testing.expect(server.tryServeOne(io));
        const payload = try Client.decode(client.poll().?);
        try std.testing.expect(std.mem.indexOf(u8, payload, "f") != null);
    }
}

test "blocking client and server over the ring" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{ .async_limit = .unlimited });
    defer threaded.deinit();
    const io = threaded.io();

    var mem = try Memory.init(a);
    defer mem.deinit();

    const num: u16 = 16;
    var ring: [virtio.Queue.size(num)]u8 align(16) = @splat(0);
    var req_buf: [4096]u8 = @splat(0);
    var resp_buf: [4096]u8 = @splat(0);

    const queue = try virtio.Queue.init(&ring, num);
    var client = Client.init(queue, &req_buf, &resp_buf, @intFromPtr(&req_buf), @intFromPtr(&resp_buf));
    var server = try Server.init(mem.service(), &ring, num);

    const Ctx = struct {
        server: *Server,
        io: std.Io,
        stop: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            while (!self.stop.load(.acquire)) {
                const expect = @atomicLoad(u32, self.server.device.availWord(), .acquire);
                if (!self.server.tryServeOne(self.io)) {
                    self.io.futexWait(u32, self.server.device.availWord(), expect) catch {};
                }
            }
        }
    };
    var stop = std.atomic.Value(bool).init(false);
    const ctx = Ctx{ .server = &server, .io = io, .stop = &stop };
    var future = io.async(Ctx.run, .{ctx});
    defer {
        stop.store(true, .release);
        io.futexWake(u32, server.device.availWord(), std.math.maxInt(u32));
        future.await(io);
    }

    try client.start(io);
    _ = try client.getattr(io, root_nodeid);
    const d = try client.mkdir(io, root_nodeid, "d", 0o755);
    const co = try client.create(io, d.nodeid, "f", 1, 0o644);
    try std.testing.expectEqual(@as(u32, 5), try client.write(io, co.entry.nodeid, co.open.fh, 0, "hello"));
    const got = try client.read(io, co.entry.nodeid, co.open.fh, 0, 5);
    try std.testing.expectEqualStrings("hello", got);
    try client.release(io, co.entry.nodeid, co.open.fh);
    _ = try client.statfs(io, root_nodeid);
}
