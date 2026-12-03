//! DynMem is the dynamic-memory service: a guest asks for memory and gets a
//! capability naming it, and can hand the capability back when done.
//!
//! The service owns no address space. It hands every allocation to a `Service`
//! implementation, which backs the pages with real memory and mints the
//! capability through whichever capability server owns that memory. A server
//! that runs as the owner of its own space needs no staging at all: it mints
//! directly over the pages it already holds.

pub const std = @import("std");
pub const dev = @import("dnu/dev");
const Space = @import("dnu/mach").Space;
pub const svc = @import("root.zig");

/// Tag names the DynMem operation a request asks for.
pub const Tag = enum(u32) {
    /// alloc asks for `num_pages` pages.
    alloc,
    /// free returns the capability naming them.
    free,
    /// A tag the peer invented: the server rejects it rather than trapping.
    _,
};

/// ReqBody is the DynMem request: each member is one operation's payload, and
/// the tag says which one is live.
pub const ReqBody = svc.WireUnion(extern union {
    alloc: extern struct { num_pages: u64 },
    free: extern struct { tok: svc.Cap.Token },
}, Tag);

/// RespBody carries the reply: a capability for `alloc`, nothing for `free`.
pub const RespBody = extern union {
    pub const Alloc = svc.Fallible(svc.Cap.Token, u64);

    alloc: Alloc,
};

pub const proto = svc.AskProtocol(ReqBody, RespBody, false);

/// Request and Response are the wire messages this service speaks.
pub const Request = proto.Request;
pub const Response = proto.Response;

/// pipe_size is the byte footprint a DynMem pipe needs; the caller maps or
/// reserves that many bytes at the pipe address.
pub const pipe_size = proto.pipe_size;

/// serverPipe is the server's view of the pipe in `queue_mem`.
pub fn serverPipe(queue_mem: []const u8) dev.Pipe.InitError!dev.Pipe {
    return dev.Pipe.init(queue_mem, &proto.server_lanes);
}

/// Service is the trusted side's memory: the piece that actually backs an
/// allocation and mints a capability for it. The server is transport; the
/// Service is policy. It is the same shape as every other handler interface in
/// the service layer: an erased context and a table of function pointers.
pub const Service = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// alloc backs `pages` pages with real, zeroed, page-aligned memory and
        /// returns a capability naming them, sealed so the client can mount
        /// them into any address space. A remote implementation ignores `io`
        /// and forwards the request.
        alloc: *const fn (ctx: *anyopaque, io: std.Io, pages: u64) anyerror!svc.Cap.Token,
        /// free releases the memory named by `tok`.
        free: *const fn (ctx: *anyopaque, io: std.Io, tok: svc.Cap.Token) void,
    };

    pub fn alloc(self: Service, io: std.Io, pages: u64) anyerror!svc.Cap.Token {
        return self.vtable.alloc(self.ctx, io, pages);
    }

    pub fn free(self: Service, io: std.Io, tok: svc.Cap.Token) void {
        self.vtable.free(self.ctx, io, tok);
    }
};

/// Client implements the guest side of DynMem. It asks over the protocol
/// `Service` it was given, so it works over any transport.
pub const Client = struct {
    /// pipe_config describes the queue memory this client's pipe needs.
    pub const pipe_config = proto.client_config;

    transport: proto.Service,

    /// init wraps a transport for the DynMem protocol.
    pub fn init(transport: proto.Service) Client {
        return .{ .transport = transport };
    }

    /// service returns a `Service` implemented by this client: every call is
    /// forwarded over the pipe to the server's implementation.
    pub fn service(self: *Client) Service {
        return .{ .ctx = self, .vtable = &client_vtable };
    }

    const client_vtable = Service.VTable{ .alloc = allocThrough, .free = freeThrough };

    fn allocThrough(ctx: *anyopaque, io: std.Io, pages: u64) anyerror!svc.Cap.Token {
        const self: *Client = @ptrCast(@alignCast(ctx));
        return self.alloc(io, pages);
    }

    fn freeThrough(ctx: *anyopaque, io: std.Io, tok: svc.Cap.Token) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        self.free(io, tok) catch {};
    }

    /// deinit releases the transport behind the service.
    pub fn deinit(self: *Client, io: std.Io) void {
        self.transport.deinit(io);
    }

    /// alloc asks for a capability over `num_pages` pages. The capability names
    /// a length, not an address: the caller mounts it wherever it likes through
    /// its capability client.
    pub fn alloc(self: *Client, io: std.Io, num_pages: u64) !svc.Cap.Token {
        const r = try self.transport.ask(io, .{
            .tag = .alloc,
            .data = .{ .alloc = .{ .num_pages = num_pages } },
        });
        if (r.alloc.err != 0) return error.AllocFailed;
        return r.alloc.payload;
    }

    /// free returns `tok` to the service.
    pub fn free(self: *Client, io: std.Io, tok: svc.Cap.Token) !void {
        _ = try self.transport.ask(io, .{ .tag = .free, .data = .{ .free = .{ .tok = tok } } });
    }
};

