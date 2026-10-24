// oci_mock.zig is a test-only in-memory OCI registry server. It lets OCI
// tests pull a container image hermetically over HTTP, exercising the full
// bearer-token challenge and manifest/blob fetch paths in Client, and push an
// OCI image layout back, exercising blob upload sessions and manifest PUTs.
//
// It binds 127.0.0.1 to an ephemeral port and serves a tiny hand-built image
// (one config blob and one layer blob) at the standard registry endpoints:
//
//   GET  /v2/library/test/manifests/<hex>     - requires a Bearer token
//   GET  /v2/library/test/blobs/<hex>         - requires a Bearer token
//   HEAD /v2/library/test/blobs/<digest>      - 200 when held, 404 otherwise
//   HEAD /v2/library/test/manifests/<ref>     - 200 when held, 404 otherwise
//   POST /v2/library/test/blobs/uploads/      - starts an upload session
//   PUT  /v2/library/test/blobs/uploads/<id>  - completes it (?digest=...)
//   PUT  /v2/library/test/manifests/<ref>     - stores a manifest
//   /token?service=..&scope=..                - returns a bearer token
//
// The layer blob is intentionally not a valid tar/gzip: the executor stores
// layers verbatim into wantfs and only content-verifies them by digest, so the
// bytes just need to hash correctly.
//
// Every served request (method, target, authorization) is recorded for
// assertions, and push tests can set `require_creds` to make the token
// endpoint demand the configured Basic credentials.

const std = @import("std");
const net = std.Io.net;

const sha2 = std.crypto.hash.sha2;

// config_bytes is the image configuration blob content.
const config_bytes = "{\"architecture\":\"amd64\",\"os\":\"linux\"}";
// layer_bytes is the single image layer blob content.
const layer_bytes = "mock layer blob bytes\n";

