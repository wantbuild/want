//! ecall is the syscall protocol: one request lane carries every ecall, and one
//! larger reply lane carries the answers.
//!
//! An ecall is an operation number and up to `max_args` arguments; its *arity*
//! is how many arguments it carries. A kernel forwarding a guest's ecall cannot
//! know the arity, because the guest may be compiled for any OS, so there is a
//! single request lane whose elements are length-prefixed: `Request(n)` is
//! written at exactly its own size and the server recovers `n` from the length.
//! The reply lane is fixed and wider: it carries the request id and a whole
//! `RespBody` of return values.
//!
//! The wire types are deliberately plain extern values:
//!
//!   * `ECall(n)` is the ecall itself: `op` and `n` arguments.
//!   * `Request(n)` tags it with the id its reply will carry.
//!   * `RespBody` is the return set, fixed at `max_returns` values because the
//!     reply lane is shared.
//!   * `Response` tags a `RespBody` with the request id it answers.
//!
//! `Client` submits ecalls and matches replies to requests by id, so the server
//! may answer them in any order. `Server` reads the request lane and hands the
//! decoded call to a `Service`, whose vtable has one method per arity
//! (`ecall0`, `ecall1`, ...), chosen by the element length. A service method
//! returns null to defer: the server then does not answer, and the service
//! posts the reply itself with `Server.reply`.
const std = @import("std");
const dev = @import("dnu/dev");

/// max_args is the widest ecall the protocol carries; arities run 0..max_args.
///
/// Linux syscalls carry up to six argument registers (`a0..a5`), and a kernel
/// forwarding an opaque guest cannot know which arity a call is, so it captures
/// the whole `a0..a5` window and sends a `Request(max_args)`. Six is the widest
/// any guest ABI the kernel forwards needs.
pub const max_args = 6;

/// max_returns is how many return values a reply can carry. The reply lane is
/// shared by every arity, so its body is one fixed width.
pub const max_returns = 4;

/// ecall_log_size is the base-2 ring size of the request lane: one 4 KiB page.
pub const ecall_log_size: u6 = 12;

/// response_log_size is the base-2 ring size of the reply lane. It is larger
/// than the request lane because it carries every ecall's answer.
pub const response_log_size: u6 = 14;

/// request_lane is the request lane's index: the only variable-size lane, so a
/// request of any arity fits it.
pub const request_lane = 0;

/// response_index is the reply lane's index, after the request lane.
pub const response_index = 1;

/// lane_count is the whole pipe: the request lane plus the shared reply lane.
pub const lane_count = 2;

/// ECall is an ecall of arity `n`: the operation and its arguments. An arity is
/// the number of arguments; a zero-argument call still carries its `op`.
pub fn ECall(n: comptime_int) type {
    if (n < 0 or n > max_args)
        @compileError(std.fmt.comptimePrint("ECall arity {d} is outside 0..{d}", .{ n, max_args }));
    return extern struct {
        op: u64,
        args: [n]u64,
    };
}

pub const ECall0 = ECall(0);
pub const ECall1 = ECall(1);
pub const ECall2 = ECall(2);
pub const ECall3 = ECall(3);
pub const ECall4 = ECall(4);
pub const ECall5 = ECall(5);
pub const ECall6 = ECall(6);

/// Request is one ecall in flight: the id its reply will carry and the call
/// itself. The envelope is what makes out-of-order replies on the shared reply
/// lane distinguishable.
pub fn Request(n: comptime_int) type {
    return extern struct {
        req_id: u64,
        call: ECall(n),
    };
}

