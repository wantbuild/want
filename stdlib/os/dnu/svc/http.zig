//! http is the HTTP device service: the guest fills a request region with a
//! serialized request, the host performs it through the HTTP capability it was
//! granted, and writes a serialized response back.
//!
//! The transport is one region of shared memory, split into a control block
//! and a request and a response buffer. Both ends map the same physical pages,
//! so neither needs capabilities or addresses: the guest writes into its view
//! of the buffers, the host reads its own view of the same bytes. A single
//! control word carries the handshake, which is why one device serves one
//! request at a time. A request that fits the shared request buffer is sent in
//! one shot; a larger body is streamed as a header followed by body chunks,
//! which the host accumulates before performing the HTTP request.
//!
//! This is the usermode executor's device shape: the host is an ordinary Linux
//! process that mmaps the guest's RAM and serves service queues directly (see
//! `src/exec/vm/user.zig` and `src/exec/vm/virtiofs`), unlike the `socket`
//! service, which is capability-based and runs under a dnu parent.
//!
//! The host side is `Server`; the guest side is `Client`. Both are defined here
//! so the two ends cannot drift from the `Layout` they share.

const std = @import("std");

/// Method is the HTTP request method, matching `sys.http.Method`'s numbering.
pub const Method = enum(u8) {
    GET = 0,
    POST = 1,
    PUT = 2,
    DELETE = 3,
    HEAD = 4,
};

/// Header is one request or reply header, borrowed from the caller.
pub const Header = struct {
    key: []const u8,
    value: []const u8,
};

/// max_headers bounds the header list one request or response may carry.
pub const max_headers = 64;

/// Request is a request the guest builds.
pub const Request = struct {
    method: Method = .GET,
    /// url is the session's base URL. The host checks it against the HTTP
    /// client's allowed prefixes, so a request can only reach a granted host.
    url: []const u8,
    /// path is appended to `url`.
    path: []const u8 = "",
    headers: []const Header = &.{},
    body: []const u8 = "",
};

/// Response is a reply, with every slice pointing into the client's response
/// buffer. It is valid until the client's next request.
pub const Response = struct {
    status: u16,
    headers: []const Header,
    body: []const u8,
};

/// HostRequest is a request the server decoded; every slice points into the
/// request buffer.
pub const HostRequest = struct {
    method: Method,
    url: []const u8,
    path: []const u8,
    headers: []const Header,
    body: []const u8,
};

/// HostResponse is what the service returns; the slices must stay valid until
/// the server has serialized them (the server copies immediately).
pub const HostResponse = struct {
    status: u16 = 0,
    headers: []const Header = &.{},
    body: []const u8 = "",
};

/// WireError is the on-the-wire outcome of one request.
pub const WireError = enum(u32) {
    OK = 0,
    /// The request or response did not fit its buffer.
    TooLarge = 1,
    /// The request was malformed.
    BadRequest = 2,
    /// The HTTP service failed.
    Failed = 3,
    /// A code this build does not know.
    _,

    /// asError turns a wire code into the client's error set.
    pub fn asError(self: WireError) Error!void {
        return switch (self) {
            .OK => {},
            .TooLarge => error.TooLarge,
            .BadRequest => error.BadRequest,
            .Failed => error.Failed,
            else => error.Failed,
        };
    }
};

/// Error is what a client call can report besides the transport's errors.
pub const Error = error{
    TooLarge,
    BadRequest,
    Failed,
    /// The device never answered.
    NoResponse,
};

/// State is the handshake word the two ends trade through the control block.
pub const State = enum(u32) {
    idle = 0,
    /// A complete request is in the request buffer (fits without streaming).
    request = 1,
    /// The host has written the response (or a WireError) into the buffers.
    response = 2,
    /// A header-only request is in the request buffer; its body is streamed.
    request_head = 3,
    /// The host accepted request_head and is ready for body chunks.
    ack_head = 4,
    /// One raw body chunk is in the request buffer.
    request_body = 5,
    /// The host accepted a non-final body chunk and wants the next one.
    ack_body = 6,
    _,
};