/// Request is one recorded registry call. The strings are owned by the mock's
/// allocator and freed on deinit.
pub const Request = struct {
    method: std.http.Method,
    /// target is the request target, e.g. "/v2/library/test/manifests/latest".
    target: []const u8,
    /// authorization is the Authorization header value, or "".
    authorization: []const u8,

    /// find returns the first recorded request of `method` whose target
    /// contains `needle`.
    pub fn find(requests: []const Request, method: std.http.Method, needle: []const u8) ?*const Request {
        for (requests) |*r| {
            if (r.method == method and std.mem.indexOf(u8, r.target, needle) != null) return r;
        }
        return null;
    }

    /// count returns how many recorded requests of `method` have a target
    /// containing `needle`.
    pub fn count(requests: []const Request, method: std.http.Method, needle: []const u8) usize {
        var n: usize = 0;
        for (requests) |r| {
            if (r.method == method and std.mem.indexOf(u8, r.target, needle) != null) n += 1;
        }
        return n;
    }
};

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
    /// require_creds makes the token endpoint demand username/password.
    require_creds: bool = false,
    username: []const u8 = "test-user",
    password: []const u8 = "test-pass",
    /// tags maps each pushed tag to the digest it resolves to.
    tags: std.StringHashMap([]const u8),
    /// pushed_blobs and pushed_manifests hold content uploaded by the client,
    /// keyed by content address ("sha256:<hex>").
    pushed_blobs: std.StringHashMap([]const u8),
    pushed_manifests: std.StringHashMap([]const u8),
    /// requests records every served request, plus per-endpoint counters.
    requests: std.array_list.Managed(Request),
    blob_heads: usize = 0,
    blob_uploads: usize = 0,
    manifest_heads: usize = 0,
    manifest_puts: usize = 0,
    upload_seq: usize = 0,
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
        const v2_base = try std.fmt.allocPrint(allocator, "{s}/v2/", .{base_host});
        errdefer allocator.free(v2_base);
        const base = try std.fmt.allocPrint(allocator, "{s}library/test", .{v2_base});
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
            .tags = std.StringHashMap([]const u8).init(allocator),
            .pushed_blobs = std.StringHashMap([]const u8).init(allocator),
            .pushed_manifests = std.StringHashMap([]const u8).init(allocator),
            .requests = std.array_list.Managed(Request).init(allocator),
        };
    }

    pub fn deinit(self: *MockRegistry) void {
        self.stopped.store(true, .release);
        // Cancel the serve task cooperatively: this cancels its pending accept
        // on the io, unblocking it without needing a cross-thread socket close.
        if (self.task) |*t| _ = t.cancel(self.io) catch {};
        self.server.socket.close(self.io);

        for (self.requests.items) |r| {
            self.allocator.free(r.target);
            self.allocator.free(r.authorization);
        }
        self.requests.deinit();

        var tags = self.tags;
        var tags_it = tags.iterator();
        while (tags_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        tags.deinit();

        self.freeMap(&self.pushed_blobs);
        self.freeMap(&self.pushed_manifests);

        self.allocator.free(self.base_host);
        self.allocator.free(self.v2_base);
        self.allocator.free(self.base);
        self.allocator.free(self.manifest);
        self.allocator.free(self.manifest_digest);
        self.allocator.free(self.config_digest);
        self.allocator.free(self.layer_digest);
        self.* = undefined;
    }

    fn freeMap(self: *MockRegistry, map: *std.StringHashMap([]const u8)) void {
        var it = map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        map.deinit();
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
        var recv_buf: [64 * 1024]u8 = undefined;
        var send_buf: [64 * 1024]u8 = undefined;
        var connection_reader = stream.reader(self.io, &recv_buf);
        var connection_writer = stream.writer(self.io, &send_buf);
        var server: std.http.Server = .init(&connection_reader.interface, &connection_writer.interface);

        // Serve exactly one request per connection and then close it, so each
        // response carries Connection: close and the client reconnects for the
        // next request. This keeps the serve loop from ever blocking in a read
        // after the request finishes, making shutdown deterministic.
        var request = server.receiveHead() catch return;
        self.handle(&request) catch return;
    }

    fn handle(self: *MockRegistry, request: *std.http.Server.Request) !void {
        // Head strings are invalidated once the body reader is created, so
        // capture what the record needs first.
        const method = request.head.method;
        const target = try self.allocator.dupe(u8, request.head.target);
        var target_owned = true;
        errdefer if (target_owned) self.allocator.free(target);

        const authorization: []const u8 = if (authorizationOf(request.head_buffer)) |value|
            try self.allocator.dupe(u8, value)
        else
            "";
        var auth_owned = authorization.len > 0;
        errdefer if (auth_owned) self.allocator.free(authorization);

        var body: []const u8 = "";
        var body_buf: [64 * 1024]u8 = undefined;
        if (method.requestHasBody()) {
            const len = request.head.content_length orelse 0;
            if (len > body_buf.len) return error.RequestTooLarge;
            var transfer_buf: [4 * 1024]u8 = undefined;
            const reader = request.readerExpectNone(&transfer_buf);
            try reader.readSliceAll(body_buf[0..len]);
            if (len > 0) body = try self.allocator.dupe(u8, body_buf[0..len]);
        }
        var body_owned = body.len > 0;
        errdefer if (body_owned) self.allocator.free(body);

        // The request log owns the target and authorization strings from here.
        try self.requests.append(.{ .method = method, .target = target, .authorization = authorization });
        target_owned = false;
        auth_owned = false;

        self.respond(request, method, target, authorization, body) catch |err| {
            // A client that hung up mid-response is expected in failure tests;
            // don't write it to the passing test's stderr (see DEV.md).
            if (err != error.ReadFailed and err != error.WriteFailed) return err;
        };
        if (body_owned) {
            self.allocator.free(body);
            body_owned = false;
        }
    }

    fn respond(self: *MockRegistry, request: *std.http.Server.Request, method: std.http.Method, target: []const u8, authorization: []const u8, body: []const u8) !void {
        if (std.mem.startsWith(u8, target, "/token")) {
            if (self.require_creds and !self.basicAuthorized(authorization)) {
                return request.respond("", .{ .status = .unauthorized, .keep_alive = false });
            }
            return request.respond("{\"token\":\"sekret\"}", .{ .keep_alive = false });
        }

        if (authorization.len == 0) {
            const realm = try std.fmt.allocPrint(self.allocator, "Bearer realm=\"{s}/token\",service=\"test\",scope=\"repository:library/test:pull,push\"", .{self.base_host});
            defer self.allocator.free(realm);
            const headers = [_]std.http.Header{
                .{ .name = "WWW-Authenticate", .value = realm },
            };
            return request.respond("", .{ .status = .unauthorized, .keep_alive = false, .extra_headers = headers[0..] });
        }

        if (std.mem.startsWith(u8, target, blobs_uploads_prefix)) {
            if (method == .POST) {
                self.upload_seq += 1;
                var loc_buf: [128]u8 = undefined;
                const location = try std.fmt.bufPrint(&loc_buf, "{s}/v2/library/test/blobs/uploads/{d}", .{ self.base_host, self.upload_seq });
                const headers = [_]std.http.Header{
                    .{ .name = "Location", .value = location },
                };
                return request.respond("", .{ .status = .accepted, .keep_alive = false, .extra_headers = headers[0..] });
            }
            if (method == .PUT) {
                self.blob_uploads += 1;
                const digest = queryParam(target, "digest") orelse
                    return request.respond("missing digest", .{ .status = .bad_request, .keep_alive = false });
                if (!digestMatches(body, digest)) {
                    return request.respond("digest mismatch", .{ .status = .bad_request, .keep_alive = false });
                }
                try self.putOwned(&self.pushed_blobs, digest, body);
                const headers = [_]std.http.Header{
                    .{ .name = "Docker-Content-Digest", .value = digest },
                };
                return request.respond("", .{ .status = .created, .keep_alive = false, .extra_headers = headers[0..] });
            }
            return request.respond("method not allowed", .{ .status = .method_not_allowed, .keep_alive = false });
        }

        if (std.mem.startsWith(u8, target, manifests_prefix)) {
            const ref = target[manifests_prefix.len..];
            switch (method) {
                .GET => return request.respond(self.manifest, .{ .keep_alive = false }),
                .HEAD => {
                    self.manifest_heads += 1;
                    const digest = self.manifestDigest(ref) orelse
                        return request.respond("", .{ .status = .not_found, .keep_alive = false });
                    const headers = [_]std.http.Header{
                        .{ .name = "Docker-Content-Digest", .value = digest },
                    };
                    return request.respond("", .{ .keep_alive = false, .extra_headers = headers[0..] });
                },
                .PUT => {
                    self.manifest_puts += 1;
                    const computed = try std.fmt.allocPrint(self.allocator, "sha256:{s}", .{hexOf(body)});
                    defer self.allocator.free(computed);
                    try self.putOwned(&self.pushed_manifests, computed, body);
                    // A tag reference records where the tag now points; a
                    // digest reference just stores the document.
                    if (!std.mem.startsWith(u8, ref, "sha256:")) {
                        try self.putTag(ref, computed);
                    }
                    const headers = [_]std.http.Header{
                        .{ .name = "Docker-Content-Digest", .value = computed },
                    };
                    return request.respond("", .{ .status = .created, .keep_alive = false, .extra_headers = headers[0..] });
                },
                else => {},
            }
            return request.respond("method not allowed", .{ .status = .method_not_allowed, .keep_alive = false });
        }

        if (std.mem.startsWith(u8, target, blobs_prefix)) {
            const ref = target[blobs_prefix.len..];
            const hex = if (std.mem.startsWith(u8, ref, "sha256:")) ref["sha256:".len..] else ref;
            switch (method) {
                .GET => {
                    if (std.mem.eql(u8, hex, self.config_digest)) {
                        return request.respond(config_bytes, .{ .keep_alive = false });
                    }
                    if (std.mem.eql(u8, hex, self.layer_digest)) {
                        return request.respond(layer_bytes, .{ .keep_alive = false });
                    }
                    if (self.pushed_blobs.get(ref)) |data| {
                        return request.respond(data, .{ .keep_alive = false });
                    }
                    return request.respond("not found", .{ .status = .not_found, .keep_alive = false });
                },
                .HEAD => {
                    self.blob_heads += 1;
                    if (self.hasBlob(ref)) return request.respond("", .{ .keep_alive = false });
                    return request.respond("", .{ .status = .not_found, .keep_alive = false });
                },
                else => {},
            }
            return request.respond("method not allowed", .{ .status = .method_not_allowed, .keep_alive = false });
        }

        try request.respond("not found", .{ .status = .not_found, .keep_alive = false });
    }

    // hasBlob reports whether the repository holds the blob `ref`
    // ("sha256:<hex>"), including the fixture image's own blobs.
    fn hasBlob(self: *MockRegistry, ref: []const u8) bool {
        const hex = if (std.mem.startsWith(u8, ref, "sha256:")) ref["sha256:".len..] else ref;
        if (std.mem.eql(u8, hex, self.config_digest)) return true;
        if (std.mem.eql(u8, hex, self.layer_digest)) return true;
        return self.pushed_blobs.contains(ref);
    }

    // manifestDigest resolves `ref` (a tag or a "sha256:<hex>" digest) to the
    // digest the repository holds it under, or null when it does not know it.
    fn manifestDigest(self: *MockRegistry, ref: []const u8) ?[]const u8 {
        if (std.mem.startsWith(u8, ref, "sha256:")) {
            const hex = ref["sha256:".len..];
            if (std.mem.eql(u8, hex, self.manifest_digest)) return ref;
            if (self.pushed_manifests.contains(ref)) return ref;
            return null;
        }
        if (self.tags.get(ref)) |digest| return digest;
        return null;
    }

    fn putOwned(self: *MockRegistry, map: *std.StringHashMap([]const u8), key: []const u8, value: []const u8) !void {
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);
        if (try map.fetchPut(key_copy, value_copy)) |old| {
            // The map kept its own key on an overwrite; the passed copy was
            // not stored, and only the replaced value is now unreferenced.
            self.allocator.free(key_copy);
            self.allocator.free(old.value);
        }
    }

    fn putTag(self: *MockRegistry, tag: []const u8, digest: []const u8) !void {
        try self.putOwned(&self.tags, tag, digest);
    }

    /// setTag points `tag` at `digest` without an upload: the state another
    /// client would have left behind. Tests use it to exercise a re-tag.
    pub fn setTag(self: *MockRegistry, tag: []const u8, digest: []const u8) !void {
        try self.putOwned(&self.tags, tag, digest);
    }

    // basicAuthorized reports whether the Authorization header value matches
    // the configured Basic credentials.
    fn basicAuthorized(self: *MockRegistry, authorization: []const u8) bool {
        var raw_buf: [256]u8 = undefined;
        const raw = std.fmt.bufPrint(&raw_buf, "{s}:{s}", .{ self.username, self.password }) catch return false;
        var enc_buf: [512]u8 = undefined;
        const b64 = std.base64.standard.Encoder.encode(&enc_buf, raw);
        var expected_buf: [600]u8 = undefined;
        const expected = std.fmt.bufPrint(&expected_buf, "Basic {s}", .{b64}) catch return false;
        return std.mem.eql(u8, authorization, expected);
    }
};