/// RespBody is a whole ecall's return set. `len` says how many of `vals` are
/// meaningful; the rest are zero. The width is fixed because the reply lane is
/// shared, so a consumer reads the same record regardless of the arity it
/// answered.
pub const RespBody = extern struct {
    len: u64 = 0,
    vals: [max_returns]u64 = @splat(0),

    /// body packs `vals` into a wire reply. A caller must not pass more than
    /// `max_returns` values.
    pub fn init(vals: []const u64) RespBody {
        std.debug.assert(vals.len <= max_returns);
        var body = RespBody{ .len = vals.len };
        @memcpy(body.vals[0..vals.len], vals);
        return body;
    }

    /// slice is the meaningful part of the return set.
    pub fn slice(self: *const RespBody) []const u64 {
        return self.vals[0..@intCast(self.len)];
    }
};

/// Response tags a reply with the request it answers.
pub const Response = extern struct {
    req_id: u64,
    body: RespBody,
};

/// request_element is the request lane's encoding: a one-byte little-endian
/// length, then that many bytes of `Request(n)`. The length is the only thing
/// that says which arity an element is.
pub const request_element: i32 = -1;

pub const client_request_lane = [1]dev.Pipe.LaneSpec{.{
    .direction = .producer,
    .log_size = ecall_log_size,
    .element = request_element,
}};
pub const server_request_lane = [1]dev.Pipe.LaneSpec{.{
    .direction = .consumer,
    .log_size = ecall_log_size,
    .element = request_element,
}};

pub const client_response_lane = [1]dev.Pipe.LaneSpec{.{
    .direction = .consumer,
    .log_size = response_log_size,
    .element = @intCast(@sizeOf(Response)),
}};
pub const server_response_lane = [1]dev.Pipe.LaneSpec{.{
    .direction = .producer,
    .log_size = response_log_size,
    .element = @intCast(@sizeOf(Response)),
}};

/// client_lanes and server_lanes describe the same lanes from opposite ends:
/// the request lane first, then the shared reply lane. The two ends have the
/// same footprint; only the directions are mirrored. They are the default
/// layout; `clientLanes`/`serverLanes` build one from an `ECallConfig`.
pub const client_lanes = client_request_lane ++ client_response_lane;
pub const server_lanes = server_request_lane ++ server_response_lane;

pub const client_config = dev.Pipe.Config{ .lanes = &client_lanes };
pub const server_config = dev.Pipe.Config{ .lanes = &server_lanes };

/// pipe_size is the queue memory the default layout needs.
pub const pipe_size = client_config.size();

/// max_request_bytes is the largest `Request(n)`, length prefix included, so a
/// ring sized for `req_queue_len` of them always has room for another.
pub const max_request_bytes = 1 + @sizeOf(Request(max_args));

/// laneLogSize is the base-2 byte capacity that holds `elements` of
/// `element_bytes`, rounded up to a power of two. A zero count is one byte, so
/// the shift is always defined; callers reject a zero count themselves.
pub fn laneLogSize(elements: u32, element_bytes: usize) u6 {
    const want = @as(u64, elements) * element_bytes;
    return @intCast(std.math.log2_int_ceil(u64, @max(want, 1)));
}

/// clientLanes builds the two client lanes from an `ECallConfig`'s queue
/// lengths. The parent builds the matching `serverLanes` over the same memory,
/// so the two ends agree byte for byte.
pub fn clientLanes(req_queue_len: u32, resp_queue_len: u32) [2]dev.Pipe.LaneSpec {
    return .{
        .{
            .direction = .producer,
            .log_size = laneLogSize(req_queue_len, max_request_bytes),
            .element = request_element,
        },
        .{
            .direction = .consumer,
            .log_size = laneLogSize(resp_queue_len, @sizeOf(Response)),
            .element = @intCast(@sizeOf(Response)),
        },
    };
}

/// serverLanes is `clientLanes` seen from the parent's end.
pub fn serverLanes(req_queue_len: u32, resp_queue_len: u32) [2]dev.Pipe.LaneSpec {
    const client = clientLanes(req_queue_len, resp_queue_len);
    return .{
        .{
            .direction = .consumer,
            .log_size = client[0].log_size,
            .element = client[0].element,
        },
        .{
            .direction = .producer,
            .log_size = client[1].log_size,
            .element = client[1].element,
        },
    };
}

