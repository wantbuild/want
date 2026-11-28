//! socket is the socket service: a guest hands over a capability naming the
//! buffer to read or fill, and the server maps it and works through its own
//! address space.
//!
//! Requests travel over a two-lane `dev.Pipe` using the `AskProtocol`. A
//! request never carries an address: it carries a `Cap.Token` and a window
//! inside it, so the server can only touch memory the caller explicitly
//! granted through the capability server. The token is sealed for this service,
//! so mounting it is the whole authorization check, and the mount reply says
//! how far it reaches, which is what bounds the window.
//!
//! The server keeps a capability mounted between requests (`cache.zig`) so a
//! client that reuses a buffer pays for the mount once.

pub const std = @import("std");
pub const dev = @import("dev");
const Space = @import("mach").riscv64.Space(.sv48);
pub const svc = @import("root.zig");

const caps = svc.caps;
const cache = @import("cache.zig");

/// host_max is the longest peer host string a connect request carries.
pub const host_max = 128;

/// Connect is the `connect` payload: the peer host and port.
pub const Connect = extern struct {
    port: u16 = 0,
    host_len: u16 = 0,
    host: [host_max]u8 = @splat(0),
};

/// Transfer is the `send` and `recv` payload: the connection handle and the
/// window of the caller's buffer to read from or fill.
pub const Transfer = extern struct {
    handle: u64 = 0,
    /// cap names the caller's buffer, sealed for this service. A token naming
    /// the same pages is byte-identical every time, so a repeated grant is a
    /// cache hit.
    cap: caps.Cap.Token = @splat(0),
    /// off is where the window starts, measured from the capability's first
    /// page; len is how many bytes it covers.
    off: u64 = 0,
    len: u64 = 0,
    /// cap_len is how many bytes the caller says the capability covers. It is
    /// only a courtesy: the server refuses a request that claims a buffer it
    /// will not mount, and the mount reply is what actually bounds the window.
    cap_len: u64 = 0,
};

/// Tag names the socket operation a request asks for.
pub const Tag = enum(u32) {
    /// connect opens a stream to a host and returns its handle.
    connect,
    /// send writes the caller's bytes to the socket.
    send,
    /// recv fills the caller's bytes from the socket.
    recv,
    /// close shuts one handle's socket down.
    close,
    /// identify reports the identity a capability must be sealed for before
    /// this service can mount it.
    identify,
    /// A tag the peer invented: the server rejects it rather than trapping.
    _,
};

/// ReqBody is one socket request: each member is one operation's payload, and
/// the tag says which one is live.
pub const ReqBody = svc.WireUnion(extern union {
    connect: Connect,
    send: Transfer,
    recv: Transfer,
    close: u64,
    identify: void,
}, Tag);

/// WireError is the on-the-wire outcome: `OK` means the request succeeded.
pub const WireError = enum(u8) {
    OK = 0,
    /// The socket itself failed.
    Failed = 1,
    /// No such connection handle.
    NoHandle = 2,
    /// The caller asked to move more bytes than one request may carry, or
    /// claimed a buffer larger than the service will mount.
    TooLarge = 3,
    /// The window is not inside the capability.
    OutOfBounds = 4,
    /// The capability server would not mount the token.
    CapRejected = 5,
    /// A tag this build does not know.
    Unknown = 6,
    _,

    /// asError turns a wire code into the client's error set.
    pub fn asError(self: WireError) Error!void {
        return switch (self) {
            .OK => {},
            .NoHandle => error.NoHandle,
            .TooLarge => error.TooLarge,
            .OutOfBounds => error.OutOfBounds,
            .CapRejected => error.CapRejected,
            .Unknown => error.UnknownOp,
            // Including a code this build does not know.
            else => error.SocketFailed,
        };
    }
};

