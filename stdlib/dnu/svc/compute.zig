//! Compute is the dynamic-compute service: a guest asks for compute and gets a
//! capability naming a time slice, and can hand the capability back when done.
//!
//! The service owns no schedule and no clock. It asks its environment through a
//! `Handler`: the environment picks a core, carves a slice out of it, and mints
//! the capability that names it. So `alloc` mints (through the handler) a
//! time-slice capability, and `free` returns it. One call names a slice on one
//! core; the environment may answer a later call from another core.

const std = @import("std");
const dev = @import("dnu/dev");
const svc = @import("root.zig");

/// Tag names the Compute operation a request asks for.
pub const Tag = enum(u32) {
    /// alloc asks for `compute` on a single core.
    alloc,
    /// free returns the capability naming the time slice.
    free,
    /// A tag the peer invented: the server rejects it rather than trapping.
    _,
};

/// ReqBody is the Compute request: each member is one operation's payload, and
/// the tag says which one is live.
pub const ReqBody = svc.WireUnion(extern union {
    alloc: extern struct { compute: u32 },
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

/// pipe_size is the byte footprint a Compute pipe needs; the caller maps or
/// reserves that many bytes at the pipe address.
pub const pipe_size = proto.pipe_size;

/// serverPipe is the server's view of the pipe in `queue_mem`.
pub fn serverPipe(queue_mem: []const u8) dev.Pipe.InitError!dev.Pipe {
    return dev.Pipe.init(queue_mem, &proto.server_lanes);
}

/// Client implements the guest side of Compute. It asks over the protocol
/// `Service` it was given, so it works over any transport.
pub const Client = struct {
    /// pipe_config describes the queue memory this client's pipe needs.
    pub const pipe_config = proto.client_config;

    transport: proto.Service,

    /// init wraps a transport for the Compute protocol.
    pub fn init(transport: proto.Service) Client {
        return .{ .transport = transport };
    }

    /// service returns a `Service` implemented by this client: every call is
    /// forwarded over the pipe to the server's implementation.
    pub fn service(self: *Client) Service {
        return .init(self, &client_vtable);
    }

    const client_vtable = Service.VTable{ .alloc = allocThrough, .free = freeThrough };

    fn allocThrough(userdata: ?*anyopaque, io: std.Io, compute: u32) Error!svc.Cap.Token {
        const self: *Client = @ptrCast(@alignCast(userdata.?));
        return self.alloc(io, compute) catch error.AllocFailed;
    }

    fn freeThrough(userdata: ?*anyopaque, io: std.Io, tok: svc.Cap.Token) Error!void {
        const self: *Client = @ptrCast(@alignCast(userdata.?));
        return self.free(io, tok) catch error.FreeFailed;
    }

    /// deinit releases the transport behind the service.
    pub fn deinit(self: *Client, io: std.Io) void {
        self.transport.deinit(io);
    }

    /// alloc asks for `compute` and returns the capability naming the time
    /// slice it got. One call names one core; a later call may get a slice on
    /// another core.
    pub fn alloc(self: *Client, io: std.Io, compute: u32) !svc.Cap.Token {
        const r = try self.transport.ask(io, .{
            .tag = .alloc,
            .data = .{ .alloc = .{ .compute = compute } },
        });
        if (r.alloc.err != 0) return error.AllocFailed;
        return r.alloc.payload;
    }

    /// free returns `tok` to the service.
    pub fn free(self: *Client, io: std.Io, tok: svc.Cap.Token) !void {
        const r = try self.transport.ask(io, .{ .tag = .free, .data = .{ .free = .{ .tok = tok } } });
        if (r.alloc.err != 0) return error.FreeFailed;
    }
};

/// Error is what the environment can report for an allocation or release.
pub const Error = error{ AllocFailed, FreeFailed, OutOfMemory };

/// Service is the environment's side of the compute service: what the server
/// calls for an operation that needs state it does not have. The server keeps
/// only the pipe; the Service keeps the schedule and the capabilities.
pub const Service = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// alloc gives `compute` on a single core and returns a capability
        /// naming the time slice. One call names one core; a later call may
        /// name another. A remote implementation ignores `io` and forwards the
        /// request.
        alloc: *const fn (userdata: ?*anyopaque, io: std.Io, compute: u32) Error!svc.Cap.Token,
        /// free releases a capability `alloc` handed out.
        free: *const fn (userdata: ?*anyopaque, io: std.Io, tok: svc.Cap.Token) Error!void,
    };

    /// init erases a concrete service and its context.
    pub fn init(userdata: ?*anyopaque, vtable: *const VTable) Service {
        return .{ .userdata = userdata, .vtable = vtable };
    }

    pub fn alloc(self: Service, io: std.Io, compute: u32) Error!svc.Cap.Token {
        return self.vtable.alloc(self.userdata, io, compute);
    }

    pub fn free(self: Service, io: std.Io, tok: svc.Cap.Token) Error!void {
        return self.vtable.free(self.userdata, io, tok);
    }
};

/// Server implements the trusted side of Compute. It has no schedule of its
/// own: every request goes to its `service`, which owns the cores and mints the
/// capabilities that name their slices.
pub const Server = struct {
    /// pipe_config describes the queue memory this server's pipe needs.
    pub const pipe_config = proto.server_config;

    /// service is the environment's compute allocator. The server keeps only
    /// the pipe; the service keeps the schedule.
    service: Service,
    pipe: dev.Pipe,
    /// asker synchronizes access to the pipe. It holds no context of its own,
    /// so it can be built in `init` even though the Server is returned by value.
    asker: proto.Server,
    /// io is set by `serveOne` so the handler can pass it to the service.
    io: std.Io = undefined,

    /// init returns a Server for the pipe in `queue_mem`. Every allocation and
    /// release goes to `service`.
    pub fn init(queue_mem: []const u8, service: Service) dev.Pipe.InitError!Server {
        const pipe = try dev.Pipe.init(queue_mem, &proto.server_lanes);
        return .{ .service = service, .pipe = pipe, .asker = .init(pipe) };
    }

    /// serveOne blocks for one request and applies it.
    pub fn serveOne(self: *Server, io: std.Io) !void {
        self.io = io;
        return self.asker.serveOne(io, self, handle);
    }

    /// alloc gives `compute` on one core and returns the time-slice capability
    /// the service minted for it.
    pub fn alloc(self: *Server, io: std.Io, compute: u32) Error!svc.Cap.Token {
        return self.service.alloc(io, compute);
    }

    /// free returns `tok` to the service.
    pub fn free(self: *Server, io: std.Io, tok: svc.Cap.Token) Error!void {
        return self.service.free(io, tok);
    }

    fn handle(ctx: *anyopaque, req_id: u64, req: ReqBody) ?RespBody {
        _ = req_id;
        const self: *Server = @ptrCast(@alignCast(ctx));
        switch (req.tag) {
            .alloc => {
                const tok = self.alloc(self.io, req.data.alloc.compute) catch
                    return .{ .alloc = .{ .payload = @splat(0), .err = 1 } };
                return .{ .alloc = .{ .payload = tok, .err = 0 } };
            },
            .free => {
                self.free(self.io, req.data.free.tok) catch
                    return .{ .alloc = .{ .payload = @splat(0), .err = 1 } };
                return .{ .alloc = .{ .payload = @splat(0), .err = 0 } };
            },
            else => return .{ .alloc = .{ .payload = @splat(0), .err = 1 } },
        }
    }
};

export fn Main() void {}
