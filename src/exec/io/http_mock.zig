// http_mock.zig is a test-only in-memory HTTP server for the download tests.
// It serves one fixed byte payload at every path over HTTP with HEAD support
// and byte-range handling, so the multi-URL parallel download path can be
// exercised hermetically over loopback. The `reject_head` and `ignore_range`
// switches disable the two features the parallel path depends on, so the
// tests can cover the fallback to plain full-body GETs.
//
// Like oci_mock, it binds 127.0.0.1 on an ephemeral port, serves exactly one
// request per connection, and runs its accept loop as an io task so it can be
// canceled cleanly on deinit.

const std = @import("std");
const net = std.Io.net;

pub const MockServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: net.Server,
    /// base_host is "http://127.0.0.1:<port>".
    base_host: []const u8,
    /// content is the payload served at every path.
    content: []const u8,
    /// reject_head makes HEAD requests answer 405 instead of the headers.
    reject_head: bool = false,
    /// ignore_range makes GET answer 200 with the full body even when a Range
    /// header is present, like a server with no byte-range support.
    ignore_range: bool = false,
    /// head_count, range_count, and full_count count the requests served by
    /// kind (HEAD, 206 partial GET, and everything else) so tests can assert
    /// which download path actually ran.
    head_count: std.atomic.Value(usize) = .init(0),
    range_count: std.atomic.Value(usize) = .init(0),
    full_count: std.atomic.Value(usize) = .init(0),
    task: ?std.Io.Future(std.Io.Cancelable!void) = null,
    stopped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// init binds an ephemeral listener on `host` (e.g. "127.0.0.1"). The
    /// listener does not accept until start() is called.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, host: []const u8, content: []const u8) !MockServer {
        var addr = try net.IpAddress.parse(host, 0);
        const server = try addr.listen(io, .{ .reuse_address = true });
        errdefer server.socket.close(io);

        const port = server.socket.address.getPort();
        const base_host = try std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ host, port });
        errdefer allocator.free(base_host);

        return .{
            .allocator = allocator,
            .io = io,
            .server = server,
            .base_host = base_host,
            .content = content,
        };
    }

    pub fn deinit(self: *MockServer) void {
        self.stopped.store(true, .release);
        // Cancel the serve task cooperatively: this cancels its pending accept
        // on the io, unblocking it without needing a cross-thread socket close.
        if (self.task) |*t| _ = t.cancel(self.io) catch {};
        self.server.socket.close(self.io);

        self.allocator.free(self.base_host);
        self.* = undefined;
    }

    /// start runs the accept-and-serve loop as an io task so it is driven by
    /// the same io as the client and can be cancelled cleanly on deinit.
    pub fn start(self: *MockServer) !void {
        self.task = try self.io.concurrent(MockServer.serve, .{self});
    }

    fn serve(self: *MockServer) std.Io.Cancelable!void {
        while (!self.stopped.load(.acquire)) {
            const stream = self.server.accept(self.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
            if (self.stopped.load(.acquire)) {
                var s = stream;
                s.close(self.io);
                return;
            }
            self.serveConnection(stream);
        }
    }

    fn serveConnection(self: *MockServer, stream: net.Stream) void {
        defer {
            var s = stream;
            s.close(self.io);
        }
        var recv_buf: [8192]u8 = undefined;
        var send_buf: [8192]u8 = undefined;
        var connection_reader = stream.reader(self.io, &recv_buf);
        var connection_writer = stream.writer(self.io, &send_buf);
        var server: std.http.Server = .init(&connection_reader.interface, &connection_writer.interface);

        // Serve exactly one request per connection and then close it, so each
        // response carries Connection: close and the client reconnects for the
        // next request. This keeps the serve loop from ever blocking in a read
        // after the download finishes, making shutdown deterministic.
        var request = server.receiveHead() catch return;
        self.handle(&request) catch return;
    }

    fn handle(self: *MockServer, request: *std.http.Server.Request) !void {
        if (request.head.method == .HEAD) {
            _ = self.head_count.fetchAdd(1, .monotonic);
            if (self.reject_head) {
                try request.respond("", .{ .status = .method_not_allowed, .keep_alive = false });
                return;
            }
            try request.respond(self.content, .{ .keep_alive = false });
            return;
        }
        if (request.head.method != .GET) {
            _ = self.full_count.fetchAdd(1, .monotonic);
            try request.respond("", .{ .status = .method_not_allowed, .keep_alive = false });
            return;
        }

        const range = if (self.ignore_range) null else rangeOf(request);
        if (range) |r| {
            if (r.start >= self.content.len) {
                _ = self.full_count.fetchAdd(1, .monotonic);
                try request.respond("", .{ .status = .range_not_satisfiable, .keep_alive = false });
                return;
            }
            _ = self.range_count.fetchAdd(1, .monotonic);
            const end = @min(r.end, self.content.len - 1);
            const slice = self.content[r.start .. end + 1];
            var cr_buf: [64]u8 = undefined;
            const content_range = try std.fmt.bufPrint(&cr_buf, "bytes {d}-{d}/{d}", .{ r.start, end, self.content.len });
            const headers = [_]std.http.Header{.{ .name = "content-range", .value = content_range }};
            try request.respond(slice, .{
                .status = .partial_content,
                .keep_alive = false,
                .extra_headers = &headers,
            });
            return;
        }

        _ = self.full_count.fetchAdd(1, .monotonic);
        try request.respond(self.content, .{ .keep_alive = false });
    }
};

