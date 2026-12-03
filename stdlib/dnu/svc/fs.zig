//! fs is the filesystem service: the POSIX-shaped operations a hosted program
//! needs, carried over a two-lane `AskProtocol`.
//!
//! The server may run outside the guest (the sandbox hosts it from the want
//! process), so a request never carries a capability: paths and data travel
//! inline in fixed-size windows. A caller that needs to move more than
//! `data_max` bytes issues more than one request. The layout is deliberately
//! plain `extern` values, so a guest and a host built for different targets
//! agree byte for byte.
//!
//! The service reports a generic `Stat`, not a Linux `struct stat`: the two
//! Linux layouts this stack targets (amd64 and riscv64) differ, so the guest
//! side (`linuxemu`) is the one that translates.
//!
//! `Service` is the host side's API: an erased context and a table with one
//! method per operation, taking real slices. The default `Memory` implementation
//! is an in-process tree used by the tests; `src/sandbox` implements the table
//! over a wantfs snapshot and a disk overlay.

const std = @import("std");
const dev = @import("dnu/dev");
const svc = @import("root.zig");

/// path_max is the longest path one request carries.
pub const path_max = 256;
/// data_max is the largest read or write window one request carries.
pub const data_max = 2048;

/// Errno is the subset of Linux error numbers the service reports, as a signed
/// value: a negative return is `-errno`, matching the Linux ABI.
pub const Errno = struct {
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

/// Stat is the generic metadata the service returns. `linuxemu` turns it into
/// the guest architecture's `struct stat`.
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

/// Path is a path window. `len` bytes of `bytes` are meaningful.
pub const Path = extern struct {
    len: u16 = 0,
    bytes: [path_max]u8 = @splat(0),

    /// init copies `s` into a window, or null when it does not fit.
    pub fn init(s: []const u8) ?Path {
        if (s.len > path_max) return null;
        var p = Path{ .len = @intCast(s.len) };
        @memcpy(p.bytes[0..s.len], s);
        return p;
    }

    /// slice is the meaningful part of the window.
    pub fn slice(self: *const Path) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Chunk is a data window.
pub const Chunk = extern struct {
    len: u32 = 0,
    data: [data_max]u8 = @splat(0),

    /// init copies `s` into a window, or null when it does not fit.
    pub fn init(s: []const u8) ?Chunk {
        if (s.len > data_max) return null;
        var c = Chunk{ .len = @intCast(s.len) };
        @memcpy(c.data[0..s.len], s);
        return c;
    }

    /// slice is the meaningful part of the window.
    pub fn slice(self: *const Chunk) []const u8 {
        return self.data[0..self.len];
    }
};

/// Tag names the filesystem operation a request asks for.
pub const Tag = enum(u32) {
    open,
    close,
    read,
    write,
    pread,
    pwrite,
    lseek,
    fstat,
    stat,
    getdents,
    getcwd,
    chdir,
    mkdir,
    unlink,
    rmdir,
    rename,
    readlink,
    truncate,
    ftruncate,
    access,
    /// A tag the peer invented: the server rejects it rather than trapping.
    _,
};

pub const Open = extern struct {
    path: Path = .{},
    flags: u32 = 0,
    mode: u32 = 0,
};
pub const ReadReq = extern struct {
    fd: i64 = 0,
    len: u32 = 0,
};
pub const WriteReq = extern struct {
    fd: i64 = 0,
    chunk: Chunk = .{},
};
pub const PReadReq = extern struct {
    fd: i64 = 0,
    offset: u64 = 0,
    len: u32 = 0,
};
pub const PWriteReq = extern struct {
    fd: i64 = 0,
    offset: u64 = 0,
    chunk: Chunk = .{},
};
pub const LseekReq = extern struct {
    fd: i64 = 0,
    offset: i64 = 0,
    whence: u32 = 0,
};
pub const FdReq = extern struct {
    fd: i64 = 0,
};
pub const PathReq = extern struct {
    path: Path = .{},
};
pub const MkdirReq = extern struct {
    path: Path = .{},
    mode: u32 = 0,
};
pub const RenameReq = extern struct {
    old: Path = .{},
    new: Path = .{},
};
pub const TruncateReq = extern struct {
    path: Path = .{},
    len: u64 = 0,
};
pub const FtruncateReq = extern struct {
    fd: i64 = 0,
    len: u64 = 0,
    reserved: u32 = 0,
};
pub const AccessReq = extern struct {
    path: Path = .{},
    mode: u32 = 0,
};
pub const ReadlinkReq = extern struct {
    path: Path = .{},
    len: u32 = 0,
};
pub const GetcwdReq = extern struct {
    len: u32 = 0,
};

/// ReqBody is one filesystem request: each member is one operation's payload,
/// and the tag says which one is live.
pub const ReqBody = svc.WireUnion(extern union {
    open: Open,
    close: FdReq,
    read: ReadReq,
    write: WriteReq,
    pread: PReadReq,
    pwrite: PWriteReq,
    lseek: LseekReq,
    fstat: FdReq,
    stat: PathReq,
    getdents: ReadReq,
    getcwd: GetcwdReq,
    chdir: PathReq,
    mkdir: MkdirReq,
    unlink: PathReq,
    rmdir: PathReq,
    rename: RenameReq,
    readlink: ReadlinkReq,
    truncate: TruncateReq,
    ftruncate: FtruncateReq,
    access: AccessReq,
}, Tag);

/// RespBody is one filesystem reply. `result` is a positive operation result
/// (a descriptor, byte count, or offset) or a negative errno; `len` is how many
/// bytes of `data` are meaningful.
pub const RespBody = extern struct {
    result: i64 = 0,
    len: u32 = 0,
    reserved: u32 = 0,
    data: [data_max]u8 = @splat(0),

    /// value builds a value reply.
    pub fn value(v: i64) RespBody {
        return .{ .result = v };
    }
    /// fail builds an errno reply.
    pub fn fail(e: i64) RespBody {
        return .{ .result = -e };
    }
    /// bytes builds a reply carrying `b`.
    pub fn bytes(v: i64, b: []const u8) RespBody {
        var r = RespBody{ .result = v, .len = @intCast(@min(b.len, data_max)) };
        @memcpy(r.data[0..r.len], b[0..r.len]);
        return r;
    }
    /// stat builds a reply carrying `s`.
    pub fn statReply(s: Stat) RespBody {
        return bytes(0, std.mem.asBytes(&s));
    }
    /// slice is the meaningful part of the reply window.
    pub fn slice(self: *const RespBody) []const u8 {
        return self.data[0..self.len];
    }
};

pub const proto = svc.AskProtocol(ReqBody, RespBody, false);
pub const Request = proto.Request;
pub const Response = proto.Response;
pub const pipe_size = proto.pipe_size;

/// openflags are the subset of Linux `O_*` the service recognizes. They match
/// the asm-generic numbering, which both amd64 and riscv64 use.
pub const O = struct {
    pub const ACCMODE: u32 = 3;
    pub const RDONLY: u32 = 0;
    pub const WRONLY: u32 = 1;
    pub const RDWR: u32 = 2;
    pub const CREAT: u32 = 0o100;
    pub const TRUNC: u32 = 0o1000;
    pub const APPEND: u32 = 0o2000;
};

/// Service is the interface a filesystem implementation provides. Every method
/// returns a Linux-style value: a non-negative result, or `-errno`.
pub const Service = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        open: *const fn (ud: ?*anyopaque, io: std.Io, path: []const u8, flags: u32) i64,
        close: *const fn (ud: ?*anyopaque, io: std.Io, fd: i64) i64,
        read: *const fn (ud: ?*anyopaque, io: std.Io, fd: i64, buf: []u8) i64,
        write: *const fn (ud: ?*anyopaque, io: std.Io, fd: i64, bytes: []const u8) i64,
        pread: *const fn (ud: ?*anyopaque, io: std.Io, fd: i64, buf: []u8, offset: u64) i64,
        pwrite: *const fn (ud: ?*anyopaque, io: std.Io, fd: i64, bytes: []const u8, offset: u64) i64,
        lseek: *const fn (ud: ?*anyopaque, io: std.Io, fd: i64, offset: i64, whence: u32) i64,
        fstat: *const fn (ud: ?*anyopaque, io: std.Io, fd: i64, out: *Stat) i64,
        stat: *const fn (ud: ?*anyopaque, io: std.Io, path: []const u8, out: *Stat) i64,
        getdents: *const fn (ud: ?*anyopaque, io: std.Io, fd: i64, buf: []u8) i64,
        getcwd: *const fn (ud: ?*anyopaque, io: std.Io, buf: []u8) i64,
        chdir: *const fn (ud: ?*anyopaque, io: std.Io, path: []const u8) i64,
        mkdir: *const fn (ud: ?*anyopaque, io: std.Io, path: []const u8, mode: u32) i64,
        unlink: *const fn (ud: ?*anyopaque, io: std.Io, path: []const u8) i64,
        rmdir: *const fn (ud: ?*anyopaque, io: std.Io, path: []const u8) i64,
        rename: *const fn (ud: ?*anyopaque, io: std.Io, old: []const u8, new: []const u8) i64,
        readlink: *const fn (ud: ?*anyopaque, io: std.Io, path: []const u8, buf: []u8) i64,
        truncate: *const fn (ud: ?*anyopaque, io: std.Io, path: []const u8, len: u64) i64,
        ftruncate: *const fn (ud: ?*anyopaque, io: std.Io, fd: i64, len: u64) i64,
        access: *const fn (ud: ?*anyopaque, io: std.Io, path: []const u8, mode: u32) i64,
    };

    /// init erases a concrete filesystem and its context.
    pub fn init(userdata: ?*anyopaque, vtable: *const VTable) Service {
        return .{ .userdata = userdata, .vtable = vtable };
    }
};