/// Error is what a client call reports besides the transport's own errors.
pub const Error = error{
    ConnectFailed,
    SendFailed,
    RecvFailed,
    CloseFailed,
    NoHandle,
    TooLarge,
    OutOfBounds,
    CapRejected,
    UnknownOp,
    SocketFailed,
};

/// RespBody reports the outcome: `net` for the operations that move bytes,
/// `identify` for the one that reports an identity.
pub const RespBody = extern union {
    pub const Net = extern struct {
        status: WireError = .OK,
        /// len is the bytes moved, or a fresh handle for `connect`.
        len: u64 = 0,
    };

    net: Net,
    identify: caps.Identity,
};

pub const proto = svc.AskProtocol(ReqBody, RespBody, false);

/// Request and Response are the wire messages this service speaks.
pub const Request = proto.Request;
pub const Response = proto.Response;

/// pipe_size is the byte footprint a socket pipe needs.
pub const pipe_size = proto.pipe_size;

/// serverPipe is the server's view of the pipe in `queue_mem`.
pub fn serverPipe(queue_mem: []const u8) dev.Pipe.InitError!dev.Pipe {
    return dev.Pipe.init(queue_mem, &proto.server_lanes);
}

pub const Handle = u64;

/// Client is the guest side. It turns a buffer into a capability the service
/// may mount, remembers the token for buffers it has used before, and asks over
/// the protocol `Service` it was given.
pub const Client = struct {
    /// pipe_config describes the queue memory this client's pipe needs.
    pub const pipe_config = proto.client_config;

    /// max_grants bounds the tokens kept for reuse. A program that sends from
    /// the same few buffers stays inside it; one that rotates through more
    /// buffers re-grants, which costs one mint_space and one transfer.
    const max_grants = 8;

    /// Grant is a minted capability for a buffer: the page base it starts at,
    /// how many pages it covers, and the token sealed for the service.
    const Grant = struct {
        base: u64 = 0,
        pages: u64 = 0,
        tok: caps.Cap.Token = @splat(0),
        used: bool = false,
        last_used: u64 = 0,
    };

    transport: proto.Service,
    /// caps is how a buffer becomes a capability: mint_space in this address space,
    /// then transfer it to the service's identity.
    caps: *caps.Client,
    /// dest is the service's identity, asked for once.
    dest: caps.Identity = 0,
    grants: [max_grants]Grant = @splat(.{}),
    grant_tick: u64 = 0,

    /// init wraps a transport and the capability client the buffers are granted
    /// through.
    pub fn init(transport: proto.Service, caps_client: *caps.Client) Client {
        return .{ .transport = transport, .caps = caps_client };
    }

    /// service returns a `Service` implemented by this client: every call is
    /// forwarded over the pipe to the server's implementation.
    pub fn service(self: *Client) Service {
        return .init(self, &client_vtable);
    }

    const client_vtable = Service.VTable{ .connect = connectThrough, .send = sendThrough, .recv = recvThrough, .close = closeThrough };

    fn connectThrough(userdata: ?*anyopaque, io: std.Io, host: []const u8, port: u16) ServiceError!Handle {
        const self: *Client = @ptrCast(@alignCast(userdata.?));
        return self.connect(io, host, port) catch error.Failed;
    }

    fn sendThrough(userdata: ?*anyopaque, io: std.Io, handle: Handle, bytes: []const u8) ServiceError!usize {
        const self: *Client = @ptrCast(@alignCast(userdata.?));
        return self.send(io, handle, bytes) catch error.Failed;
    }

    fn recvThrough(userdata: ?*anyopaque, io: std.Io, handle: Handle, buf: []u8) ServiceError!usize {
        const self: *Client = @ptrCast(@alignCast(userdata.?));
        return self.recv(io, handle, buf) catch error.Failed;
    }

    fn closeThrough(userdata: ?*anyopaque, io: std.Io, handle: Handle) ServiceError!void {
        const self: *Client = @ptrCast(@alignCast(userdata.?));
        return self.close(io, handle) catch error.Failed;
    }

    /// deinit releases the transport behind the service.
    pub fn deinit(self: *Client, io: std.Io) void {
        self.transport.deinit(io);
    }

    /// identify returns the identity this service's capabilities must be
    /// sealed for, asking the service once and remembering it.
    pub fn identify(self: *Client, io: std.Io) !caps.Identity {
        if (self.dest != 0) return self.dest;
        const r = try self.transport.ask(io, .{ .tag = .identify, .data = .{ .identify = {} } });
        self.dest = r.identify;
        return self.dest;
    }

    /// connect opens a connection to `host:port`; `host` is an IP literal.
    pub fn connect(self: *Client, io: std.Io, host: []const u8, port: u16) !u64 {
        if (host.len > host_max) return error.ConnectFailed;
        var payload = Connect{ .port = port, .host_len = @intCast(host.len) };
        @memcpy(payload.host[0..host.len], host);
        const r = try self.transport.ask(io, .{ .tag = .connect, .data = .{ .connect = payload } });
        try r.net.status.asError();
        return r.net.len;
    }

    /// send sends `buf`, a slice of this client's address space. The server
    /// reads it through a capability naming the pages behind it.
    pub fn send(self: *Client, io: std.Io, handle: u64, buf: []const u8) !usize {
        const moved = try self.transfer(io, .send, handle, buf);
        if (moved != buf.len) return error.SendFailed;
        return moved;
    }

    /// recv fills `buf`, a slice of this client's address space, from the
    /// connection. The server writes through a capability naming those pages.
    pub fn recv(self: *Client, io: std.Io, handle: u64, buf: []u8) !usize {
        return self.transfer(io, .recv, handle, buf);
    }

    /// close closes the connection with the given handle.
    pub fn close(self: *Client, io: std.Io, handle: u64) !void {
        const r = try self.transport.ask(io, .{ .tag = .close, .data = .{ .close = handle } });
        try r.net.status.asError();
    }

    fn transfer(self: *Client, io: std.Io, tag: Tag, handle: u64, buf: []const u8) !usize {
        const g = try self.grant(io, buf);
        const payload = Transfer{
            .handle = handle,
            .cap = g.tok,
            .off = @intFromPtr(buf.ptr) - g.base,
            .len = buf.len,
            .cap_len = g.pages * Space.PAGE_BYTES,
        };
        const body: ReqBody = switch (tag) {
            .send => .{ .tag = .send, .data = .{ .send = payload } },
            .recv => .{ .tag = .recv, .data = .{ .recv = payload } },
            else => unreachable,
        };
        const r = try self.transport.ask(io, body);
        try r.net.status.asError();
        return @intCast(r.net.len);
    }

    /// grant returns a token for the pages covering `buf`, minting and
    /// transferring it the first time and reusing it after that.
    fn grant(self: *Client, io: std.Io, buf: []const u8) !Grant {
        const base = alignBack(@intFromPtr(buf.ptr));
        const pages = (parseOffset(@intFromPtr(buf.ptr)) + buf.len + Space.PAGE_BYTES - 1) / Space.PAGE_BYTES;

        self.grant_tick += 1;
        for (&self.grants) |*g| {
            if (g.used and g.base == base and g.pages == pages) {
                g.last_used = self.grant_tick;
                return g.*;
            }
        }

        // The pages are named in this address space and sealed for the
        // service, which is the only identity that has to be able to open them.
        const dest = try self.identify(io);
        const mine = try self.caps.mint_space(io, base, pages * Space.PAGE_BYTES);
        const tok = try self.caps.transfer(io, mine, dest);

        const slot = self.grantSlot();
        self.grants[slot] = .{
            .base = base,
            .pages = pages,
            .tok = tok,
            .used = true,
            .last_used = self.grant_tick,
        };
        return self.grants[slot];
    }

    /// grantSlot is the grant to reuse: a free one, or the least recently used.
    fn grantSlot(self: *Client) usize {
        var pick: usize = 0;
        for (self.grants, 0..) |g, i| {
            if (!g.used) return i;
            if (g.last_used < self.grants[pick].last_used) pick = i;
        }
        return pick;
    }

    fn alignBack(addr: u64) u64 {
        return addr & ~(Space.PAGE_BYTES - 1);
    }

    fn parseOffset(addr: u64) u64 {
        return addr - alignBack(addr);
    }
};

