//! devio is the device-I/O service: capability-gated device lines in both
//! directions. An IRQ capability names a device -> guest line and may be bound
//! to a guest wake word. A doorbell capability names a guest -> device line and
//! may be notified (or watched by a device-side server).
//!
//! All operations carry sealed capability tokens, so the server holds the
//! capability secret and only passes the plaintext line to the kernel's
//! `Service`. Register access itself is not here: MMIO frames are hardware
//! frame capabilities mapped through the page-table/launcher path.

const std = @import("std");
const dev = @import("dnu/dev");

const WireUnion = @import("root.zig").WireUnion;
const Fallible = @import("root.zig").Fallible;
const AskProtocol = @import("root.zig").AskProtocol;
const cap = @import("cap.zig");
const Cap = cap.Cap;
const Token = Cap.Token;

/// LineKind distinguishes the two directions a device line can carry.
pub const LineKind = enum(u8) {
    irq = 0,
    doorbell = 1,
    _,
};

/// Line is the plaintext a line capability names.
pub const Line = struct {
    kind: LineKind = .irq,
    line: u32 = 0,
};

/// LineInfo is what `peek` reports about a line capability.
pub const LineInfo = extern struct {
    line: u32 = 0,
    kind: u8 = @backingInt(LineKind.irq),
    _pad: [3]u8 = .{ 0, 0, 0 },
};

/// Error is what a client call can report beyond transport errors.
pub const Error = cap.Error;
/// WireError is the on-the-wire outcome.
pub const WireError = cap.WireError;

/// Tag names one devio operation.
pub const Tag = enum(u32) {
    /// bind routes a from_device/irq line to a guest wake word.
    bind,
    /// unbind removes the caller's route for a line.
    unbind,
    /// notify asserts a guest -> device doorbell line.
    notify,
    /// peek reports the line identity when the capability has `peek`.
    peek,
    /// A tag the peer invented: the server rejects it rather than trapping.
    _,
};

fn Protocol() type {
    return struct {
        pub const ReqBody = WireUnion(extern union {
            bind: extern struct {
                token: Token,
                word: u64,
            },
            unbind: extern struct {
                token: Token,
            },
            notify: extern struct {
                token: Token,
                num_waiters: u32 = std.math.maxInt(u32),
            },
            peek: extern struct {
                token: Token,
            },
        }, Tag);

        pub const RespBody = extern union {
            pub const Bind = Fallible(void, WireError);
            pub const Unbind = Fallible(void, WireError);
            pub const Notify = Fallible(void, WireError);
            pub const Peek = Fallible(LineInfo, WireError);

            bind: Bind,
            unbind: Unbind,
            notify: Notify,
            peek: Peek,
        };

        pub const proto = AskProtocol(@This().ReqBody, @This().RespBody, false);
        pub const Request = @This().proto.Request;
        pub const Response = @This().proto.Response;
    };
}

pub const ReqBody = Protocol().ReqBody;
pub const RespBody = Protocol().RespBody;
pub const proto = Protocol().proto;
pub const Request = proto.Request;
pub const Response = proto.Response;

/// SendError is what a client call can report.
pub const SendError = proto.Error || Error;

pub const client_lanes = proto.client_lanes;
pub const server_lanes = proto.server_lanes;
pub const client_config = proto.client_config;
pub const server_config = proto.server_config;
pub const pipe_size = proto.pipe_size;

/// serverPipe is the server's view of the pipe in `queue_mem`.
pub fn serverPipe(queue_mem: []const u8) dev.Pipe.InitError!dev.Pipe {
    return dev.Pipe.init(queue_mem, &server_lanes);
}