/// Client is the guest side. Its methods post one request and return the
/// server's result; a read-style reply's bytes are in `last`.
pub const Client = struct {
    /// pipe_config describes the queue memory this client's pipe needs.
    pub const pipe_config = proto.client_config;

    asker: proto.FixedClient(4),
    /// last is the previous reply, holding the window the server filled.
    last: RespBody = .{},
    lock: std.Io.Mutex = .init,

    /// init wraps the queue memory at `queue_mem`, which must be `pipe_size`
    /// bytes.
    pub fn init(queue_mem: []const u8) !Client {
        return .{ .asker = try proto.FixedClient(4).init(queue_mem) };
    }

    /// call submits `body` and polls for its reply. It does not use the
    /// pipe's blocking wait: when the server is in another process (a QEMU
    /// guest talking to a host-served filesystem), the pipe cannot wake a
    /// waiter across the boundary, so the client yields and retries instead.
    fn call(self: *Client, io: std.Io, body: ReqBody) i64 {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const id = self.asker.submit(io, body) catch return -Errno.OPNOTSUPP;
        while (true) {
            if (self.asker.tryAwait(id)) |resp| {
                self.last = resp;
                return self.last.result;
            }
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
        }
    }

    /// reply is the bytes the last read-style call returned.
    pub fn reply(self: *const Client) []const u8 {
        return self.last.slice();
    }

    pub fn open(self: *Client, io: std.Io, path: []const u8, flags: u32) i64 {
        const p = Path.init(path) orelse return -Errno.NAMETOOLONG;
        return self.call(io, .{ .tag = .open, .data = .{ .open = .{ .path = p, .flags = flags } } });
    }
    pub fn close(self: *Client, io: std.Io, fd: i64) i64 {
        return self.call(io, .{ .tag = .close, .data = .{ .close = .{ .fd = fd } } });
    }
    pub fn read(self: *Client, io: std.Io, fd: i64, len: u32) i64 {
        return self.call(io, .{ .tag = .read, .data = .{ .read = .{ .fd = fd, .len = len } } });
    }
    pub fn write(self: *Client, io: std.Io, fd: i64, bytes: []const u8) i64 {
        const c = Chunk.init(bytes) orelse return -Errno.INVAL;
        return self.call(io, .{ .tag = .write, .data = .{ .write = .{ .fd = fd, .chunk = c } } });
    }
    pub fn pread(self: *Client, io: std.Io, fd: i64, offset: u64, len: u32) i64 {
        return self.call(io, .{ .tag = .pread, .data = .{ .pread = .{ .fd = fd, .offset = offset, .len = len } } });
    }
    pub fn pwrite(self: *Client, io: std.Io, fd: i64, offset: u64, bytes: []const u8) i64 {
        const c = Chunk.init(bytes) orelse return -Errno.INVAL;
        return self.call(io, .{ .tag = .pwrite, .data = .{ .pwrite = .{ .fd = fd, .offset = offset, .chunk = c } } });
    }
    pub fn lseek(self: *Client, io: std.Io, fd: i64, offset: i64, whence: u32) i64 {
        return self.call(io, .{ .tag = .lseek, .data = .{ .lseek = .{ .fd = fd, .offset = offset, .whence = whence } } });
    }
    pub fn fstat(self: *Client, io: std.Io, fd: i64) i64 {
        return self.call(io, .{ .tag = .fstat, .data = .{ .fstat = .{ .fd = fd } } });
    }
    pub fn stat(self: *Client, io: std.Io, path: []const u8) i64 {
        const p = Path.init(path) orelse return -Errno.NAMETOOLONG;
        return self.call(io, .{ .tag = .stat, .data = .{ .stat = .{ .path = p } } });
    }
    pub fn getdents(self: *Client, io: std.Io, fd: i64, len: u32) i64 {
        return self.call(io, .{ .tag = .getdents, .data = .{ .getdents = .{ .fd = fd, .len = len } } });
    }
    pub fn getcwd(self: *Client, io: std.Io, len: u32) i64 {
        return self.call(io, .{ .tag = .getcwd, .data = .{ .getcwd = .{ .len = len } } });
    }
    pub fn chdir(self: *Client, io: std.Io, path: []const u8) i64 {
        const p = Path.init(path) orelse return -Errno.NAMETOOLONG;
        return self.call(io, .{ .tag = .chdir, .data = .{ .chdir = .{ .path = p } } });
    }
    pub fn mkdir(self: *Client, io: std.Io, path: []const u8, mode: u32) i64 {
        const p = Path.init(path) orelse return -Errno.NAMETOOLONG;
        return self.call(io, .{ .tag = .mkdir, .data = .{ .mkdir = .{ .path = p, .mode = mode } } });
    }
    pub fn unlink(self: *Client, io: std.Io, path: []const u8) i64 {
        const p = Path.init(path) orelse return -Errno.NAMETOOLONG;
        return self.call(io, .{ .tag = .unlink, .data = .{ .unlink = .{ .path = p } } });
    }
    pub fn rmdir(self: *Client, io: std.Io, path: []const u8) i64 {
        const p = Path.init(path) orelse return -Errno.NAMETOOLONG;
        return self.call(io, .{ .tag = .rmdir, .data = .{ .rmdir = .{ .path = p } } });
    }
    pub fn rename(self: *Client, io: std.Io, old: []const u8, new: []const u8) i64 {
        const o = Path.init(old) orelse return -Errno.NAMETOOLONG;
        const n = Path.init(new) orelse return -Errno.NAMETOOLONG;
        return self.call(io, .{ .tag = .rename, .data = .{ .rename = .{ .old = o, .new = n } } });
    }
    pub fn readlink(self: *Client, io: std.Io, path: []const u8, len: u32) i64 {
        const p = Path.init(path) orelse return -Errno.NAMETOOLONG;
        return self.call(io, .{ .tag = .readlink, .data = .{ .readlink = .{ .path = p, .len = len } } });
    }
    pub fn truncate(self: *Client, io: std.Io, path: []const u8, len: u64) i64 {
        const p = Path.init(path) orelse return -Errno.NAMETOOLONG;
        return self.call(io, .{ .tag = .truncate, .data = .{ .truncate = .{ .path = p, .len = len } } });
    }
    pub fn ftruncate(self: *Client, io: std.Io, fd: i64, len: u64) i64 {
        return self.call(io, .{ .tag = .ftruncate, .data = .{ .ftruncate = .{ .fd = fd, .len = len } } });
    }
    pub fn access(self: *Client, io: std.Io, path: []const u8, mode: u32) i64 {
        const p = Path.init(path) orelse return -Errno.NAMETOOLONG;
        return self.call(io, .{ .tag = .access, .data = .{ .access = .{ .path = p, .mode = mode } } });
    }
};

