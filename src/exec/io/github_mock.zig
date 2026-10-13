//! github_mock.zig is a test-only in-memory GitHub Releases API server for
//! the github op tests. It serves the handful of endpoints the release upload
//! op uses: the release-by-tag GET (whose reply carries an upload_url
//! pointing back at this server), the release asset list GET, the asset
//! DELETE, and the asset upload POST. Every request (method, target,
//! authorization header, content-type header, body) is recorded for
//! assertions.
//!
//! Like http_mock and cloudflare_mock, it binds 127.0.0.1 on an ephemeral
//! port, serves exactly one request per connection, and runs its accept loop
//! as an io task so it can be canceled cleanly on deinit.
const std = @import("std");
const builtin = @import("builtin");
const net = std.Io.net;

/// Request is one recorded API call. The strings are owned by the mock's
/// allocator and freed on deinit.
pub const Request = struct {
    method: std.http.Method,
    /// target is the request target, e.g. "/repos/o/r/releases/tags/v1".
    target: []const u8,
    /// authorization is the Authorization header value, or "".
    authorization: []const u8,
    /// content_type is the Content-Type header value, or "".
    content_type: []const u8,
    /// body is the request body, or "".
    body: []const u8,

    pub fn find(requests: []const Request, method: std.http.Method, suffix: []const u8) ?*const Request {
        for (requests) |*r| {
            if (r.method == method and std.mem.endsWith(u8, r.target, suffix)) return r;
        }
        return null;
    }
};

