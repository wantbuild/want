//! Time is the clock service. The trusted side owns the environment's clock; a
//! guest asks it what the time is, and asks to be woken at a deadline.
//!
//! A guest has no clock of its own: `now` is a request whose answer is the
//! server's current time, and `sleep` is a request the server deliberately
//! leaves unanswered until its clock reaches the deadline. Because the answer
//! travels on a pipe lane, a sleeping guest simply blocks on that lane's futex,
//! so nothing has to be polled and no timer device has to be mapped.
//!
//! The caller owns the clock: the server starts at zero and is moved forward
//! with `advance`, which also answers the sleeps whose deadlines have passed.
//! An environment driving a simulated clock calls it when its model of time
//! moves; one following a real clock calls it with the host's time before
//! serving.

const std = @import("std");
const dev = @import("dnu/dev");
const svc = @import("root.zig");

/// Tag names the time operation a request asks for.
pub const Tag = enum(u32) {
    /// now reads the server's clock.
    now,
    /// resolution reads how finely the server can represent time.
    resolution,
    /// sleep_until parks the request until the clock reaches the deadline.
    sleep_until,
    /// sleep_for parks it for a duration, measured on the server's clock.
    sleep_for,
    /// cancel drops a parked sleep, so its reply is never sent.
    cancel,
    /// A tag the peer invented: the server rejects it rather than trapping.
    _,
};

/// ReqBody is a time request: each member is one operation's payload, and the
/// tag says which one is live.
pub const ReqBody = svc.WireUnion(extern union {
    now: extern struct {},
    resolution: extern struct {},
    sleep_until: extern struct { deadline: u64 },
    sleep_for: extern struct { duration: u64 },
    cancel: extern struct { req_id: u64 },
}, Tag);

/// RespBody carries the answer: the time, or the clock at which a sleep ended.
pub const RespBody = extern union {
    pub const Time = svc.Fallible(u64, u64);

    time: Time,
};

pub const proto = svc.AskProtocol(ReqBody, RespBody, false);

/// Request and Response are the wire messages this service speaks.
pub const Request = proto.Request;
pub const Response = proto.Response;

/// pipe_size is the byte footprint a time pipe needs; the caller maps or
/// reserves that many bytes at the pipe address.
pub const pipe_size = proto.pipe_size;

/// resolution_nanos is how finely the clock can be read. The environment's
/// clock is a count of nanoseconds, so every nanosecond is representable.
pub const resolution_nanos: u64 = 1;

/// Error is what a client call can report: the transport's errors plus a time
/// request the server refused.
pub const Error = proto.Error || error{TimeFailed};

/// Service is the environment's clock: the trusted side of the time service.
/// `now` and `resolution` are the clock itself; `advance` moves it. The server
/// keeps only the parked sleeps, so any clock the environment drives can stand
/// behind the pipe. A `Client` implements the same interface over the pipe.
pub const Service = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// now reads the current time, in nanoseconds. A remote implementation
        /// ignores `io` and forwards the request.
        now: *const fn (userdata: ?*anyopaque, io: std.Io) u64,
        /// resolution reports how finely the clock can be read.
        resolution: *const fn (userdata: ?*anyopaque, io: std.Io) u64,
        /// advance moves the clock to `now_nanos`.
        advance: *const fn (userdata: ?*anyopaque, io: std.Io, now_nanos: u64) void,
    };

    /// init erases a concrete clock and its context.
    pub fn init(userdata: ?*anyopaque, vtable: *const VTable) Service {
        return .{ .userdata = userdata, .vtable = vtable };
    }

    pub fn now(self: Service, io: std.Io) u64 {
        return self.vtable.now(self.userdata, io);
    }

    pub fn resolution(self: Service, io: std.Io) u64 {
        return self.vtable.resolution(self.userdata, io);
    }

    pub fn advance(self: Service, io: std.Io, now_nanos: u64) void {
        self.vtable.advance(self.userdata, io, now_nanos);
    }
};

/// Clock is the default `Service`: a counter the environment moves with
/// `advance`.
pub const Clock = struct {
    now_nanos: u64 = 0,

    pub fn init(now_nanos: u64) Clock {
        return .{ .now_nanos = now_nanos };
    }

    /// service erases this clock for a `Server`.
    pub fn service(self: *Clock) Service {
        return .init(self, &vtable);
    }

    const vtable = Service.VTable{ .now = nowFn, .resolution = resolutionFn, .advance = advanceFn };

    fn nowFn(userdata: ?*anyopaque, io: std.Io) u64 {
        _ = io;
        const self: *Clock = @ptrCast(@alignCast(userdata.?));
        return self.now_nanos;
    }

    fn resolutionFn(userdata: ?*anyopaque, io: std.Io) u64 {
        _ = userdata;
        _ = io;
        return resolution_nanos;
    }

    fn advanceFn(userdata: ?*anyopaque, io: std.Io, now_nanos: u64) void {
        _ = io;
        const self: *Clock = @ptrCast(@alignCast(userdata.?));
        self.now_nanos = now_nanos;
    }
};