/// Layout splits the shared region into the control block and the buffers.
/// The constants are the contract the two ends share; the spore side
/// (`stdlib/os/dnu/dnu.sp`) mirrors them when it lays a mount out.
pub const Layout = struct {
    /// ctrl_len is the control block's size, rounded up to a page so the
    /// request buffer starts page-aligned.
    pub const ctrl_len: usize = 4096;
    /// req_len and resp_len are the request and response buffer capacities.
    pub const req_len: usize = 1 << 20;
    pub const resp_len: usize = 1 << 20;

    pub const ctrl_off: usize = 0;
    pub const req_off: usize = ctrl_len;
    pub const resp_off: usize = req_off + req_len;
    pub const total: usize = resp_off + resp_len;

    pub fn ctrl(region: []u8) *Control {
        return @ptrCast(@alignCast(region[ctrl_off..].ptr));
    }
    pub fn req(region: []u8) []u8 {
        return region[req_off..][0..req_len];
    }
    pub fn resp(region: []u8) []u8 {
        return region[resp_off..][0..resp_len];
    }
};

/// Control is the fixed-layout handshake block at the start of the region.
/// Every field is written by one end before it publishes the state word (or
/// read after that end's state load), so the state word is the only ordering
/// the protocol needs.
pub const Control = extern struct {
    state: u32 = 0,
    _pad: u32 = 0,
    /// req_len is how many bytes of the request buffer are live.
    req_len: u64 = 0,
    /// resp_len is how many bytes of the response buffer are live.
    resp_len: u64 = 0,
    /// err is the `WireError` code for the response.
    err: u32 = 0,
    _pad2: u32 = 0,
};

/// ReqHeader prefixes a serialized request: the method, and the lengths of the
/// url, path, serialized headers, and body that follow, in that order.
pub const ReqHeader = extern struct {
    method: u8 = 0,
    _pad: u8 = 0,
    url_len: u16 = 0,
    path_len: u32 = 0,
    headers_len: u32 = 0,
    body_len: u32 = 0,
};

/// RespHeader prefixes a serialized response: the HTTP status, then the
/// lengths of the serialized headers and the body that follow.
pub const RespHeader = extern struct {
    status: u16 = 0,
    _pad: u16 = 0,
    headers_len: u32 = 0,
    body_len: u32 = 0,
};

/// serializedHeadersLen is the byte length of `headers` in the wire format.
pub fn serializedHeadersLen(headers: []const Header) usize {
    var n: usize = 2; // count
    for (headers) |h| n += 2 + h.key.len + 2 + h.value.len;
    return n;
}

/// encodeHeaders writes `headers` into `buf` and returns how many bytes it
/// used. `buf` must be `serializedHeadersLen(headers)` bytes or larger.
pub fn encodeHeaders(buf: []u8, headers: []const Header) usize {
    var off: usize = 0;
    const count: u16 = @intCast(headers.len);
    std.mem.writeInt(u16, buf[off..][0..2], count, .little);
    off += 2;
    for (headers) |h| {
        std.mem.writeInt(u16, buf[off..][0..2], @intCast(h.key.len), .little);
        off += 2;
        @memcpy(buf[off..][0..h.key.len], h.key);
        off += h.key.len;
        std.mem.writeInt(u16, buf[off..][0..2], @intCast(h.value.len), .little);
        off += 2;
        @memcpy(buf[off..][0..h.value.len], h.value);
        off += h.value.len;
    }
    return off;
}