/// Server is the trusted side: it drains the pipe and calls the `Service`,
/// translating the wire request into slices over the inline windows.
pub const Server = struct {
    /// pipe_config describes the queue memory this server's pipe needs.
    pub const pipe_config = proto.server_config;

    service: Service,
    asker: proto.Server,
    io: std.Io = undefined,

    /// init wraps the pipe in `queue_mem`, which must be `pipe_size` bytes.
    pub fn init(service: Service, queue_mem: []const u8) !Server {
        const pipe = try dev.Pipe.init(queue_mem, &proto.server_lanes);
        return .{ .service = service, .asker = .init(pipe) };
    }

    /// serveOne blocks for one request and applies it.
    pub fn serveOne(self: *Server, io: std.Io) !void {
        self.io = io;
        return self.asker.serveOne(io, self, handle);
    }

    /// tryServeOne is `serveOne` without blocking; see `proto.Server`.
    pub fn tryServeOne(self: *Server, io: std.Io) !bool {
        self.io = io;
        return self.asker.tryServeOne(io, self, handle);
    }

    fn handle(ctx: *anyopaque, req_id: u64, req: ReqBody) ?RespBody {
        _ = req_id;
        const self: *Server = @ptrCast(@alignCast(ctx));
        const s = self.service;
        const io = self.io;
        switch (req.tag) {
            .open => return RespBody.value(s.vtable.open(s.userdata, io, req.data.open.path.slice(), req.data.open.flags)),
            .close => return RespBody.value(s.vtable.close(s.userdata, io, req.data.close.fd)),
            .read => {
                var buf: [data_max]u8 = undefined;
                const want: usize = @min(req.data.read.len, data_max);
                const n = s.vtable.read(s.userdata, io, req.data.read.fd, buf[0..want]);
                if (n < 0) return RespBody.fail(@intCast(-n));
                return RespBody.bytes(n, buf[0..@intCast(n)]);
            },
            .write => return RespBody.value(s.vtable.write(s.userdata, io, req.data.write.fd, req.data.write.chunk.slice())),
            .pread => {
                var buf: [data_max]u8 = undefined;
                const want: usize = @min(req.data.pread.len, data_max);
                const n = s.vtable.pread(s.userdata, io, req.data.pread.fd, buf[0..want], req.data.pread.offset);
                if (n < 0) return RespBody.fail(@intCast(-n));
                return RespBody.bytes(n, buf[0..@intCast(n)]);
            },
            .pwrite => return RespBody.value(s.vtable.pwrite(s.userdata, io, req.data.pwrite.fd, req.data.pwrite.chunk.slice(), req.data.pwrite.offset)),
            .lseek => return RespBody.value(s.vtable.lseek(s.userdata, io, req.data.lseek.fd, req.data.lseek.offset, req.data.lseek.whence)),
            .fstat => {
                var st: Stat = .{};
                const r = s.vtable.fstat(s.userdata, io, req.data.fstat.fd, &st);
                if (r < 0) return RespBody.fail(@intCast(-r));
                return RespBody.statReply(st);
            },
            .stat => {
                var st: Stat = .{};
                const r = s.vtable.stat(s.userdata, io, req.data.stat.path.slice(), &st);
                if (r < 0) return RespBody.fail(@intCast(-r));
                return RespBody.statReply(st);
            },
            .getdents => {
                var buf: [data_max]u8 = undefined;
                const want: usize = @min(req.data.getdents.len, data_max);
                const n = s.vtable.getdents(s.userdata, io, req.data.getdents.fd, buf[0..want]);
                if (n < 0) return RespBody.fail(@intCast(-n));
                return RespBody.bytes(n, buf[0..@intCast(n)]);
            },
            .getcwd => {
                var buf: [data_max]u8 = undefined;
                const want: usize = @min(req.data.getcwd.len, data_max);
                const n = s.vtable.getcwd(s.userdata, io, buf[0..want]);
                if (n < 0) return RespBody.fail(@intCast(-n));
                return RespBody.bytes(n, buf[0..@intCast(n)]);
            },
            .chdir => return RespBody.value(s.vtable.chdir(s.userdata, io, req.data.chdir.path.slice())),
            .mkdir => return RespBody.value(s.vtable.mkdir(s.userdata, io, req.data.mkdir.path.slice(), req.data.mkdir.mode)),
            .unlink => return RespBody.value(s.vtable.unlink(s.userdata, io, req.data.unlink.path.slice())),
            .rmdir => return RespBody.value(s.vtable.rmdir(s.userdata, io, req.data.rmdir.path.slice())),
            .rename => return RespBody.value(s.vtable.rename(s.userdata, io, req.data.rename.old.slice(), req.data.rename.new.slice())),
            .readlink => {
                var buf: [data_max]u8 = undefined;
                const want: usize = @min(req.data.readlink.len, data_max);
                const n = s.vtable.readlink(s.userdata, io, req.data.readlink.path.slice(), buf[0..want]);
                if (n < 0) return RespBody.fail(@intCast(-n));
                return RespBody.bytes(n, buf[0..@intCast(n)]);
            },
            .truncate => return RespBody.value(s.vtable.truncate(s.userdata, io, req.data.truncate.path.slice(), req.data.truncate.len)),
            .ftruncate => return RespBody.value(s.vtable.ftruncate(s.userdata, io, req.data.ftruncate.fd, req.data.ftruncate.len)),
            .access => return RespBody.value(s.vtable.access(s.userdata, io, req.data.access.path.slice(), req.data.access.mode)),
            else => return RespBody.value(-Errno.NOSYS),
        }
    }
};