/// Server implements the trusted side of DynMem. It speaks the pipe protocol
/// and delegates every allocation to its `Service`.
pub const Server = struct {
    /// pipe_config describes the queue memory this server's pipe needs.
    pub const pipe_config = proto.server_config;

    a: std.mem.Allocator,
    service: Service,
    /// allocs is every capability handed out and not yet freed. It is the
    /// server's ledger, so `deinit` can return the rest and a caller can see
    /// how many the client still holds.
    allocs: std.AutoHashMap(svc.Cap.Token, void),
    pipe: dev.Pipe,
    /// asker synchronizes access to the pipe. It holds no context of its own,
    /// so it can be built in `init` even though the Server is returned by value.
    asker: proto.Server,
    /// io is set by `serveOne` so the handler can pass it to the service.
    io: std.Io = undefined,

    /// init returns a Server for the pipe in `queue_mem`, backing allocations
    /// with `service`.
    pub fn init(a: std.mem.Allocator, service: Service, queue_mem: []const u8) dev.Pipe.InitError!Server {
        const pipe = try dev.Pipe.init(queue_mem, &proto.server_lanes);
        return .{
            .a = a,
            .service = service,
            .allocs = std.AutoHashMap(svc.Cap.Token, void).init(a),
            .pipe = pipe,
            .asker = .init(pipe),
        };
    }

    /// deinit returns every capability still outstanding and releases the
    /// ledger.
    pub fn deinit(self: *Server) void {
        var it = self.allocs.keyIterator();
        while (it.next()) |tok| self.service.free(self.io, tok.*);
        self.allocs.deinit();
    }

    /// serveOne blocks for one request and applies it.
    pub fn serveOne(self: *Server, io: std.Io) !void {
        self.io = io;
        return self.asker.serveOne(io, self, handle);
    }

    fn handle(ctx: *anyopaque, req_id: u64, req: ReqBody) ?RespBody {
        _ = req_id;
        const self: *Server = @ptrCast(@alignCast(ctx));
        switch (req.tag) {
            .alloc => {
                const tok = self.service.alloc(self.io, req.data.alloc.num_pages) catch
                    return .{ .alloc = .{ .payload = @splat(0), .err = 1 } };
                self.allocs.put(tok, {}) catch {
                    self.service.free(self.io, tok);
                    return .{ .alloc = .{ .payload = @splat(0), .err = 1 } };
                };
                return .{ .alloc = .{ .payload = tok, .err = 0 } };
            },
            .free => {
                if (self.allocs.remove(req.data.free.tok)) self.service.free(self.io, req.data.free.tok);
                return .{ .alloc = .{ .payload = @splat(0), .err = 0 } };
            },
            else => return .{ .alloc = .{ .payload = @splat(0), .err = 1 } },
        }
    }
};

/// Pool is one page-aligned host allocation handed out by `SpaceService`, plus
/// the address it is staged at in the service's own space.
const Pool = struct {
    buf: []align(Space.PAGE_BYTES) u8,
    reg: Space.Region,
};

/// staging_base is where the first pool is staged in a `SpaceService`'s space.
/// It holds nothing else, so any free address does.
const staging_base: u64 = 0x7000_0000_0000;

/// SpaceService is the emulator-side `Service`: it stages each pool in a
/// `Space` of the caller's and mints through a capability client. The
/// kernel path does not use it; a service that owns its own memory mints
/// directly and needs no staging space.
pub const SpaceService = struct {
    a: std.mem.Allocator,
    caps: *svc.cap.Client,
    space: *Space,
    io: std.Io,
    /// next is the staging address the next pool lands at.
    next: u64 = staging_base,
    pools: std.AutoHashMap(svc.Cap.Token, Pool),

    /// init returns a `SpaceService` using `space` for staging and `caps` to
    /// mint. The caller keeps both alive as long as the service.
    pub fn init(a: std.mem.Allocator, caps: *svc.cap.Client, space: *Space, io: std.Io) SpaceService {
        return .{
            .a = a,
            .caps = caps,
            .space = space,
            .io = io,
            .pools = std.AutoHashMap(svc.Cap.Token, Pool).init(a),
        };
    }

    /// deinit releases every pool still staged and the table.
    pub fn deinit(self: *SpaceService) void {
        var it = self.pools.valueIterator();
        while (it.next()) |pool| {
            self.space.unmount(pool.reg.start(), pool.reg.bytes()) catch {};
            self.a.free(pool.buf);
        }
        self.pools.deinit();
    }

    /// service erases this implementation for a `Server`.
    pub fn service(self: *SpaceService) Service {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = Service.VTable{ .alloc = allocFn, .free = freeFn };

    fn allocFn(ctx: *anyopaque, io: std.Io, pages: u64) anyerror!svc.Cap.Token {
        _ = io;
        const self: *SpaceService = @ptrCast(@alignCast(ctx));
        const bytes = std.math.mul(u64, pages, Space.PAGE_BYTES) catch return error.OutOfMemory;
        // The pool must be page-aligned: a capability names whole pages, and a
        // canonical address is that page's start.
        const buf = try self.a.alignedAlloc(u8, .fromByteUnits(Space.PAGE_BYTES), @intCast(bytes));
        errdefer self.a.free(buf);
        @memset(buf, 0);

        // Stage the pool in this service's own space, so `mint_space` can
        // resolve the address it is given to the hardware pages behind it.
        const at = self.next;
        const reg = try Space.Region.init(at, pages);
        try self.space.mount(at, @intFromPtr(buf.ptr), bytes);
        errdefer self.space.unmount(at, bytes) catch {};

        const tok = try self.caps.mint_space(self.io, at, bytes);
        errdefer _ = self.pools.remove(tok);
        try self.pools.put(tok, .{ .buf = buf, .reg = reg });
        self.next += bytes;
        return tok;
    }

    fn freeFn(ctx: *anyopaque, io: std.Io, tok: svc.Cap.Token) void {
        _ = io;
        const self: *SpaceService = @ptrCast(@alignCast(ctx));
        if (self.pools.fetchRemove(tok)) |kv| {
            self.space.unmount(kv.value.reg.start(), kv.value.reg.bytes()) catch {};
            self.a.free(kv.value.buf);
        }
    }
};