/// decodeHeaders parses the wire format out of `buf` into `out`, returning the
/// number of headers. It fails on a malformed buffer or one with more than
/// `max_headers` entries.
pub fn decodeHeaders(buf: []const u8, out: []Header) !usize {
    if (buf.len < 2) return error.BadRequest;
    var off: usize = 0;
    const count = std.mem.readInt(u16, buf[off..][0..2], .little);
    off += 2;
    if (count > out.len) return error.BadRequest;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (off + 2 > buf.len) return error.BadRequest;
        const klen = std.mem.readInt(u16, buf[off..][0..2], .little);
        off += 2;
        if (off + klen + 2 > buf.len) return error.BadRequest;
        const key = buf[off..][0..klen];
        off += klen;
        const vlen = std.mem.readInt(u16, buf[off..][0..2], .little);
        off += 2;
        if (off + vlen > buf.len) return error.BadRequest;
        const value = buf[off..][0..vlen];
        off += vlen;
        out[i] = .{ .key = key, .value = value };
    }
    return i;
}

/// Service is the host side's HTTP capability: it turns a decoded request into
/// a response. The server owns the transport and calls this.
pub const Service = struct {
    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// do performs one request. `resp` is filled in on `OK`; its slices
        /// must stay valid until the server has serialized them.
        do: *const fn (ctx: ?*anyopaque, io: std.Io, req: HostRequest, resp: *HostResponse) WireError,
    };

    pub fn init(ctx: ?*anyopaque, vtable: *const VTable) Service {
        return .{ .ctx = ctx, .vtable = vtable };
    }

    pub fn do(self: Service, io: std.Io, req: HostRequest, resp: *HostResponse) WireError {
        return self.vtable.do(self.ctx, io, req, resp);
    }
};

/// Pending is a streamed request whose header has arrived and whose body is
/// being accumulated across chunks. The URL, path, and headers are copied out
/// of the shared request buffer because the guest reuses it for each chunk.
const Pending = struct {
    method: Method,
    url: []u8,
    path: []u8,
    headers_buf: []u8,
    headers: [max_headers]Header = undefined,
    headers_len: usize = 0,
    body_len: usize,
    body: std.array_list.Managed(u8),

    fn deinit(self: *Pending, alloc: std.mem.Allocator) void {
        alloc.free(self.url);
        alloc.free(self.path);
        alloc.free(self.headers_buf);
        self.body.deinit();
    }
};