/// Client is the guest side of the clock. It asks over the `Service` it was
/// given, so it works over any transport.
pub const Client = struct {
    /// pipe_config describes the queue memory this client's pipe needs.
    pub const pipe_config = proto.client_config;

    transport: proto.Service,

    /// init wraps a transport for the time protocol.
    pub fn init(transport: proto.Service) Client {
        return .{ .transport = transport };
    }

    /// service returns a `Service` implemented by this client: `now` and
    /// `resolution` are forwarded over the pipe. `advance` cannot move a remote
    /// clock, so it is a no-op; only the environment that owns a clock advances
    /// it.
    pub fn service(self: *Client) Service {
        return .init(self, &client_vtable);
    }

    const client_vtable = Service.VTable{ .now = nowThrough, .resolution = resolutionThrough, .advance = advanceThrough };

    fn nowThrough(userdata: ?*anyopaque, io: std.Io) u64 {
        const self: *Client = @ptrCast(@alignCast(userdata.?));
        return self.now(io) catch 0;
    }

    fn resolutionThrough(userdata: ?*anyopaque, io: std.Io) u64 {
        const self: *Client = @ptrCast(@alignCast(userdata.?));
        return self.resolution(io) catch 0;
    }

    fn advanceThrough(userdata: ?*anyopaque, io: std.Io, now_nanos: u64) void {
        _ = userdata;
        _ = io;
        _ = now_nanos;
    }

    /// deinit releases the transport behind the service.
    pub fn deinit(self: *Client, io: std.Io) void {
        self.transport.deinit(io);
    }

    /// now reads the server's clock, in nanoseconds.
    pub fn now(self: *Client, io: std.Io) Error!u64 {
        return self.askTime(io, .{ .tag = .now, .data = .{ .now = .{} } });
    }

    /// resolution reports how finely the server can represent time, in
    /// nanoseconds.
    pub fn resolution(self: *Client, io: std.Io) Error!u64 {
        return self.askTime(io, .{ .tag = .resolution, .data = .{ .resolution = .{} } });
    }

    /// sleepUntil blocks until the server's clock reaches `deadline` and
    /// returns the time it woke at.
    pub fn sleepUntil(self: *Client, io: std.Io, deadline: u64) Error!u64 {
        return self.askTime(io, sleepUntilRequest(deadline));
    }

    /// sleepFor blocks until `duration` nanoseconds have passed on the server's
    /// clock. The server adds the duration to its own clock, so the caller needs
    /// no reading of its own.
    pub fn sleepFor(self: *Client, io: std.Io, duration: u64) Error!u64 {
        return self.askTime(io, sleepForRequest(duration));
    }

    /// submitSleepUntil posts a sleep without waiting for its answer, so the
    /// caller can wait for the reply and for a word of its own at the same time
    /// (see `wakeWord`). The reply arrives when the clock reaches `deadline`.
    pub fn submitSleepUntil(self: *Client, io: std.Io, deadline: u64) proto.Error!u64 {
        return self.transport.submit(io, sleepUntilRequest(deadline));
    }

    /// submitSleepFor is `submitSleepUntil` for a duration.
    pub fn submitSleepFor(self: *Client, io: std.Io, duration: u64) proto.Error!u64 {
        return self.transport.submit(io, sleepForRequest(duration));
    }

    /// await blocks for the reply to a request this client posted and returns
    /// the time it carries.
    pub fn await(self: *Client, io: std.Io, id: u64) Error!u64 {
        const r = try self.transport.await(io, id);
        if (r.time.err != 0) return error.TimeFailed;
        return r.time.payload;
    }

    /// cancel drops the parked sleep `id`, so its reply is never sent. A sleep
    /// that was already answered is collected instead of dropped, leaving
    /// nothing outstanding either way.
    pub fn cancel(self: *Client, io: std.Io, id: u64) Error!void {
        const r = try self.transport.ask(io, .{ .tag = .cancel, .data = .{ .cancel = .{ .req_id = id } } });
        if (r.time.err != 0) {
            // The server no longer holds it, so it answered: collect the reply
            // so the lane and the in-flight table are left clean.
            _ = try self.transport.await(io, id);
            return;
        }
        self.transport.forget(id);
    }

    /// forget drops `id` without collecting a reply. Use it only after the
    /// server has promised not to answer.
    pub fn forget(self: *Client, id: u64) void {
        self.transport.forget(id);
    }

    /// wakeWord is the word that changes when a reply arrives. A timed wait
    /// watches it together with its own word, so the wait ends on whichever
    /// moves first.
    pub fn wakeWord(self: *Client) *const u64 {
        return self.transport.wakeWord();
    }

    fn askTime(self: *Client, io: std.Io, req: ReqBody) Error!u64 {
        const r = try self.transport.ask(io, req);
        if (r.time.err != 0) return error.TimeFailed;
        return r.time.payload;
    }

    fn sleepUntilRequest(deadline: u64) ReqBody {
        return .{ .tag = .sleep_until, .data = .{ .sleep_until = .{ .deadline = deadline } } };
    }

    fn sleepForRequest(duration: u64) ReqBody {
        return .{ .tag = .sleep_for, .data = .{ .sleep_for = .{ .duration = duration } } };
    }
};