/// pipeSize is the queue memory the given lengths need.
pub fn pipeSize(req_queue_len: u32, resp_queue_len: u32) usize {
    const lanes = clientLanes(req_queue_len, resp_queue_len);
    return dev.Pipe.size(&lanes);
}

/// Error is what a client call can report: the transport's errors plus an id
/// that is not outstanding and the in-flight table's allocation failure.
pub const Error = dev.Pipe.IoError || dev.Pipe.InitError || error{ UnknownRequest, OutOfMemory };

/// Client is the untrusted side: it posts each ecall on the one request lane
/// and matches replies to requests by id, so the server may answer them in any
/// order. It is not shareable: one thread owns it, as one producer owns a lane.
pub const Client = struct {
    /// pipe_config describes the queue memory this client's pipe needs.
    pub const pipe_config = client_config;

    req_counter: u64 = 0,
    trusted: std.mem.Allocator,
    pipe: dev.Pipe,
    /// base is where the request lane starts. The reply lane is at
    /// `base + response_index`. It is non-zero when the pipe carries lanes the
    /// protocol does not own ahead of its own.
    base: usize = 0,
    /// in_flight maps every posted request to its reply. A key with a null value
    /// is still outstanding; a key with a value holds a reply that arrived out
    /// of order, waiting for its `await`.
    in_flight: std.AutoHashMap(u64, ?RespBody),

    /// init builds a client over the queue memory at `queue_mem`, which must be
    /// exactly `pipe_size` bytes.
    pub fn init(trusted: std.mem.Allocator, queue_mem: []const u8) Error!Client {
        return initOn(trusted, try dev.Pipe.init(queue_mem, &client_lanes), 0);
    }

    /// initOn builds a client over a pipe the caller made, viewing this
    /// protocol's lanes at `base`.
    pub fn initOn(trusted: std.mem.Allocator, pipe: dev.Pipe, base: usize) Error!Client {
        return .{
            .trusted = trusted,
            .pipe = pipe,
            .base = base,
            .in_flight = std.AutoHashMap(u64, ?RespBody).init(trusted),
        };
    }

    /// initCapacity is `init` with the in-flight table sized for `capacity`
    /// outstanding requests, so no later insert grows it.
    pub fn initCapacity(trusted: std.mem.Allocator, queue_mem: []const u8, capacity: usize) Error!Client {
        var self = try Client.init(trusted, queue_mem);
        errdefer self.deinit();
        try self.in_flight.ensureTotalCapacity(@intCast(capacity));
        return self;
    }

    /// initCapacityOn is `initOn` with the in-flight table sized up front.
    pub fn initCapacityOn(trusted: std.mem.Allocator, pipe: dev.Pipe, base: usize, capacity: usize) Error!Client {
        var self = try Client.initOn(trusted, pipe, base);
        errdefer self.deinit();
        try self.in_flight.ensureTotalCapacity(@intCast(capacity));
        return self;
    }

    /// deinit releases the in-flight table. Outstanding requests are abandoned;
    /// their replies, if they arrive, are dropped.
    pub fn deinit(self: *Client) void {
        self.in_flight.deinit();
    }

    /// submit posts an ecall of arity `n` without waiting and returns the id to
    /// pass to `await`. The element is written at its own size; the length
    /// prefix is what carries the arity to the server.
    pub fn submit(self: *Client, io: std.Io, comptime n: usize, op: u64, args: [n]u64) Error!u64 {
        const id = self.next_id();
        try self.in_flight.put(id, null);
        errdefer _ = self.in_flight.remove(id);
        const request = Request(n){ .req_id = id, .call = .{ .op = op, .args = args } };
        try self.pipe.lane(self.base + request_lane).produce(io, std.mem.asBytes(&request));
        return id;
    }

    /// await blocks until the reply to `id` arrives and returns its return set.
    /// Replies for other requests are filed as they come, so requests need not
    /// be answered in order.
    pub fn await(self: *Client, io: std.Io, id: u64) Error!RespBody {
        while (true) {
            if (self.in_flight.getPtr(id)) |entry| {
                if (entry.*) |body| {
                    _ = self.in_flight.remove(id);
                    return body;
                }
            } else return error.UnknownRequest;
            try self.receive(io);
        }
    }

    /// tryAwait returns the reply to `id` if it has already arrived, and null
    /// otherwise, without blocking. It files any other replies it drains.
    pub fn tryAwait(self: *Client, id: u64) ?RespBody {
        if (self.in_flight.getPtr(id)) |entry| {
            if (entry.*) |body| {
                _ = self.in_flight.remove(id);
                return body;
            }
        } else return null;
        var response: Response = undefined;
        while (self.pipe.lane(self.base + response_index).tryConsume(std.mem.asBytes(&response)) != null) {
            if (self.in_flight.getPtr(response.req_id)) |entry| entry.* = response.body;
            if (self.in_flight.getPtr(id)) |entry| {
                if (entry.*) |body| {
                    _ = self.in_flight.remove(id);
                    return body;
                }
            }
        }
        return null;
    }

    /// call posts an ecall and blocks for its reply: `submit` then `await`.
    pub fn call(self: *Client, io: std.Io, comptime n: usize, op: u64, args: [n]u64) Error!RespBody {
        return self.await(io, try self.submit(io, n, op, args));
    }

    /// ecall0 issues a zero-argument ecall and blocks for its reply.
    pub fn ecall0(self: *Client, io: std.Io, op: u64) Error!RespBody {
        return self.call(io, 0, op, .{});
    }
    /// ecall1 issues a one-argument ecall and blocks for its reply.
    pub fn ecall1(self: *Client, io: std.Io, op: u64, a0: u64) Error!RespBody {
        return self.call(io, 1, op, .{a0});
    }
    /// ecall2 issues a two-argument ecall and blocks for its reply.
    pub fn ecall2(self: *Client, io: std.Io, op: u64, a0: u64, a1: u64) Error!RespBody {
        return self.call(io, 2, op, .{ a0, a1 });
    }
    /// ecall3 issues a three-argument ecall and blocks for its reply.
    pub fn ecall3(self: *Client, io: std.Io, op: u64, a0: u64, a1: u64, a2: u64) Error!RespBody {
        return self.call(io, 3, op, .{ a0, a1, a2 });
    }
    /// ecall4 issues a four-argument ecall and blocks for its reply.
    pub fn ecall4(self: *Client, io: std.Io, op: u64, a0: u64, a1: u64, a2: u64, a3: u64) Error!RespBody {
        return self.call(io, 4, op, .{ a0, a1, a2, a3 });
    }
    /// ecall5 issues a five-argument ecall and blocks for its reply.
    pub fn ecall5(self: *Client, io: std.Io, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) Error!RespBody {
        return self.call(io, 5, op, .{ a0, a1, a2, a3, a4 });
    }
    /// ecall6 issues a six-argument ecall and blocks for its reply.
    pub fn ecall6(self: *Client, io: std.Io, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) Error!RespBody {
        return self.call(io, 6, op, .{ a0, a1, a2, a3, a4, a5 });
    }

    /// forget drops `id` from the in-flight table without waiting. Use it only
    /// for a request whose reply will never come: a reply that arrives anyway is
    /// dropped by `receive`.
    pub fn forget(self: *Client, id: u64) void {
        _ = self.in_flight.remove(id);
    }

    /// wakeWord is the reply lane's head cursor: the word that changes when a
    /// reply arrives. A caller that must wait for a reply and for something else
    /// at once watches this word with the other.
    pub fn wakeWord(self: *Client) *const u64 {
        return self.pipe.lane(self.base + response_index).head;
    }

    /// outstanding is the number of requests submitted and not yet awaited.
    pub fn outstanding(self: *Client) usize {
        return self.in_flight.count();
    }

    /// receive consumes one reply and files it under its request id.
    fn receive(self: *Client, io: std.Io) dev.Pipe.IoError!void {
        var response: Response = undefined;
        _ = try self.pipe.lane(self.base + response_index).consume(io, std.mem.asBytes(&response));
        if (self.in_flight.getPtr(response.req_id)) |entry| entry.* = response.body;
    }

    fn next_id(self: *Client) u64 {
        self.req_counter += 1;
        return self.req_counter;
    }
};