/// Server is the host end: it polls the shared region, serves each published
/// request through a `Service`, and writes the reply back. Requests larger
/// than the shared request buffer are streamed: the guest publishes a header
/// with the total body length, then sends raw body chunks, which the server
/// accumulates before invoking the service.
pub const Server = struct {
    alloc: std.mem.Allocator,
    service: Service,
    ctrl: *Control,
    req: []u8,
    resp: []u8,
    pending: ?Pending = null,

    /// initInRam builds the server over its view of the shared region. The
    /// caller keeps the region (and the bytes behind it) alive.
    pub fn initInRam(alloc: std.mem.Allocator, service: Service, region: []u8) !Server {
        if (region.len < Layout.total) return error.RegionTooSmall;
        return .{
            .alloc = alloc,
            .service = service,
            .ctrl = Layout.ctrl(region),
            .req = Layout.req(region),
            .resp = Layout.resp(region),
        };
    }

    /// deinit releases any partially-streamed request still buffered.
    pub fn deinit(self: *Server) void {
        self.clearPending();
    }

    fn clearPending(self: *Server) void {
        if (self.pending) |*p| p.deinit(self.alloc);
        self.pending = null;
    }

    /// serve drains requests until the io is cancelled. The guest cannot wake
    /// the host (the two are separate processes, so their futexes do not
    /// match), so it polls with a short sleep.
    pub fn serve(self: *Server, io: std.Io) std.Io.Cancelable!void {
        while (true) {
            var served = false;
            while (self.tryServeOne(io)) served = true;
            if (!served) {
                std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch return error.Canceled;
            }
        }
    }

    /// tryServeOne serves at most one published state transition and reports
    /// whether it did.
    pub fn tryServeOne(self: *Server, io: std.Io) bool {
        const state: State = @fromBackingInt(@intCast(@atomicLoad(u32, &self.ctrl.state, .acquire)));
        switch (state) {
            .request => {
                var resp = HostResponse{};
                const err = self.handle(io, &resp);
                self.finishResponse(err, resp, false);
                return true;
            },
            .request_head => {
                const err = self.handleHead();
                if (err == .OK) {
                    self.ctrl.err = @backingInt(WireError.OK);
                    @atomicStore(u32, &self.ctrl.state, @backingInt(State.ack_head), .release);
                } else {
                    self.finishResponse(err, .{}, true);
                }
                return true;
            },
            .request_body => {
                var resp = HostResponse{};
                switch (self.handleBody(io, &resp)) {
                    .ack => {
                        self.ctrl.err = @backingInt(WireError.OK);
                        @atomicStore(u32, &self.ctrl.state, @backingInt(State.ack_body), .release);
                    },
                    .respond => |err| self.finishResponse(err, resp, true),
                }
                return true;
            },
            else => return false,
        }
    }

    fn finishResponse(self: *Server, err: WireError, resp: HostResponse, clear_pending: bool) void {
        const out: WireError = switch (err) {
            .OK => self.writeResponse(resp),
            else => err,
        };
        if (out != .OK) self.ctrl.resp_len = 0;
        self.ctrl.err = @backingInt(out);
        if (clear_pending) self.clearPending();
        @atomicStore(u32, &self.ctrl.state, @backingInt(State.response), .release);
    }

    /// handle decodes the published request and runs it through the service.
    fn handle(self: *Server, io: std.Io, resp: *HostResponse) WireError {
        const req_len: usize = @intCast(self.ctrl.req_len);
        if (req_len < @sizeOf(ReqHeader) or req_len > self.req.len) return .BadRequest;
        const bytes = self.req[0..req_len];
        const h = std.mem.bytesToValue(ReqHeader, bytes[0..@sizeOf(ReqHeader)]);
        if (h.method > @backingInt(Method.HEAD)) return .BadRequest;
        const method: Method = @fromBackingInt(@intCast(h.method));
        var off: usize = @sizeOf(ReqHeader);
        if (off + h.url_len + h.path_len + h.headers_len + h.body_len > bytes.len) return .BadRequest;
        const url = bytes[off..][0..h.url_len];
        off += h.url_len;
        const path = bytes[off..][0..h.path_len];
        off += h.path_len;
        const headers_bytes = bytes[off..][0..h.headers_len];
        off += h.headers_len;
        const body = bytes[off..][0..h.body_len];
        off += h.body_len;
        var headers: [max_headers]Header = undefined;
        const n = decodeHeaders(headers_bytes, &headers) catch return .BadRequest;
        return self.service.do(io, .{
            .method = method,
            .url = url,
            .path = path,
            .headers = headers[0..n],
            .body = body,
        }, resp);
    }

    /// handleHead parses a streamed request's header and stages copies of its
    /// metadata for the body chunks that follow.
    fn handleHead(self: *Server) WireError {
        if (self.pending != null) return .BadRequest;
        const req_len: usize = @intCast(self.ctrl.req_len);
        if (req_len < @sizeOf(ReqHeader) or req_len > self.req.len) return .BadRequest;
        const bytes = self.req[0..req_len];
        const h = std.mem.bytesToValue(ReqHeader, bytes[0..@sizeOf(ReqHeader)]);
        if (h.method > @backingInt(Method.HEAD)) return .BadRequest;
        const method: Method = @fromBackingInt(@intCast(h.method));
        var off: usize = @sizeOf(ReqHeader);
        if (off + h.url_len + h.path_len + h.headers_len > bytes.len) return .BadRequest;
        const url = bytes[off..][0..h.url_len];
        off += h.url_len;
        const path = bytes[off..][0..h.path_len];
        off += h.path_len;
        const headers_bytes = bytes[off..][0..h.headers_len];
        if (h.body_len == 0) return .BadRequest;

        const url_copy = self.alloc.dupe(u8, url) catch return .Failed;
        const path_copy = self.alloc.dupe(u8, path) catch {
            self.alloc.free(url_copy);
            return .Failed;
        };
        const headers_copy = self.alloc.dupe(u8, headers_bytes) catch {
            self.alloc.free(path_copy);
            self.alloc.free(url_copy);
            return .Failed;
        };

        var pending = Pending{
            .method = method,
            .url = url_copy,
            .path = path_copy,
            .headers_buf = headers_copy,
            .body_len = h.body_len,
            .body = std.array_list.Managed(u8).init(self.alloc),
        };
        pending.headers_len = decodeHeaders(pending.headers_buf, &pending.headers) catch {
            self.alloc.free(headers_copy);
            self.alloc.free(path_copy);
            self.alloc.free(url_copy);
            return .BadRequest;
        };
        self.pending = pending;
        return .OK;
    }

    const BodyOutcome = union(enum) {
        ack: void,
        respond: WireError,
    };

    /// handleBody appends one body chunk. On the final chunk it invokes the
    /// service with the complete request.
    fn handleBody(self: *Server, io: std.Io, resp: *HostResponse) BodyOutcome {
        const pending = if (self.pending) |*p| p else return .{ .respond = .BadRequest };
        const chunk_len: usize = @intCast(self.ctrl.req_len);
        if (chunk_len > self.req.len) return .{ .respond = .BadRequest };
        if (pending.body.items.len + chunk_len > pending.body_len) return .{ .respond = .BadRequest };
        pending.body.appendSlice(self.req[0..chunk_len]) catch return .{ .respond = .Failed };
        if (pending.body.items.len < pending.body_len) return .{ .ack = {} };
        const err = self.service.do(io, .{
            .method = pending.method,
            .url = pending.url,
            .path = pending.path,
            .headers = pending.headers[0..pending.headers_len],
            .body = pending.body.items,
        }, resp);
        return .{ .respond = err };
    }

    /// writeResponse serializes `resp` into the response buffer, or reports
    /// that it did not fit.
    fn writeResponse(self: *Server, resp: HostResponse) WireError {
        const headers_len = serializedHeadersLen(resp.headers);
        const need = @sizeOf(RespHeader) + headers_len + resp.body.len;
        if (need > self.resp.len) return .TooLarge;
        const h = RespHeader{
            .status = resp.status,
            .headers_len = @intCast(headers_len),
            .body_len = @intCast(resp.body.len),
        };
        var off: usize = 0;
        @memcpy(self.resp[off..][0..@sizeOf(RespHeader)], std.mem.asBytes(&h));
        off += @sizeOf(RespHeader);
        off += encodeHeaders(self.resp[off..], resp.headers);
        @memcpy(self.resp[off..][0..resp.body.len], resp.body);
        off += resp.body.len;
        self.ctrl.resp_len = @intCast(off);
        return .OK;
    }
};

