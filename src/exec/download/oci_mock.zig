// oci_mock.zig is a test-only in-memory OCI registry server. It lets download
// tests pull a container image hermetically over HTTP, exercising the full
// bearer-token challenge and manifest/blob fetch paths in Registry, without
// hitting a real registry or the network.
//
// It binds 127.0.0.1 to an ephemeral port and serves a tiny hand-built image
// (one config blob and one layer blob) at the standard registry endpoints:
//
//   /v2/library/test/manifests/<hex>   - requires a Bearer token, 401 otherwise
//   /v2/library/test/blobs/<hex>       - requires a Bearer token, 401 otherwise
//   /token?service=..&scope=..         - returns a token
//
// The layer blob is intentionally not a valid tar/gzip: the executor stores
// layers verbatim into wantfs and only content-verifies them by digest, so the
// bytes just need to hash correctly.

const std = @import("std");
const net = std.Io.net;

const sha2 = std.crypto.hash.sha2;

// config_bytes is the image configuration blob content.
const config_bytes = "{\"architecture\":\"amd64\",\"os\":\"linux\"}";
// layer_bytes is the single image layer blob content.
const layer_bytes = "mock layer blob bytes\n";

pub const MockRegistry = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: net.Server,
    /// base_host is "http://127.0.0.1:<port>".
    base_host: []const u8,
    /// v2_base is the registry API root, "http://127.0.0.1:<port>/v2/".
    v2_base: []const u8,
    /// base is the repository base URL, e.g. ".../v2/library/test".
    base: []const u8,
    /// manifest is the OCI image manifest served for the image id.
    manifest: []const u8,
    /// manifest_digest is the lowercase hex SHA-256 of manifest.
    manifest_digest: []const u8,
    config_digest: []const u8,
    layer_digest: []const u8,
    task: ?std.Io.Future(std.Io.Cancelable!void) = null,
    stopped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// init binds an ephemeral listener on `host` (e.g. "127.0.0.1") and
    /// builds the in-memory image. The listener does not accept until start().
    pub fn init(allocator: std.mem.Allocator, io: std.Io, host: []const u8) !MockRegistry {
        var addr = try net.IpAddress.parse(host, 0);
        const server = try addr.listen(io, .{ .reuse_address = true });
        errdefer server.socket.close(io);

        const port = server.socket.address.getPort();
        const base_host = try std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ host, port });
        errdefer allocator.free(base_host);
        const v2_base = try std.fmt.allocPrint(allocator, "{s}/v2/", .{ base_host });
        errdefer allocator.free(v2_base);
        const base = try std.fmt.allocPrint(allocator, "{s}library/test", .{ v2_base });
        errdefer allocator.free(base);

        const config_hex = try hexAlloc(allocator, digestOf(config_bytes));
        errdefer allocator.free(config_hex);
        const layer_hex = try hexAlloc(allocator, digestOf(layer_bytes));
        errdefer allocator.free(layer_hex);

        const manifest = try std.fmt.allocPrint(
            allocator,
            "{{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\"," ++
                "\"config\":{{\"digest\":\"sha256:{s}\"}}," ++
                "\"layers\":[{{\"digest\":\"sha256:{s}\"}}]}}",
            .{ config_hex, layer_hex },
        );
        errdefer allocator.free(manifest);
        const manifest_hex = try hexAlloc(allocator, digestOf(manifest));
        errdefer allocator.free(manifest_hex);

        return .{
            .allocator = allocator,
            .io = io,
            .server = server,
            .base_host = base_host,
            .v2_base = v2_base,
            .base = base,
            .manifest = manifest,
            .manifest_digest = manifest_hex,
            .config_digest = config_hex,
            .layer_digest = layer_hex,
        };
    }

    pub fn deinit(self: *MockRegistry) void {
        self.stopped.store(true, .release);
        // Cancel the serve task cooperatively: this cancels its pending accept
        // on the io, unblocking it without needing a cross-thread socket close.
        if (self.task) |*t| _ = t.cancel(self.io) catch {};
        self.server.socket.close(self.io);

        self.allocator.free(self.base_host);
        self.allocator.free(self.v2_base);
        self.allocator.free(self.base);
        self.allocator.free(self.manifest);
        self.allocator.free(self.manifest_digest);
        self.allocator.free(self.config_digest);
        self.allocator.free(self.layer_digest);
        self.* = undefined;
    }

    /// start runs the accept-and-serve loop as an io task so it is driven by
    /// the same io as the client and can be cancelled cleanly on deinit.
    pub fn start(self: *MockRegistry) !void {
        self.task = try self.io.concurrent(MockRegistry.serve, .{self});
    }

    fn serve(self: *MockRegistry) std.Io.Cancelable!void {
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

    fn serveConnection(self: *MockRegistry, stream: net.Stream) void {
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
        // after the pull finishes, making shutdown deterministic.
        var request = server.receiveHead() catch return;
        self.handle(&request) catch return;
    }

    fn handle(self: *MockRegistry, request: *std.http.Server.Request) !void {
        const target = request.head.target;

        if (std.mem.startsWith(u8, target, "/token")) {
            try request.respond("{\"token\":\"sekret\"}", .{ .keep_alive = false });
            return;
        }

        if (!isAuthorized(request.head_buffer)) {
            const realm = try std.fmt.allocPrint(self.allocator, "Bearer realm=\"{s}/token\",service=\"test\",scope=\"repository:library/test:pull\"", .{self.base_host});
            defer self.allocator.free(realm);
            const headers = [_]std.http.Header{
                .{ .name = "WWW-Authenticate", .value = realm },
            };
            try request.respond("", .{ .status = .unauthorized, .keep_alive = false, .extra_headers = headers[0..] });
            return;
        }

        if (std.mem.startsWith(u8, target, "/v2/library/test/manifests/")) {
            try request.respond(self.manifest, .{ .keep_alive = false });
            return;
        }

        if (std.mem.startsWith(u8, target, "/v2/library/test/blobs/")) {
            const raw = target[std.mem.lastIndexOfScalar(u8, target, '/').? + 1 ..];
            // The client requests blobs as "<algo>:<hex>"; strip the algo prefix.
            const digest = if (std.mem.startsWith(u8, raw, "sha256:")) raw["sha256:".len..] else raw;
            if (std.mem.eql(u8, digest, self.config_digest)) {
                try request.respond(config_bytes, .{ .keep_alive = false });
                return;
            }
            if (std.mem.eql(u8, digest, self.layer_digest)) {
                try request.respond(layer_bytes, .{ .keep_alive = false });
                return;
            }
            try request.respond("not found", .{ .status = .not_found, .keep_alive = false });
            return;
        }

        try request.respond("not found", .{ .status = .not_found, .keep_alive = false });
    }
};

// isAuthorized reports whether the raw HTTP head carries an Authorization
// header (i.e. the client presented its Bearer token).
fn isAuthorized(head_buffer: []const u8) bool {
    var it = std.mem.splitSequence(u8, head_buffer, "\r\n");
    while (it.next()) |line| {
        var line_it = std.mem.splitScalar(u8, line, ':');
        const name = std.mem.trim(u8, line_it.next().?, " \t");
        if (std.ascii.eqlIgnoreCase(name, "authorization")) return true;
    }
    return false;
}

fn digestOf(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    sha2.Sha256.hash(data, &out, .{});
    return out;
}

fn hexAlloc(allocator: std.mem.Allocator, bytes: [32]u8) ![]const u8 {
    const hex = "0123456789abcdef";
    const out = try allocator.alloc(u8, 64);
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0xf];
    }
    return out;
}
