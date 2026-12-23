//! cloudflare_mock.zig is a test-only in-memory Cloudflare Pages API server
//! for the cloudflare op tests. It serves the handful of endpoints the Pages
//! deploy op uses: the upload-token GET, the asset
//! check-missing/upload/upsert-hashes POSTs, and deployment creation.
//! check-missing echoes the request's hashes back as missing, so the upload
//! path runs regardless of hash values. Every request (method, target,
//! authorization header, body) is recorded for assertions.
//!
//! Like http_mock and oci_mock, it binds 127.0.0.1 on an ephemeral port,
//! serves exactly one request per connection, and runs its accept loop as an
//! io task so it can be canceled cleanly on deinit.
const std = @import("std");
const builtin = @import("builtin");
const net = std.Io.net;

/// Request is one recorded API call. The strings are owned by the mock's
/// allocator and freed on deinit.
pub const Request = struct {
    method: std.http.Method,
    /// target is the request target, e.g. "/client/v4/accounts/a/pages/...".
    target: []const u8,
    /// authorization is the Authorization header value, or "".
    authorization: []const u8,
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
    /// base_host is "http://127.0.0.1:<port>"; the API base adds /client/v4.
    base_host: []const u8,
    /// api_base is the API base URL, matching cloudflare.default_api_base's
    /// shape (base_host + "/client/v4").
    api_base: []const u8,
    /// upload_token_json overrides the upload-token GET's response body. Set
    /// it to a failure envelope to make the op's first API call fail.
    upload_token_json: ?[]const u8 = null,
    /// deployment_json is the response body of the deployment POST.
    deployment_json: []const u8,
    /// jwt is the token the upload-token endpoint returns.
    jwt: []const u8 = "test-upload-jwt",
    requests: std.array_list.Managed(Request),
    task: ?std.Io.Future(std.Io.Cancelable!void) = null,
    stopped: std.atomic.Value(bool) = .init(false),

    /// init binds an ephemeral listener on `host`. The listener does not
    /// accept until start() is called.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, host: []const u8, deployment_json: []const u8) !MockServer {
        var addr = try net.IpAddress.parse(host, 0);
        const server = try addr.listen(io, .{ .reuse_address = true });
        errdefer server.socket.close(io);

        const port = server.socket.address.getPort();
        const base_host = try std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ host, port });
        errdefer allocator.free(base_host);
        const api_base = try std.fmt.allocPrint(allocator, "{s}/client/v4", .{base_host});
        errdefer allocator.free(api_base);

        return .{
            .allocator = allocator,
            .io = io,
            .server = server,
            .base_host = base_host,
            .api_base = api_base,
            .deployment_json = deployment_json,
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
            self.allocator.free(r.body);
        }
        self.requests.deinit();
        self.allocator.free(self.api_base);
        self.allocator.free(self.base_host);
        self.* = undefined;
    }

    /// base returns the Pages API base URL for the mock, matching
    /// cloudflare.default_api_base's shape.
    pub fn base(self: *const MockServer) []const u8 {
        return self.api_base;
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
        var it = request.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                authorization = try self.allocator.dupe(u8, h.value);
            }
        }
        errdefer if (authorization.len > 0) self.allocator.free(authorization);

        var body: []const u8 = "";
        if (method.requestHasBody()) {
            const len = request.head.content_length orelse 0;
            if (len > 2 * 1024 * 1024) return error.RequestTooLarge;
            if (len > 0) {
                const buf = try self.allocator.alloc(u8, len);
                errdefer self.allocator.free(buf);
                // The reader's transfer buffer must not alias the destination.
                var transfer_buf: [4 * 1024]u8 = undefined;
                const reader = request.readerExpectNone(&transfer_buf);
                try reader.readSliceAll(buf);
                body = buf;
            }
        }
        errdefer if (body.len > 0) self.allocator.free(body);

        try self.requests.append(.{
            .method = method,
            .target = target,
            .authorization = authorization,
            .body = body,
        });
        self.respond(request, method, target, body) catch |err| {
            // A client that hung up mid-response is expected in the API-error
            // tests; don't write it to the passing test's stderr (see DEV.md).
            if (comptime !builtin.is_test) {
                std.log.warn("cloudflare mock: {s} {s}: {s}", .{ @tagName(method), target, @errorName(err) });
            }
        };
    }

    fn respond(self: *MockServer, request: *std.http.Server.Request, method: std.http.Method, target: []const u8, body: []const u8) !void {
        if (method == .GET) {
            if (std.mem.endsWith(u8, target, "/upload-token")) {
                if (self.upload_token_json) |failure| return request.respond(failure, .{ .keep_alive = false });
                const out = try std.fmt.allocPrint(self.allocator, "{{\"success\":true,\"result\":{{\"jwt\":\"{s}\"}}}}", .{self.jwt});
                defer self.allocator.free(out);
                return request.respond(out, .{ .keep_alive = false });
            }
            return request.respond("{\"success\":false,\"errors\":[{\"code\":1,\"message\":\"not found\"}],\"result\":null}", .{ .keep_alive = false });
        }

        if (std.mem.endsWith(u8, target, "/check-missing")) {
            // Echo the requested hashes back as missing.
            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, body, .{}) catch
                return request.respond("{\"success\":true,\"result\":[]}", .{ .keep_alive = false });
            defer parsed.deinit();
            const hashes = switch (parsed.value) {
                .object => |o| o.get("hashes"),
                else => null,
            };
            var out = std.Io.Writer.Allocating.init(self.allocator);
            defer out.deinit();
            try out.writer.writeAll("{\"success\":true,\"result\":");
            if (hashes) |h| {
                try std.json.Stringify.value(h, .{}, &out.writer);
            } else {
                try out.writer.writeAll("[]");
            }
            try out.writer.writeAll("}");
            return request.respond(out.written(), .{ .keep_alive = false });
        }
        if (std.mem.endsWith(u8, target, "/assets/upload") or std.mem.endsWith(u8, target, "/upsert-hashes")) {
            return request.respond("{\"success\":true,\"result\":null}", .{ .keep_alive = false });
        }
        if (std.mem.endsWith(u8, target, "/deployments")) {
            return request.respond(self.deployment_json, .{ .keep_alive = false });
        }
        return request.respond("{\"success\":false,\"errors\":[{\"code\":1,\"message\":\"not found\"}],\"result\":null}", .{ .keep_alive = false });
    }
};