/// Client is the guest end: it serializes a request into the shared region,
/// waits for the host's reply, and decodes it.
pub const Client = struct {
    ctrl: *Control,
    req: []u8,
    resp: []u8,
    /// headers is scratch for decoding the reply's headers: it points into
    /// `resp`, and lives here so `do` can return a slice of it.
    headers: [max_headers]Header = undefined,

    /// init builds the client over its view of the shared region.
    pub fn init(region: []u8) !Client {
        if (region.len < Layout.total) return error.RegionTooSmall;
        return .{
            .ctrl = Layout.ctrl(region),
            .req = Layout.req(region),
            .resp = Layout.resp(region),
        };
    }

    /// do sends `req` and returns the reply, with header and body slices
    /// pointing into `resp`. The response is valid until the next `do`.
    /// Requests larger than the shared request buffer are streamed as a header
    /// followed by raw body chunks.
    pub fn do(self: *Client, io: std.Io, req: Request) !Response {
        const headers_len = serializedHeadersLen(req.headers);
        const header_len = @sizeOf(ReqHeader) + req.url.len + req.path.len + headers_len;
        if (header_len > self.req.len) return error.TooLarge;
        if (req.body.len > std.math.maxInt(u32)) return error.TooLarge;
        // The device is one request deep: a second request must wait for the
        // first reply, which `do` already did before returning.
        if (@atomicLoad(u32, &self.ctrl.state, .acquire) != @backingInt(State.idle)) return error.Failed;

        const streaming = header_len + req.body.len > self.req.len;
        var off: usize = 0;
        const h = ReqHeader{
            .method = @backingInt(req.method),
            .url_len = @intCast(req.url.len),
            .path_len = @intCast(req.path.len),
            .headers_len = @intCast(headers_len),
            .body_len = @intCast(req.body.len),
        };
        @memcpy(self.req[off..][0..@sizeOf(ReqHeader)], std.mem.asBytes(&h));
        off += @sizeOf(ReqHeader);
        @memcpy(self.req[off..][0..req.url.len], req.url);
        off += req.url.len;
        @memcpy(self.req[off..][0..req.path.len], req.path);
        off += req.path.len;
        off += encodeHeaders(self.req[off..], req.headers);

        if (!streaming) {
            @memcpy(self.req[off..][0..req.body.len], req.body);
            off += req.body.len;
            self.ctrl.req_len = @intCast(off);
            self.ctrl.err = @backingInt(WireError.OK);
            @atomicStore(u32, &self.ctrl.state, @backingInt(State.request), .release);
        } else {
            self.ctrl.req_len = @intCast(off);
            self.ctrl.err = @backingInt(WireError.OK);
            @atomicStore(u32, &self.ctrl.state, @backingInt(State.request_head), .release);
        }
        // The request is published: every exit path releases the device once
        // the response has been decoded (or an error abandons it).
        defer @atomicStore(u32, &self.ctrl.state, @backingInt(State.idle), .release);

        if (streaming) {
            try self.waitFor(io, State.ack_head);
            if (self.currentState() != .response) {
                var body_off: usize = 0;
                while (body_off < req.body.len) {
                    const chunk_len = @min(req.body.len - body_off, self.req.len);
                    @memcpy(self.req[0..chunk_len], req.body[body_off..][0..chunk_len]);
                    body_off += chunk_len;
                    self.ctrl.req_len = @intCast(chunk_len);
                    self.ctrl.err = @backingInt(WireError.OK);
                    @atomicStore(u32, &self.ctrl.state, @backingInt(State.request_body), .release);
                    try self.waitFor(io, State.ack_body);
                    if (self.currentState() == .response) break;
                }
            }
        } else {
            try self.waitFor(io, State.response);
        }
        return try self.readResponse();
    }

    fn currentState(self: *const Client) State {
        return @fromBackingInt(@intCast(@atomicLoad(u32, &self.ctrl.state, .acquire)));
    }

    /// waitFor polls until the host publishes `wanted` or a final response
    /// (which can arrive instead on an error or the final streamed chunk).
    fn waitFor(self: *Client, io: std.Io, wanted: State) !void {
        while (true) {
            const state = self.currentState();
            if (state == wanted or state == .response) return;
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch return error.NoResponse;
        }
    }

    fn readResponse(self: *Client) !Response {
        const wire: WireError = @fromBackingInt(@intCast(self.ctrl.err));
        const resp_len: usize = @intCast(self.ctrl.resp_len);
        try wire.asError();
        if (resp_len < @sizeOf(RespHeader) or resp_len > self.resp.len) return error.Failed;
        const bytes = self.resp[0..resp_len];
        const rh = std.mem.bytesToValue(RespHeader, bytes[0..@sizeOf(RespHeader)]);
        var roff: usize = @sizeOf(RespHeader);
        if (roff + rh.headers_len + rh.body_len > bytes.len) return error.Failed;
        const n = try decodeHeaders(bytes[roff..][0..rh.headers_len], &self.headers);
        roff += rh.headers_len;
        return .{
            .status = rh.status,
            .headers = self.headers[0..n],
            .body = bytes[roff..][0..rh.body_len],
        };
    }

};