/// Service is the trusted side's ecall table: one entry per arity, so `ecall0`
/// answers zero-argument calls, `ecall1` one-argument calls, and so on. The
/// service owns no transport; a `Server` decodes lane elements and calls it.
///
/// A method returns null when the answer is not ready yet: the server then
/// posts nothing, and the service sends the reply later (through whatever
/// context it kept in `userdata`) with `Server.reply`.
pub const Service = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        ecall0: *const fn (userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64) ?RespBody,
        ecall1: *const fn (userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64) ?RespBody,
        ecall2: *const fn (userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64) ?RespBody,
        ecall3: *const fn (userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64) ?RespBody,
        ecall4: *const fn (userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64) ?RespBody,
        ecall5: *const fn (userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) ?RespBody,
        ecall6: *const fn (userdata: ?*anyopaque, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) ?RespBody,
    };

    /// init erases a concrete ecall table and its context.
    pub fn init(userdata: ?*anyopaque, vtable: *const VTable) Service {
        return .{ .userdata = userdata, .vtable = vtable };
    }

    pub fn ecall0(self: Service, io: std.Io, req_id: u64, op: u64) ?RespBody {
        return self.vtable.ecall0(self.userdata, io, req_id, op);
    }
    pub fn ecall1(self: Service, io: std.Io, req_id: u64, op: u64, a0: u64) ?RespBody {
        return self.vtable.ecall1(self.userdata, io, req_id, op, a0);
    }
    pub fn ecall2(self: Service, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64) ?RespBody {
        return self.vtable.ecall2(self.userdata, io, req_id, op, a0, a1);
    }
    pub fn ecall3(self: Service, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64) ?RespBody {
        return self.vtable.ecall3(self.userdata, io, req_id, op, a0, a1, a2);
    }
    pub fn ecall4(self: Service, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64) ?RespBody {
        return self.vtable.ecall4(self.userdata, io, req_id, op, a0, a1, a2, a3);
    }
    pub fn ecall5(self: Service, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) ?RespBody {
        return self.vtable.ecall5(self.userdata, io, req_id, op, a0, a1, a2, a3, a4);
    }
    pub fn ecall6(self: Service, io: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) ?RespBody {
        return self.vtable.ecall6(self.userdata, io, req_id, op, a0, a1, a2, a3, a4, a5);
    }
};