/// ServiceError is what the network backend can report.
pub const ServiceError = error{ Failed, NoHandle };

/// Service is the trusted side's network: it opens connections and moves bytes
/// over them. The server keeps the pipe and the capability mounts; the Service
/// keeps the sockets and their handles.
pub const Service = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// connect opens a stream to `host:port` and returns its handle.
        connect: *const fn (userdata: ?*anyopaque, io: std.Io, host: []const u8, port: u16) ServiceError!Handle,
        /// send writes `bytes` to the connection named by `handle`.
        send: *const fn (userdata: ?*anyopaque, io: std.Io, handle: Handle, bytes: []const u8) ServiceError!usize,
        /// recv fills `buf` from the connection named by `handle`.
        recv: *const fn (userdata: ?*anyopaque, io: std.Io, handle: Handle, buf: []u8) ServiceError!usize,
        /// close shuts one handle's socket down.
        close: *const fn (userdata: ?*anyopaque, io: std.Io, handle: Handle) ServiceError!void,
    };

    /// init erases a concrete network and its context.
    pub fn init(userdata: ?*anyopaque, vtable: *const VTable) Service {
        return .{ .userdata = userdata, .vtable = vtable };
    }

    pub fn connect(self: Service, io: std.Io, host: []const u8, port: u16) ServiceError!Handle {
        return self.vtable.connect(self.userdata, io, host, port);
    }

    pub fn send(self: Service, io: std.Io, handle: Handle, bytes: []const u8) ServiceError!usize {
        return self.vtable.send(self.userdata, io, handle, bytes);
    }

    pub fn recv(self: Service, io: std.Io, handle: Handle, buf: []u8) ServiceError!usize {
        return self.vtable.recv(self.userdata, io, handle, buf);
    }

    pub fn close(self: Service, io: std.Io, handle: Handle) ServiceError!void {
        return self.vtable.close(self.userdata, io, handle);
    }
};