// rangeOf parses the request's Range header ("bytes=start-end", end
// inclusive) into a start/end pair, or null when there is no such header.
fn rangeOf(request: *std.http.Server.Request) ?struct { start: usize, end: usize } {
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "range")) continue;
        var value = std.mem.trim(u8, header.value, " \t");
        if (!std.mem.startsWith(u8, value, "bytes=")) return null;
        value = value["bytes=".len..];
        const dash = std.mem.findScalar(u8, value, '-') orelse return null;
        const start = std.fmt.parseInt(usize, value[0..dash], 10) catch return null;
        const end: usize = if (dash + 1 < value.len)
            std.fmt.parseInt(usize, value[dash + 1 ..], 10) catch return null
        else
            std.math.maxInt(usize);
        return .{ .start = start, .end = end };
    }
    return null;
}

/// Blackhole is a mirror that cannot be connected to: a loopback listener
/// with `kernel_backlog = 0` whose single accept-queue slot is already taken
/// by `filler`, so every later connect SYN is dropped and the handshake never
/// completes. It lets the download timeout tests exercise a dead mirror
/// hermetically, without a routable address that silently drops traffic.
///
/// This leans on Linux dropping SYNs for a full accept queue; other kernels
/// may complete the handshake anyway, so tests using it gate on
/// `builtin.os.tag == .linux`.
pub const Blackhole = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: net.Server,
    /// address is the bound loopback address (port included): connecting here
    /// hangs, which the tests can use directly instead of parsing base_host.
    address: net.IpAddress,
    /// filler is the completed connection occupying the accept queue; it is
    /// never accepted, and stays open so the queue stays full.
    filler: net.Stream,
    /// base_host is "http://127.0.0.1:<port>"; nothing ever answers there.
    base_host: []const u8,

    /// init binds an ephemeral loopback listener on `host` and fills its
    /// accept queue. A connect to the returned base_host hangs until its own
    /// timeout.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, host: []const u8) !Blackhole {
        var addr = try net.IpAddress.parse(host, 0);
        var server = try addr.listen(io, .{ .kernel_backlog = 0, .reuse_address = true });
        errdefer server.deinit(io);

        const address = server.socket.address;
        const base_host = try std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ host, address.getPort() });
        errdefer allocator.free(base_host);

        return .{
            .allocator = allocator,
            .io = io,
            .server = server,
            .address = address,
            // The first connect completes; it is the queue slot everything
            // after it piles up behind.
            .filler = try address.connect(io, .{ .mode = .stream }),
            .base_host = base_host,
        };
    }

    pub fn deinit(self: *Blackhole) void {
        var filler = self.filler;
        filler.close(self.io);
        self.server.deinit(self.io);
        self.allocator.free(self.base_host);
        self.* = undefined;
    }
};