/// Server is the trusted side: it reads the one request lane, recovers the
/// arity from the element's length, and hands the decoded call to its
/// `Service`. `serveReady` serves one request when the lane is non-empty
/// without blocking; `serveOne` blocks for one.
pub const Server = struct {
    /// pipe_config describes the queue memory this server's pipe needs.
    pub const pipe_config = server_config;

    pipe: dev.Pipe,
    /// base is where the request lane starts. The reply lane is at
    /// `base + response_index`.
    base: usize = 0,
    service: Service,
    /// rx serializes the request lane's single consumer, so only one thread is
    /// ever waiting on (or taking) it.
    rx: std.Io.Mutex = .init,
    /// tx serializes the reply lane's single producer.
    tx: std.Io.Mutex = .init,

    /// init returns a server for the pipe in `queue_mem`, answering through
    /// `service`.
    pub fn init(queue_mem: []const u8, service: Service) dev.Pipe.InitError!Server {
        return initOn(try dev.Pipe.init(queue_mem, &server_lanes), service);
    }

    /// initOn is `init` for a pipe whose lanes sit at `base` rather than at the
    /// start.
    pub fn initOn(pipe: dev.Pipe, service: Service) Server {
        return .{ .pipe = pipe, .service = service };
    }

    /// serveOne blocks for one request, runs the matching service method
    /// without holding a lock, and posts the result. A method that returns null
    /// posts nothing; its reply comes later through `reply`.
    pub fn serveOne(self: *Server, io: std.Io) dev.Pipe.IoError!void {
        var buf: [@sizeOf(Request(max_args))]u8 = undefined;
        const len = blk: {
            try self.rx.lock(io);
            defer self.rx.unlock(io);
            break :blk try self.pipe.lane(self.base + request_lane).consume(io, &buf);
        };
        return self.dispatch(io, buf[0..len]);
    }

    /// serveReady serves one request if the request lane is non-empty and
    /// returns true, or returns false without blocking when it is empty.
    pub fn serveReady(self: *Server, io: std.Io) dev.Pipe.IoError!bool {
        if (self.pipe.lane(self.base + request_lane).peek() == null) return false;
        try self.serveOne(io);
        return true;
    }

    /// dispatch recovers the arity from an element's length and runs the
    /// matching service method. An element of unknown length is rejected rather
    /// than read as some other arity.
    fn dispatch(self: *Server, io: std.Io, bytes: []const u8) dev.Pipe.IoError!void {
        return switch (bytes.len) {
            @sizeOf(Request(0)) => self.serveTyped(io, 0, bytes),
            @sizeOf(Request(1)) => self.serveTyped(io, 1, bytes),
            @sizeOf(Request(2)) => self.serveTyped(io, 2, bytes),
            @sizeOf(Request(3)) => self.serveTyped(io, 3, bytes),
            @sizeOf(Request(4)) => self.serveTyped(io, 4, bytes),
            @sizeOf(Request(5)) => self.serveTyped(io, 5, bytes),
            @sizeOf(Request(6)) => self.serveTyped(io, 6, bytes),
            else => error.BadElementSize,
        };
    }

    /// serveTyped runs the service method for arity `n`. The dispatch above has
    /// checked that `bytes` is exactly a `Request(n)`.
    fn serveTyped(self: *Server, io: std.Io, comptime n: usize, bytes: []const u8) dev.Pipe.IoError!void {
        var request: Request(n) = undefined;
        @memcpy(std.mem.asBytes(&request), bytes);
        const body = if (n == 0)
            self.service.ecall0(io, request.req_id, request.call.op)
        else if (n == 1)
            self.service.ecall1(io, request.req_id, request.call.op, request.call.args[0])
        else if (n == 2)
            self.service.ecall2(io, request.req_id, request.call.op, request.call.args[0], request.call.args[1])
        else if (n == 3)
            self.service.ecall3(io, request.req_id, request.call.op, request.call.args[0], request.call.args[1], request.call.args[2])
        else if (n == 4)
            self.service.ecall4(io, request.req_id, request.call.op, request.call.args[0], request.call.args[1], request.call.args[2], request.call.args[3])
        else if (n == 5)
            self.service.ecall5(io, request.req_id, request.call.op, request.call.args[0], request.call.args[1], request.call.args[2], request.call.args[3], request.call.args[4])
        else
            self.service.ecall6(io, request.req_id, request.call.op, request.call.args[0], request.call.args[1], request.call.args[2], request.call.args[3], request.call.args[4], request.call.args[5]);
        if (body) |b| try self.reply(io, request.req_id, b);
    }

    /// reply posts a response for `req_id`. A service method that deferred calls
    /// it once it knows the answer.
    ///
    /// Posting is not a cancelation point: a response that was computed is
    /// always sent.
    pub fn reply(self: *Server, io: std.Io, req_id: u64, body: RespBody) dev.Pipe.IoError!void {
        self.tx.lockUncancelable(io);
        defer self.tx.unlock(io);
        const response = Response{ .req_id = req_id, .body = body };
        try self.pipe.lane(self.base + response_index).produce(io, std.mem.asBytes(&response));
    }
};