/// Client is the guest side of the device-I/O service.
pub const Client = struct {
    /// pipe_config describes the queue memory this client's pipe needs.
    pub const pipe_config = client_config;

    transport: proto.Service,

    pub fn init(transport: proto.Service) Client {
        return .{ .transport = transport };
    }

    pub fn service(self: *Client) proto.Service {
        return self.transport;
    }

    pub fn deinit(self: *Client, io: std.Io) void {
        self.transport.deinit(io);
    }

    /// bind routes the line named by `token` to wake waiters on `word` in the
    /// caller's address space.
    pub fn bind(self: *Client, io: std.Io, token: Token, word: u64) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .bind,
            .data = .{ .bind = .{ .token = token, .word = word } },
        });
        try r.bind.err.asError();
    }

    /// unbind removes the route the caller installed for `token`.
    pub fn unbind(self: *Client, io: std.Io, token: Token) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .unbind,
            .data = .{ .unbind = .{ .token = token } },
        });
        try r.unbind.err.asError();
    }

    /// notify asserts the guest -> device doorbell named by `token`.
    pub fn notify(self: *Client, io: std.Io, token: Token, num_waiters: u32) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .notify,
            .data = .{ .notify = .{ .token = token, .num_waiters = num_waiters } },
        });
        try r.notify.err.asError();
    }

    /// peek reports the line named by `token` if the capability has `peek`.
    pub fn peek(self: *Client, io: std.Io, token: Token) SendError!LineInfo {
        const r = try self.transport.ask(io, .{
            .tag = .peek,
            .data = .{ .peek = .{ .token = token } },
        });
        try r.peek.err.asError();
        return r.peek.payload;
    }
};

/// Service is the kernel-side handler for devio operations. The server opens
/// capabilities and hands the plaintext line to this handler.
pub const Service = struct {
    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        bind: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, line: Line, word: u64) Error!void,
        unbind: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, line: Line) Error!void,
        notify: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, line: Line, num_waiters: u32) Error!void,
    };

    pub fn init(ctx: ?*anyopaque, vtable: *const VTable) Service {
        return .{ .ctx = ctx, .vtable = vtable };
    }

    pub fn bind(self: Service, caller_id: cap.Identity, line: Line, word: u64) Error!void {
        return self.vtable.bind(self.ctx, caller_id, line, word);
    }

    pub fn unbind(self: Service, caller_id: cap.Identity, line: Line) Error!void {
        return self.vtable.unbind(self.ctx, caller_id, line);
    }

    pub fn notify(self: Service, caller_id: cap.Identity, line: Line, num_waiters: u32) Error!void {
        return self.vtable.notify(self.ctx, caller_id, line, num_waiters);
    }
};