/// Pending is one parked sleep: the request to answer and when.
const Pending = struct {
    req_id: u64,
    deadline: u64,
};

/// max_pending bounds the sleeps a server remembers. A request beyond it is
/// answered with an error rather than silently dropped.
const max_pending = 64;

/// Server is the trusted side of the clock. It owns the parked sleeps; the
/// clock itself is the `Service` it was given, and `advance` moves it and
/// answers the sleeps it has passed.
pub const Server = struct {
    /// pipe_config describes the queue memory this server's pipe needs.
    pub const pipe_config = proto.server_config;

    pipe: dev.Pipe,
    /// service is the environment's clock: where `now` and `resolution` come
    /// from, and what `advance` moves.
    service: Service,
    /// asker serializes the lanes. It holds no context of its own, so the
    /// server can be returned by value.
    asker: proto.Server,
    /// io is set by `serveOne` so the handler can pass it to the service.
    io: std.Io = undefined,
    /// pending holds the sleeps waiting for the clock, newest last.
    pending: [max_pending]Pending = undefined,
    len: usize = 0,

    /// init returns a server for the pipe in `queue_mem`. Every clock reading
    /// goes to `service`.
    pub fn init(queue_mem: []const u8, service: Service) dev.Pipe.InitError!Server {
        const pipe = try dev.Pipe.init(queue_mem, &proto.server_lanes);
        return .{ .service = service, .pipe = pipe, .asker = .init(pipe) };
    }

    /// serveOne answers one request. `now`, `resolution`, and a sleep whose
    /// deadline has already passed are answered at once; a sleep in the future
    /// is parked until `advance` reaches it.
    pub fn serveOne(self: *Server, io: std.Io) !void {
        self.io = io;
        return self.asker.serveOne(io, self, handle);
    }

    /// advance moves the clock to `now_nanos` and answers every parked sleep
    /// whose deadline has passed.
    pub fn advance(self: *Server, io: std.Io, now_nanos: u64) !void {
        self.service.advance(io, now_nanos);
        var i: usize = 0;
        while (i < self.len) {
            const p = self.pending[i];
            if (p.deadline > now_nanos) {
                i += 1;
                continue;
            }
            try self.asker.reply(io, p.req_id, timeBody(now_nanos, 0));
            // Swap the last entry into the hole, so nothing is skipped.
            self.len -= 1;
            self.pending[i] = self.pending[self.len];
        }
    }

    /// earliest is the earliest deadline still parked, or null when nothing is
    /// waiting. A driver can advance straight to it instead of guessing.
    pub fn earliest(self: *const Server) ?u64 {
        var first: ?u64 = null;
        for (self.pending[0..self.len]) |p| {
            if (first == null or p.deadline < first.?) first = p.deadline;
        }
        return first;
    }

    /// parked is how many sleeps are waiting for the clock.
    pub fn parked(self: *const Server) usize {
        return self.len;
    }

    /// park remembers `req_id` until the clock reaches `deadline`, and answers
    /// nothing now: the reply is sent by `advance`.
    fn park(self: *Server, req_id: u64, deadline: u64) ?RespBody {
        if (self.len == max_pending) return timeBody(0, 1);
        self.pending[self.len] = .{ .req_id = req_id, .deadline = deadline };
        self.len += 1;
        return null;
    }

    /// forget removes a parked sleep, reporting whether it was still there.
    fn forget(self: *Server, req_id: u64) bool {
        for (self.pending[0..self.len], 0..) |p, i| {
            if (p.req_id != req_id) continue;
            self.len -= 1;
            self.pending[i] = self.pending[self.len];
            return true;
        }
        return false;
    }
};

/// timeBody builds the uniform reply: `nanos` with an error code.
fn timeBody(nanos: u64, err: u64) RespBody {
    return .{ .time = .{ .payload = nanos, .err = err } };
}

/// handle answers a time request, or parks a sleep and returns null.
fn handle(ctx: *anyopaque, req_id: u64, req: ReqBody) ?RespBody {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const now = self.service.now(self.io);
    switch (req.tag) {
        .now => return timeBody(now, 0),
        .resolution => return timeBody(self.service.resolution(self.io), 0),
        .sleep_until => {
            const deadline = req.data.sleep_until.deadline;
            if (deadline <= now) return timeBody(now, 0);
            return self.park(req_id, deadline);
        },
        .sleep_for => {
            // A duration that would overflow the clock is a deadline it can
            // never reach.
            const deadline = std.math.add(u64, now, req.data.sleep_for.duration) catch std.math.maxInt(u64);
            if (deadline <= now) return timeBody(now, 0);
            return self.park(req_id, deadline);
        },
        .cancel => return timeBody(now, if (self.forget(req.data.cancel.req_id)) 0 else 1),
        else => return timeBody(0, 1),
    }
}