/// Network is the default `Service`: real `std.Io.net` streams, with the
/// handles handed to the client.
pub const Network = struct {
    a: std.mem.Allocator,
    conns: std.AutoHashMap(Handle, std.Io.net.Stream),
    next_handle: Handle = 1,

    pub fn init(a: std.mem.Allocator) Network {
        return .{ .a = a, .conns = std.AutoHashMap(Handle, std.Io.net.Stream).init(a) };
    }

    pub fn deinit(self: *Network, io: std.Io) void {
        var it = self.conns.valueIterator();
        while (it.next()) |stream| stream.close(io);
        self.conns.deinit();
        self.* = undefined;
    }

    /// service erases this network for a `Server`.
    pub fn service(self: *Network) Service {
        return .init(self, &vtable);
    }

    const vtable = Service.VTable{ .connect = connectFn, .send = sendFn, .recv = recvFn, .close = closeFn };

    fn connectFn(userdata: ?*anyopaque, io: std.Io, host: []const u8, port: u16) ServiceError!Handle {
        const self: *Network = @ptrCast(@alignCast(userdata.?));
        const address = std.Io.net.IpAddress.parse(host, port) catch return error.Failed;
        const stream = address.connect(io, .{ .mode = .stream }) catch return error.Failed;
        const h = self.next_handle;
        self.next_handle += 1;
        self.conns.put(h, stream) catch {
            stream.close(io);
            return error.Failed;
        };
        return h;
    }

    fn sendFn(userdata: ?*anyopaque, io: std.Io, handle: Handle, bytes: []const u8) ServiceError!usize {
        const self: *Network = @ptrCast(@alignCast(userdata.?));
        const stream = self.conns.getPtr(handle) orelse return error.NoHandle;
        var wbuf: [1024]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        w.interface.writeAll(bytes) catch return error.Failed;
        w.interface.flush() catch return error.Failed;
        return bytes.len;
    }

    fn recvFn(userdata: ?*anyopaque, io: std.Io, handle: Handle, buf: []u8) ServiceError!usize {
        const self: *Network = @ptrCast(@alignCast(userdata.?));
        const stream = self.conns.getPtr(handle) orelse return error.NoHandle;
        var rbuf: [1024]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        return reader.interface.readSliceShort(buf) catch return error.Failed;
    }

    fn closeFn(userdata: ?*anyopaque, io: std.Io, handle: Handle) ServiceError!void {
        const self: *Network = @ptrCast(@alignCast(userdata.?));
        const kv = self.conns.fetchRemove(handle) orelse return error.NoHandle;
        kv.value.close(io);
    }
};