const blobs_prefix = "/v2/library/test/blobs/";
const blobs_uploads_prefix = "/v2/library/test/blobs/uploads";
const manifests_prefix = "/v2/library/test/manifests/";

// authorizationOf returns the Authorization header value from a raw HTTP
// head, or null when there is none.
fn authorizationOf(head_buffer: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, head_buffer, "\r\n");
    while (it.next()) |line| {
        var line_it = std.mem.splitScalar(u8, line, ':');
        const name = std.mem.trim(u8, line_it.next().?, " \t");
        if (std.ascii.eqlIgnoreCase(name, "authorization")) return std.mem.trim(u8, line_it.rest(), " \t");
    }
    return null;
}

// queryParam reads one query parameter out of a request target, or null when
// there is none.
fn queryParam(target: []const u8, key: []const u8) ?[]const u8 {
    const question = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var it = std.mem.splitScalar(u8, target[question + 1 ..], '&');
    while (it.next()) |param| {
        const eq = std.mem.indexOfScalar(u8, param, '=') orelse continue;
        if (std.mem.eql(u8, param[0..eq], key)) return param[eq + 1 ..];
    }
    return null;
}

// digestMatches reports whether `data`'s sha256 hex digest matches the
// "sha256:<hex>" content address `digest`.
fn digestMatches(data: []const u8, digest: []const u8) bool {
    if (!std.mem.startsWith(u8, digest, "sha256:")) return false;
    const hex = digest["sha256:".len..];
    if (hex.len != 64) return false;
    const actual = hexOf(data);
    return std.mem.eql(u8, &actual, hex);
}

// hexOf returns the lowercase hex SHA-256 digest of `data`.
fn hexOf(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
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