/// Memory is a small in-process filesystem used by the tests: a flat map of
/// paths to byte buffers plus a descriptor table, enough to exercise every wire
/// operation.
pub const Memory = struct {
    a: std.mem.Allocator,
    files: std.StringHashMap([]u8),
    fds: std.AutoHashMap(i64, Fd),
    cwd: std.ArrayList(u8) = .empty,
    next_fd: i64 = 3,

    const Fd = struct {
        path: []const u8,
        off: u64 = 0,
        writable: bool = false,
    };

    pub fn init(a: std.mem.Allocator) Memory {
        return .{ .a = a, .files = std.StringHashMap([]u8).init(a), .fds = std.AutoHashMap(i64, Fd).init(a) };
    }

    pub fn deinit(self: *Memory) void {
        var it = self.files.iterator();
        while (it.next()) |e| {
            self.a.free(e.key_ptr.*);
            self.a.free(e.value_ptr.*);
        }
        self.files.deinit();
        self.fds.deinit();
        self.cwd.deinit(self.a);
    }

    pub fn service(self: *Memory) Service {
        return .init(self, &vtable);
    }

    const vtable = Service.VTable{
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
        .rmdir = unlinkFn,
        .rename = renameFn,
        .readlink = readlinkFn,
        .truncate = truncateFn,
        .ftruncate = ftruncateFn,
        .access = accessFn,
    };

    fn mem(ctx: ?*anyopaque) *Memory {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn openFn(ctx: ?*anyopaque, io: std.Io, path: []const u8, flags: u32) i64 {
        _ = io;
        const self = mem(ctx);
        if (!self.files.contains(path)) {
            if (flags & O.CREAT == 0) return -Errno.NOENT;
            const key = self.a.dupe(u8, path) catch return -Errno.NOSPC;
            self.files.put(key, &.{}) catch {
                self.a.free(key);
                return -Errno.NOSPC;
            };
        } else if (flags & O.TRUNC != 0) {
            const v = self.files.getPtr(path).?;
            self.a.free(v.*);
            v.* = &.{};
        }
        const fd = self.next_fd;
        self.next_fd += 1;
        self.fds.put(fd, .{ .path = self.files.getKey(path) orelse path, .writable = flags & O.ACCMODE != O.RDONLY }) catch return -Errno.NOSPC;
        return fd;
    }

    fn closeFn(ctx: ?*anyopaque, io: std.Io, fd: i64) i64 {
        _ = io;
        const self = mem(ctx);
        if (self.fds.remove(fd)) return 0;
        return -Errno.BADF;
    }

    fn readFn(ctx: ?*anyopaque, io: std.Io, fd: i64, buf: []u8) i64 {
        _ = io;
        const self = mem(ctx);
        const d = self.fds.getPtr(fd) orelse return -Errno.BADF;
        const data = self.files.get(d.path) orelse return -Errno.NOENT;
        if (d.off >= data.len) return 0;
        const n = @min(buf.len, data.len - d.off);
        @memcpy(buf[0..n], data[@intCast(d.off)..][0..n]);
        d.off += n;
        return @intCast(n);
    }

    fn writeFn(ctx: ?*anyopaque, io: std.Io, fd: i64, bytes: []const u8) i64 {
        _ = io;
        const self = mem(ctx);
        const d = self.fds.getPtr(fd) orelse return -Errno.BADF;
        if (!d.writable) return -Errno.BADF;
        const n = self.writeAt(d.path, d.off, bytes) orelse return -Errno.NOSPC;
        d.off += n;
        return @intCast(n);
    }

    fn preadFn(ctx: ?*anyopaque, io: std.Io, fd: i64, buf: []u8, offset: u64) i64 {
        _ = io;
        const self = mem(ctx);
        const d = self.fds.get(fd) orelse return -Errno.BADF;
        const data = self.files.get(d.path) orelse return -Errno.NOENT;
        if (offset >= data.len) return 0;
        const n = @min(buf.len, data.len - offset);
        @memcpy(buf[0..n], data[@intCast(offset)..][0..n]);
        return @intCast(n);
    }

    fn pwriteFn(ctx: ?*anyopaque, io: std.Io, fd: i64, bytes: []const u8, offset: u64) i64 {
        _ = io;
        const self = mem(ctx);
        const d = self.fds.get(fd) orelse return -Errno.BADF;
        if (!d.writable) return -Errno.BADF;
        const n = self.writeAt(d.path, offset, bytes) orelse return -Errno.NOSPC;
        return @intCast(n);
    }

    fn lseekFn(ctx: ?*anyopaque, io: std.Io, fd: i64, offset: i64, whence: u32) i64 {
        _ = io;
        const self = mem(ctx);
        const d = self.fds.getPtr(fd) orelse return -Errno.BADF;
        const len: i64 = if (self.files.get(d.path)) |v| @intCast(v.len) else 0;
        const base: i64 = switch (whence) {
            0 => 0,
            1 => @intCast(d.off),
            2 => len,
            else => return -Errno.INVAL,
        };
        const next = base + offset;
        if (next < 0) return -Errno.INVAL;
        d.off = @intCast(next);
        return next;
    }

    fn fstatFn(ctx: ?*anyopaque, io: std.Io, fd: i64, out: *Stat) i64 {
        _ = io;
        const self = mem(ctx);
        const d = self.fds.get(fd) orelse return -Errno.BADF;
        const size: u64 = if (self.files.get(d.path)) |v| v.len else 0;
        out.* = .{ .kind = @backingInt(Kind.regular), .mode = 0o100644, .size = size };
        return 0;
    }

    fn statFn(ctx: ?*anyopaque, io: std.Io, path: []const u8, out: *Stat) i64 {
        _ = io;
        const self = mem(ctx);
        const v = self.files.get(path) orelse return -Errno.NOENT;
        out.* = .{ .kind = @backingInt(Kind.regular), .mode = 0o100644, .size = v.len };
        return 0;
    }

    fn getdentsFn(ctx: ?*anyopaque, io: std.Io, fd: i64, buf: []u8) i64 {
        _ = io;
        _ = fd;
        const self = mem(ctx);
        var off: usize = 0;
        var it = self.files.keyIterator();
        while (it.next()) |name| {
            const n = name.*;
            const reclen = std.mem.alignForward(usize, 19 + n.len + 1, 8);
            if (off + reclen > buf.len) break;
            const rec = buf[off..][0..reclen];
            @memset(rec, 0);
            std.mem.writeInt(u64, rec[0..8], 1, .little); // d_ino
            std.mem.writeInt(i64, rec[8..16], 0, .little); // d_off
            std.mem.writeInt(u16, rec[16..18], @intCast(reclen), .little);
            rec[18] = 0; // DT_UNKNOWN
            @memcpy(rec[19..][0..n.len], n);
            off += reclen;
        }
        return @intCast(off);
    }

    fn getcwdFn(ctx: ?*anyopaque, io: std.Io, buf: []u8) i64 {
        _ = io;
        const self = mem(ctx);
        const cwd = if (self.cwd.items.len == 0) "/" else self.cwd.items;
        if (buf.len < cwd.len) return -Errno.RANGE;
        @memcpy(buf[0..cwd.len], cwd);
        return @intCast(cwd.len);
    }

    fn chdirFn(ctx: ?*anyopaque, io: std.Io, path: []const u8) i64 {
        _ = io;
        const self = mem(ctx);
        self.cwd.clearRetainingCapacity();
        self.cwd.appendSlice(self.a, path) catch return -Errno.NOSPC;
        return 0;
    }

    fn mkdirFn(ctx: ?*anyopaque, io: std.Io, path: []const u8, mode: u32) i64 {
        _ = io;
        _ = mode;
        const self = mem(ctx);
        if (self.files.contains(path)) return -Errno.EXIST;
        const key = self.a.dupe(u8, path) catch return -Errno.NOSPC;
        self.files.put(key, &.{}) catch {
            self.a.free(key);
            return -Errno.NOSPC;
        };
        return 0;
    }

    fn unlinkFn(ctx: ?*anyopaque, io: std.Io, path: []const u8) i64 {
        _ = io;
        const self = mem(ctx);
        if (self.files.fetchRemove(path)) |e| {
            self.a.free(e.key);
            self.a.free(e.value);
            return 0;
        }
        return -Errno.NOENT;
    }

    fn renameFn(ctx: ?*anyopaque, io: std.Io, old: []const u8, new: []const u8) i64 {
        _ = io;
        const self = mem(ctx);
        const v = self.files.get(old) orelse return -Errno.NOENT;
        const dup = self.a.dupe(u8, v) catch return -Errno.NOSPC;
        if (self.files.fetchRemove(old)) |e| {
            self.a.free(e.key);
            self.a.free(e.value);
        }
        const key = self.a.dupe(u8, new) catch {
            self.a.free(dup);
            return -Errno.NOSPC;
        };
        self.files.put(key, dup) catch {
            self.a.free(key);
            self.a.free(dup);
            return -Errno.NOSPC;
        };
        return 0;
    }

    fn readlinkFn(ctx: ?*anyopaque, io: std.Io, path: []const u8, buf: []u8) i64 {
        _ = ctx;
        _ = io;
        _ = path;
        _ = buf;
        return -Errno.INVAL;
    }

    fn truncateFn(ctx: ?*anyopaque, io: std.Io, path: []const u8, len: u64) i64 {
        _ = io;
        const self = mem(ctx);
        return self.resize(path, len);
    }

    fn ftruncateFn(ctx: ?*anyopaque, io: std.Io, fd: i64, len: u64) i64 {
        _ = io;
        const self = mem(ctx);
        const d = self.fds.get(fd) orelse return -Errno.BADF;
        return self.resize(d.path, len);
    }

    fn accessFn(ctx: ?*anyopaque, io: std.Io, path: []const u8, mode: u32) i64 {
        _ = io;
        _ = mode;
        const self = mem(ctx);
        if (self.files.contains(path)) return 0;
        return -Errno.NOENT;
    }

    fn writeAt(self: *Memory, path: []const u8, off: u64, bytes: []const u8) ?usize {
        const v = self.files.getPtr(path) orelse return null;
        const at: usize = @intCast(off);
        const end = at + bytes.len;
        if (end > v.len) {
            const next = self.a.realloc(v.*, end) catch return null;
            @memset(next[v.len..], 0);
            v.* = next;
        }
        @memcpy(v.*[at..end], bytes);
        return bytes.len;
    }

    fn resize(self: *Memory, path: []const u8, len: u64) i64 {
        const v = self.files.getPtr(path) orelse return -Errno.NOENT;
        const n: usize = @intCast(len);
        const old = v.len;
        const next = self.a.realloc(v.*, n) catch return -Errno.NOSPC;
        if (n > old) @memset(next[old..], 0);
        v.* = next;
        return 0;
    }
};

test "fs memory service round-trips a request" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var mem = Memory.init(a);
    defer mem.deinit();

    const queue = try a.alloc(u8, pipe_size);
    defer a.free(queue);
    @memset(queue, 0);

    var server = try Server.init(mem.service(), queue);
    var client = try Client.init(queue);

    // Create a file, write to it, and read it back through the wire. The
    // server is driven one request at a time on this thread, so the client
    // uses `submit`/`tryAwait` rather than the blocking wrappers.
    {
        const body = ReqBody{ .tag = .mkdir, .data = .{ .mkdir = .{ .path = Path.init("/d").?, .mode = 0o755 } } };
        const r = try client.asker.submit(io, body);
        try server.serveOne(io);
        const resp = client.asker.tryAwait(r).?;
        try std.testing.expectEqual(@as(i64, 0), resp.result);
    }
    {
        const body = ReqBody{ .tag = .open, .data = .{ .open = .{ .path = Path.init("/d/f").?, .flags = O.CREAT | O.WRONLY } } };
        const rid = try client.asker.submit(io, body);
        try server.serveOne(io);
        const resp = client.asker.tryAwait(rid).?;
        try std.testing.expectEqual(@as(i64, 3), resp.result);
    }
    {
        const body = ReqBody{ .tag = .write, .data = .{ .write = .{ .fd = 3, .chunk = Chunk.init("hello").? } } };
        const rid = try client.asker.submit(io, body);
        try server.serveOne(io);
        const resp = client.asker.tryAwait(rid).?;
        try std.testing.expectEqual(@as(i64, 5), resp.result);
    }
    {
        const body = ReqBody{ .tag = .pread, .data = .{ .pread = .{ .fd = 3, .offset = 0, .len = 5 } } };
        const rid = try client.asker.submit(io, body);
        try server.serveOne(io);
        const resp = client.asker.tryAwait(rid).?;
        try std.testing.expectEqualStrings("hello", resp.slice());
    }
}