/// Server is the trusted side: it owns an address space of its own, mounts the
/// caller's capabilities into it, and works through that. It never needs the
/// caller's space, and it never reads a token.
pub const Server = struct {
    /// pipe_config describes the queue memory this server's pipe needs.
    pub const pipe_config = proto.server_config;

    /// Config sizes the service.
    pub const Config = struct {
        /// max_transfer is the most bytes one request may move or mount.
        max_transfer: u64 = 16 * Space.PAGE_BYTES,
        /// cache_entries is how many capabilities stay mounted between calls.
        cache_entries: usize = 4,
    };

    a: std.mem.Allocator,
    /// service is the network the connections live on.
    service: Service,
    /// caps speaks to the capability server that owns `space`, and is the
    /// identity this service publishes: tokens are sealed for it.
    caps: *caps.Client,
    /// space is the service's own address space: only the cache's mounts live
    /// in it. The caller owns it (the capability server that mounts for this
    /// service holds the same one) and keeps it alive as long as the server.
    space: *Space,
    mount_cache: cache.Cache,
    config: Config,
    pipe: dev.Pipe,
    asker: proto.Server,
    /// io is set by `serveOne` so the handler can reach the network and the
    /// capability client.
    io: std.Io = undefined,
    identity: ?caps.Identity = null,

    /// init returns a Server for the pipe in `queue_mem`. `service` is the
    /// network the connections live on, and `space` is the address space the
    /// server mounts into; the caller keeps both alive. Nothing the server
    /// holds points back at itself, so it can be built and returned by value.
    pub fn init(
        a: std.mem.Allocator,
        service: Service,
        cap_client: *caps.Client,
        space: *Space,
        config: Config,
        queue_mem: []const u8,
    ) !Server {
        // The mounts start well clear of anything a real address space uses:
        // this space holds nothing but them.
        const base: u64 = 0x8000_0000_0000;
        const pipe = try dev.Pipe.init(queue_mem, &proto.server_lanes);
        return .{
            .a = a,
            .service = service,
            .caps = cap_client,
            .space = space,
            .mount_cache = try cache.Cache.init(a, cap_client, base, .{ .entries = config.cache_entries }),
            .config = config,
            .pipe = pipe,
            .asker = .init(pipe),
        };
    }

    /// deinit unmounts what is still cached and releases the space. The
    /// connections belong to the `Service`, which its owner releases.
    pub fn deinit(self: *Server, io: std.Io) void {
        self.mount_cache.deinit(io);
        self.* = undefined;
    }

    /// serveOne blocks for one request and applies it.
    pub fn serveOne(self: *Server, io: std.Io) !void {
        self.io = io;
        return self.asker.serveOne(io, self, handle);
    }

    fn handle(ctx: *anyopaque, req_id: u64, req: ReqBody) ?RespBody {
        _ = req_id;
        const self: *Server = @ptrCast(@alignCast(ctx));
        return switch (req.tag) {
            .connect => self.connect(req.data.connect),
            .send => self.send(req.data.send),
            .recv => self.recv(req.data.recv),
            .close => self.close(req.data.close),
            .identify => .{ .identify = self.identify() },
            else => .{ .net = .{ .status = .Unknown } },
        };
    }

    /// identify is the identity a client must seal its capabilities for: this
    /// service's, as the capability server sees it.
    fn identify(self: *Server) caps.Identity {
        if (self.identity) |id| return id;
        const who = self.caps.whoami(self.io) catch return 0;
        self.identity = who.id;
        return who.id;
    }

    fn connect(self: *Server, req: Connect) RespBody {
        const host = req.host[0..req.host_len];
        const h = self.service.connect(self.io, host, req.port) catch return failed();
        return .{ .net = .{ .len = h } };
    }

    fn send(self: *Server, req: Transfer) RespBody {
        const mounted = switch (self.region(req)) {
            .region => |r| r,
            .reject => |code| return status(code),
        };

        // The bytes are read through the mount, a page at a time: the space is
        // the only way the server names the caller's memory.
        var buf: [Space.PAGE_BYTES]u8 = undefined;
        var done: u64 = 0;
        while (done < req.len) {
            const n: usize = @intCast(@min(buf.len, req.len - done));
            self.space.copyOut(buf[0..n], mounted.at + req.off + done) catch return failed();
            _ = self.service.send(self.io, req.handle, buf[0..n]) catch |err| return status(switch (err) {
                error.NoHandle => .NoHandle,
                error.Failed => .Failed,
            });
            done += n;
        }
        return .{ .net = .{ .len = req.len } };
    }

    fn recv(self: *Server, req: Transfer) RespBody {
        const mounted = switch (self.region(req)) {
            .region => |r| r,
            .reject => |code| return status(code),
        };

        var buf: [Space.PAGE_BYTES]u8 = undefined;
        var done: u64 = 0;
        while (done < req.len) {
            const n: usize = @intCast(@min(buf.len, req.len - done));
            const got = self.service.recv(self.io, req.handle, buf[0..n]) catch |err| return status(switch (err) {
                error.NoHandle => .NoHandle,
                error.Failed => .Failed,
            });
            if (got == 0) break;
            self.space.copyIn(mounted.at + req.off + done, buf[0..got]) catch return failed();
            done += got;
            if (got < n) break; // nothing more is available right now
        }
        return .{ .net = .{ .len = done } };
    }

    fn close(self: *Server, h: u64) RespBody {
        self.service.close(self.io, h) catch |err| return status(switch (err) {
            error.NoHandle => .NoHandle,
            error.Failed => .Failed,
        });
        return .{ .net = .{} };
    }

    /// region mounts the request's capability, if it is not mounted already, and
    /// checks that the requested window lies inside it. On failure it returns
    /// the wire code to report.
    fn region(self: *Server, req: Transfer) union(enum) { region: cache.Region, reject: WireError } {
        // The courtesy bound comes first: it stops a request from making the
        // service mount a huge capability just to move a few bytes.
        if (req.len > self.config.max_transfer or req.cap_len > self.config.max_transfer) return .{ .reject = .TooLarge };
        const r = self.mount_cache.get(self.io, req.cap) catch return .{ .reject = .CapRejected };
        // The mount reply is the authority, not the caller's claim.
        const end = std.math.add(u64, req.off, req.len) catch return .{ .reject = .OutOfBounds };
        if (end > r.len) return .{ .reject = .OutOfBounds };
        return .{ .region = r };
    }

    fn failed() RespBody {
        return status(.Failed);
    }

    fn status(code: WireError) RespBody {
        return .{ .net = .{ .status = code } };
    }
};