pub const MockServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: net.Server,
    /// base_host is "http://127.0.0.1:<port>", which is also the API base:
    /// the GitHub REST API has no path prefix.
    base_host: []const u8,
    /// existing_assets are the asset names the list endpoint reports (with
    /// ids starting at 50), so the replace path can be exercised.
    existing_assets: []const []const u8 = &.{},
    /// fail_release makes the tag lookup answer 404.
    fail_release: bool = false,
    /// fail_assets makes the asset list answer 500.
    fail_assets: bool = false,
    /// next_asset_id is the id assigned to the next uploaded asset.
    next_asset_id: u64 = 100,
    requests: std.array_list.Managed(Request),
    task: ?std.Io.Future(std.Io.Cancelable!void) = null,
    stopped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// init binds an ephemeral listener on `host`. The listener does not
    /// accept until start() is called.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, host: []const u8) !MockServer {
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
            .requests = std.array_list.Managed(Request).init(allocator),
        };
    }

    pub fn deinit(self: *MockServer) void {
        self.stopped.store(true, .release);
        // Cancel the serve task cooperatively: this cancels its pending accept
        // on the io, unblocking it without needing a cross-thread socket close.
        if (self.task) |*t| _ = t.cancel(self.io) catch {};
        self.server.socket.close(self.io);

        for (self.requests.items) |r| {
            self.allocator.free(r.target);
            self.allocator.free(r.authorization);
            self.allocator.free(r.content_type);
            self.allocator.free(r.body);
        }
        self.requests.deinit();
        self.allocator.free(self.base_host);
        self.* = undefined;
    }

    /// base returns the REST API base URL for the mock.
    pub fn base(self: *const MockServer) []const u8 {
        return self.base_host;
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
        var recv_buf: [64 * 1024]u8 = undefined;
        var send_buf: [64 * 1024]u8 = undefined;
        var connection_reader = stream.reader(self.io, &recv_buf);
        var connection_writer = stream.writer(self.io, &send_buf);
        var server: std.http.Server = .init(&connection_reader.interface, &connection_writer.interface);

        // Serve exactly one request per connection and then close it, so each
        // response carries Connection: close and the client reconnects for the
        // next request.
        var request = server.receiveHead() catch return;
        self.handle(&request) catch return;
    }

    fn handle(self: *MockServer, request: *std.http.Server.Request) !void {
        // Head strings are invalidated once the body reader is created, so
        // capture what the record needs first.
        const method = request.head.method;
        const target = try self.allocator.dupe(u8, request.head.target);
        errdefer self.allocator.free(target);

        var authorization: []const u8 = "";
        var content_type: []const u8 = "";
        var it = request.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                authorization = try self.allocator.dupe(u8, h.value);
            } else if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                content_type = try self.allocator.dupe(u8, h.value);
            }
        }
        errdefer if (authorization.len > 0) self.allocator.free(authorization);
        errdefer if (content_type.len > 0) self.allocator.free(content_type);

        var body: []const u8 = "";
        var body_buf: [64 * 1024]u8 = undefined;
        if (method.requestHasBody()) {
            const len = request.head.content_length orelse 0;
            if (len > body_buf.len) return error.RequestTooLarge;
            // The reader's transfer buffer must not alias the destination.
            var transfer_buf: [4 * 1024]u8 = undefined;
            const reader = request.readerExpectNone(&transfer_buf);
            try reader.readSliceAll(body_buf[0..len]);
            body = try self.allocator.dupe(u8, body_buf[0..len]);
        }
        errdefer if (body.len > 0) self.allocator.free(body);

        try self.requests.append(.{
            .method = method,
            .target = target,
            .authorization = authorization,
            .content_type = content_type,
            .body = body,
        });
        self.respond(request, method, target, content_type, body) catch |err| {
            // A client that hung up mid-response is expected in the API-error
            // tests; don't write it to the passing test's stderr (see DEV.md).
            if (comptime !builtin.is_test) {
                std.log.warn("github mock: {s} {s}: {s}", .{ @tagName(method), target, @errorName(err) });
            }
        };
    }

    fn respond(self: *MockServer, request: *std.http.Server.Request, method: std.http.Method, target: []const u8, content_type: []const u8, body: []const u8) !void {
        if (method == .GET and std.mem.indexOf(u8, target, "/releases/tags/") != null) {
            if (self.fail_release) {
                return request.respond("{\"message\":\"Not Found\",\"documentation_url\":\"https://docs.github.com/rest\"}", .{
                    .status = .not_found,
                    .keep_alive = false,
                });
            }
            const owner = pathSegment(target, 2);
            const repo = pathSegment(target, 3);
            // The tag reached the mock percent-encoded; report it decoded, as
            // the API would.
            const tag_buf = try self.allocator.dupe(u8, pathSegment(target, 6));
            defer self.allocator.free(tag_buf);
            const tag = std.Uri.percentDecodeInPlace(tag_buf);
            var out = std.Io.Writer.Allocating.init(self.allocator);
            defer out.deinit();
            const w = &out.writer;
            try w.writeAll("{\"id\":1,\"tag_name\":");
            try std.json.Stringify.value(tag, .{}, w);
            try w.writeAll(",\"upload_url\":");
            const upload_url = try std.fmt.allocPrint(self.allocator, "{s}/repos/{s}/{s}/releases/1/assets{{?name,label}}", .{ self.base_host, owner, repo });
            defer self.allocator.free(upload_url);
            try std.json.Stringify.value(upload_url, .{}, w);
            try w.writeAll("}");
            return request.respond(out.written(), .{ .keep_alive = false });
        }

        if (method == .GET and std.mem.indexOf(u8, target, "/assets") != null) {
            if (self.fail_assets) {
                return request.respond("{\"message\":\"Internal Server Error\",\"documentation_url\":\"https://docs.github.com/rest\"}", .{
                    .status = .internal_server_error,
                    .keep_alive = false,
                });
            }
            // The list endpoint: report the configured existing names.
            var out = std.Io.Writer.Allocating.init(self.allocator);
            defer out.deinit();
            const w = &out.writer;
            try w.writeByte('[');
            for (self.existing_assets, 0..) |name, i| {
                if (i > 0) try w.writeByte(',');
                try w.print("{{\"id\":{d},\"name\":", .{50 + i});
                try std.json.Stringify.value(name, .{}, w);
                try w.writeByte('}');
            }
            try w.writeByte(']');
            return request.respond(out.written(), .{ .keep_alive = false });
        }

        if (method == .DELETE and std.mem.indexOf(u8, target, "/releases/assets/") != null) {
            return request.respond("", .{ .status = .no_content, .keep_alive = false });
        }

        if (method == .POST and std.mem.indexOf(u8, target, "/assets?name=") != null) {
            const raw_name = queryValue(target, "name") orelse "";
            // The query value is percent-encoded; the asset name the API
            // would report back is the decoded one (a subslice of the buffer).
            const name_buf = try self.allocator.dupe(u8, raw_name);
            defer self.allocator.free(name_buf);
            const name = std.Uri.percentDecodeInPlace(name_buf);

            const id = self.next_asset_id;
            self.next_asset_id += 1;
            var out = std.Io.Writer.Allocating.init(self.allocator);
            defer out.deinit();
            const w = &out.writer;
            try w.print("{{\"id\":{d},\"name\":", .{id});
            try std.json.Stringify.value(name, .{}, w);
            try w.print(",\"size\":{d},\"content_type\":", .{body.len});
            try std.json.Stringify.value(content_type, .{}, w);
            try w.writeAll(",\"browser_download_url\":");
            const download_url = try std.fmt.allocPrint(self.allocator, "{s}/download/{s}", .{ self.base_host, name });
            defer self.allocator.free(download_url);
            try std.json.Stringify.value(download_url, .{}, w);
            try w.writeAll("}");
            return request.respond(out.written(), .{ .status = .created, .keep_alive = false });
        }

        return request.respond("{\"message\":\"Not Found\",\"documentation_url\":\"https://docs.github.com/rest\"}", .{
            .status = .not_found,
            .keep_alive = false,
        });
    }
};

// pathSegment returns the `n`th '/'-separated segment of `target`, or "".
fn pathSegment(target: []const u8, n: usize) []const u8 {
    var it = std.mem.splitScalar(u8, target, '/');
    var i: usize = 0;
    while (it.next()) |seg| : (i += 1) {
        if (i == n) return seg;
    }
    return "";
}

// queryValue returns the value of the `key` query parameter, still
// percent-encoded, or null when it is absent.
fn queryValue(target: []const u8, key: []const u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var it = std.mem.splitScalar(u8, target[q + 1 ..], '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
    }
    return null;
}