/// Server is the trusted side of devio: it holds the capability secret and
/// identity, opens tokens, enforces direction/permissions, and routes stateful
/// operations to the `Service`.
pub const Server = struct {
    const P = Protocol();

    pub const pipe_config = server_config;
    pub const Request = proto.Request;
    pub const Response = proto.Response;

    pipe: dev.Pipe,
    secret: *[32]u8,
    id: cap.Identity,
    asker: P.proto.Server,
    service: Service,

    pub fn initOn(secret: *[32]u8, id: cap.Identity, pipe: dev.Pipe, base: usize, service: Service) Server {
        return .{ .secret = secret, .id = id, .service = service, .pipe = pipe, .asker = P.proto.Server.initOn(pipe, base) };
    }

    pub fn init(secret: *[32]u8, id: cap.Identity, queue_mem: []const u8, service: Service) dev.Pipe.InitError!Server {
        const pipe = try dev.Pipe.init(queue_mem, &server_lanes);
        return initOn(secret, id, pipe, 0, service);
    }

    pub fn serveOne(self: *Server, io: std.Io) !void {
        return self.asker.serveOne(io, self, serveHandle);
    }

    pub fn serveOneNB(self: *Server) bool {
        if (!self.pipe.lane(self.asker.base + 1).hasRoom(@sizeOf(P.Response))) return false;
        var request: P.Request = undefined;
        if (self.pipe.lane(self.asker.base).tryConsume(std.mem.asBytes(&request)) == null) return false;
        const body = serveHandle(self, request.req_id, request.body) orelse return true;
        const response = P.Response{ .req_id = request.req_id, .body = body };
        _ = self.pipe.lane(self.asker.base + 1).tryProduce(std.mem.asBytes(&response));
        return true;
    }

    fn open(self: *const Server, token: Token) Error!Cap {
        return Cap.decrypt(&cap.deriveKey(self.secret, self.id), token) catch error.CapDecryptFailed;
    }

    fn lineOf(c: Cap) Error!Line {
        return switch (c.tag) {
            .irq => .{ .kind = .irq, .line = c.target.irq.irq },
            .doorbell => .{ .kind = .doorbell, .line = c.target.doorbell.line },
            else => error.CapDecryptFailed,
        };
    }

    fn handle(self: *Server, req: P.ReqBody) Error!P.RespBody {
        switch (req.tag) {
            .bind => {
                const m = req.data.bind;
                const c = try self.open(m.token);
                const line = try lineOf(c);
                switch (c.tag) {
                    .irq => if (!c.target.irq.bind) return error.PermissionDenied,
                    .doorbell => if (!c.target.doorbell.watch) return error.PermissionDenied,
                    else => unreachable,
                }
                try self.service.bind(self.id, line, m.word);
                return .{ .bind = .{ .payload = {}, .err = .OK } };
            },
            .unbind => {
                const m = req.data.unbind;
                const c = try self.open(m.token);
                const line = try lineOf(c);
                switch (c.tag) {
                    .irq => if (!c.target.irq.bind) return error.PermissionDenied,
                    .doorbell => if (!c.target.doorbell.watch) return error.PermissionDenied,
                    else => unreachable,
                }
                try self.service.unbind(self.id, line);
                return .{ .unbind = .{ .payload = {}, .err = .OK } };
            },
            .notify => {
                const m = req.data.notify;
                const c = try self.open(m.token);
                if (c.tag != .doorbell) return error.CapDecryptFailed;
                if (!c.target.doorbell.notify) return error.PermissionDenied;
                try self.service.notify(self.id, .{ .kind = .doorbell, .line = c.target.doorbell.line }, m.num_waiters);
                return .{ .notify = .{ .payload = {}, .err = .OK } };
            },
            .peek => {
                const m = req.data.peek;
                const c = try self.open(m.token);
                switch (c.tag) {
                    .irq => {
                        if (!c.target.irq.peek) return error.PermissionDenied;
                        return .{ .peek = .{ .payload = .{ .line = c.target.irq.irq, .kind = @backingInt(LineKind.irq) }, .err = .OK } };
                    },
                    .doorbell => {
                        if (!c.target.doorbell.peek) return error.PermissionDenied;
                        return .{ .peek = .{ .payload = .{ .line = c.target.doorbell.line, .kind = @backingInt(LineKind.doorbell) }, .err = .OK } };
                    },
                    else => return error.CapDecryptFailed,
                }
            },
            else => return error.CapDecryptFailed,
        }
    }

    fn errorBody(tag: Tag, err: Error) P.RespBody {
        const wire_err: WireError = WireError.init(err);
        return switch (tag) {
            .bind => .{ .bind = .{ .payload = {}, .err = wire_err } },
            .unbind => .{ .unbind = .{ .payload = {}, .err = wire_err } },
            .notify => .{ .notify = .{ .payload = {}, .err = wire_err } },
            .peek => .{ .peek = .{ .payload = .{}, .err = wire_err } },
            else => .{ .peek = .{ .payload = .{}, .err = wire_err } },
        };
    }

    fn serveHandle(ctx: *anyopaque, req_id: u64, req: P.ReqBody) ?P.RespBody {
        _ = req_id;
        const self: *Server = @ptrCast(@alignCast(ctx));
        return self.handle(req) catch |err| errorBody(req.tag, err);
    }
};
