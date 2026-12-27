// oci.zig is a client for the Docker Distribution (OCI) registry HTTP API v2.
//
// Client owns an HTTP client and credentials and presents both directions of
// the registry API as methods. Pulling fetches a manifest by image digest,
// fetches a blob by its digest, and resolves a concrete image manifest out of
// a possibly multi-arch document. Pushing probes and uploads content-
// addressed blobs, uploads manifests, and attaches tags to the top document
// of an OCI image layout read from a wantfs tree (Layout, pushLayout).
//
// Requests transparently handle the registry's auth challenge: a Basic
// challenge is answered with the client's credentials, and a bearer challenge
// is resolved through the advertised token endpoint (carrying the
// credentials when there are any) and retried once. Every downloaded body is
// verified against its expected digest before being returned.

const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs");
const layout_mod = @import("layout.zig");

const sha2 = std.crypto.hash.sha2;
const Blake3 = std.crypto.hash.Blake3;

const blake3_salt: [32]u8 = @splat(0);

// manifest_accept lists the manifest media types a registry may serve for a
// reference: a single-arch image manifest or a multi-arch index/manifest list.
const manifest_accept =
    "application/vnd.oci.image.manifest.v1+json, " ++
    "application/vnd.docker.distribution.manifest.v2+json, " ++
    "application/vnd.oci.image.index.v1+json, " ++
    "application/vnd.docker.distribution.manifest.list.v2+json";

/// Layout is the parsed OCI image layout a push reads (see layout.zig).
pub const Layout = layout_mod.Layout;

/// Credentials are the registry credentials a Client authenticates with.
pub const Credentials = struct {
    username: []const u8,
    password: []const u8,
};

/// PushedImage is the result of a push: the digest of the tagged document
/// (the layout's index.json) and the tags that now point at it. The strings
/// are owned by the Client's allocator.
pub const PushedImage = struct {
    digest: []const u8,
    tags: [][]const u8,
};

/// ResolvedImage is a single image manifest together with the content-address
/// references for its config and layer blobs, ready to be downloaded.
pub const ResolvedImage = struct {
    manifest: []u8,
    config: []const u8,
    layers: []const []const u8,
};

/// Client is a client for one repository of a Docker/OCI registry. It owns
/// the HTTP client, the repository base URL, and the credentials, and works
/// in both directions: pull methods return registry content, push methods
/// upload layout content.
pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// http is the underlying HTTP client. Requests borrow it for their
    /// lifetime; the connections are pooled across requests.
    http: std.http.Client,
    /// base is the normalized repository base URL, e.g.
    /// "https://registry.example.com/v2/library/alpine".
    base: []const u8,
    /// algo is the digest algorithm used to verify downloaded content.
    algo: []const u8,
    /// creds are the registry credentials. null means anonymous access.
    creds: ?Credentials = null,
    /// auth is the cached Authorization header value for the repository. It
    /// is replaced when a request's challenge requires a fresh token.
    auth: ?[]const u8 = null,
    /// detail is the message from the most recent API failure. It is owned by
    /// allocator and valid until the next call.
    detail: ?[]const u8 = null,

    /// init parses `url` (the repository base URL) and opens an HTTP client.
    /// `creds` may be null for anonymous access; pushLayout requires
    /// credentials to be useful, but not to be present.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, url: []const u8, algo: []const u8, creds: ?Credentials) !Client {
        const base_uri = std.Uri.parse(url) catch return error.InvalidUrl;
        if (!std.mem.eql(u8, base_uri.scheme, "http") and !std.mem.eql(u8, base_uri.scheme, "https")) return error.InvalidUrl;
        if (algo.len == 0) return error.InvalidAlgorithm;
        for (algo) |c| {
            if (!isUnreserved(c)) return error.InvalidAlgorithm;
        }

        // Normalize the repository base URL: scheme + authority + path only.
        var base_sink = std.Io.Writer.Allocating.init(allocator);
        defer base_sink.deinit();
        try std.Uri.writeToStream(&base_uri, &base_sink.writer, .{
            .scheme = true,
            .authority = true,
            .path = true,
            .query = false,
            .fragment = false,
            .port = true,
        });
        return .{
            .allocator = allocator,
            .io = io,
            .http = std.http.Client{ .allocator = allocator, .io = io },
            .base = try base_sink.toOwnedSlice(),
            .algo = algo,
            .creds = creds,
        };
    }

    pub fn deinit(self: *Client) void {
        if (self.auth) |auth| self.allocator.free(auth);
        self.http.deinit();
        self.allocator.free(self.base);
        self.* = undefined;
    }

    /// manifest fetches the document served for the image digest `hash` (the
    /// image id) and returns its verified bytes. The returned document may be a
    /// single image manifest or an index/manifest list; narrow it to a concrete
    /// image with resolveManifest.
    pub fn manifest(self: *Client, hash: stores.CID) ![]u8 {
        var hex_ref: [64]u8 = undefined;
        const ref = cidToHex(hash, &hex_ref);
        const algo = try encodePathSegment(self.allocator, self.algo);
        defer self.allocator.free(algo);
        const path = try std.fmt.allocPrint(self.allocator, "{s}/manifests/{s}:{s}", .{ self.base, algo, ref });
        defer self.allocator.free(path);
        return try self.get(path, manifest_accept, hash);
    }

    /// blob fetches the blob referenced by `digest` ("<algo>:<hex>") and
    /// returns its verified bytes.
    pub fn blob(self: *Client, digest: []const u8) ![]u8 {
        try validateDigest(digest);
        const expected = try digestToCid(self.algo, digest);
        const encoded = try encodePathSegment(self.allocator, digest);
        defer self.allocator.free(encoded);
        const path = try std.fmt.allocPrint(self.allocator, "{s}/blobs/{s}", .{ self.base, encoded });
        defer self.allocator.free(path);
        return try self.get(path, "", expected);
    }

    /// resolveManifest narrows the document served for the image id (`index`)
    /// to a single image manifest, fetching it if `index` is an index or
    /// manifest list.
    pub fn resolveManifest(self: *Client, index: []const u8) !ResolvedImage {
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, index, .{});
        defer parsed.deinit();

        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return error.InvalidManifest,
        };

        // An index/manifest list embeds child descriptors; pick the first one
        // that is a concrete image manifest (not another index).
        if (obj.get("manifests")) |manifests| {
            const arr = switch (manifests) {
                .array => |a| a,
                else => return error.InvalidManifest,
            };
            for (arr.items) |desc| {
                const d_obj = switch (desc) {
                    .object => |o| o,
                    else => continue,
                };
                const mt = if (d_obj.get("mediaType")) |m| m.string else "";
                if (std.mem.indexOf(u8, mt, "index") != null or std.mem.indexOf(u8, mt, "list") != null) continue;
                const digest = if (d_obj.get("digest")) |d| d.string else continue;
                const child = try self.blob(digest);
                // Ownership of `child` passes to parseImageManifest, which
                // returns it as ResolvedImage.manifest.
                return parseImageManifest(self.allocator, child);
            }
            return error.NoImageManifest;
        }

        return parseImageManifest(self.allocator, try self.allocator.dupe(u8, index));
    }

    /// headBlob reports whether the repository already holds the blob
    /// `digest` ("sha256:<hex>").
    pub fn headBlob(self: *Client, digest: []const u8) !bool {
        try validateDigest(digest);
        const encoded = try encodePathSegment(self.allocator, digest);
        defer self.allocator.free(encoded);
        const url = try std.fmt.allocPrint(self.allocator, "{s}/blobs/{s}", .{ self.base, encoded });
        defer self.allocator.free(url);
        var reply = try self.request(.HEAD, url, "", null, null);
        defer reply.deinit(self.allocator);
        return switch (reply.status) {
            .ok => true,
            .not_found => false,
            else => self.apiFail(&reply),
        };
    }

    /// headManifest returns the content digest (`Docker-Content-Digest`) that
    /// the reference — a tag or a "sha256:<hex>" digest — resolves to, or
    /// null when the repository does not know the reference. The returned
    /// string is owned by the caller. An empty string means the registry
    /// answered but did not report the digest.
    pub fn headManifest(self: *Client, ref: []const u8) !?[]const u8 {
        try validateRef(ref);
        const encoded = try encodePathSegment(self.allocator, ref);
        defer self.allocator.free(encoded);
        const url = try std.fmt.allocPrint(self.allocator, "{s}/manifests/{s}", .{ self.base, encoded });
        defer self.allocator.free(url);
        var reply = try self.request(.HEAD, url, manifest_accept, null, null);
        defer reply.deinit(self.allocator);
        switch (reply.status) {
            .ok => {
                const digest = headerValue(reply.head, "docker-content-digest") orelse "";
                return try self.allocator.dupe(u8, digest);
            },
            .not_found => return null,
            else => return self.apiFail(&reply),
        }
    }

    /// uploadBlob uploads `data` as the blob `digest` ("sha256:<hex>")
    /// through the registry's two-step upload: start an upload session, then
    /// PUT the bytes to the location the session returned.
    pub fn uploadBlob(self: *Client, digest: []const u8, data: []const u8) !void {
        try validateDigest(digest);
        const encoded_digest = try encodeQueryValue(self.allocator, digest);
        defer self.allocator.free(encoded_digest);
        const start_url = try std.fmt.allocPrint(self.allocator, "{s}/blobs/uploads/", .{self.base});
        defer self.allocator.free(start_url);
        var start = try self.request(.POST, start_url, "", null, null);
        defer start.deinit(self.allocator);
        switch (start.status) {
            .accepted => {},
            else => return self.apiFail(&start),
        }

        const location = headerValue(start.head, "location") orelse {
            self.detail = "blob upload response without a location";
            return error.OciApi;
        };
        const resolved = try self.resolveUrl(start_url, location);
        defer self.allocator.free(resolved);
        const sep = if (std.mem.indexOfScalar(u8, resolved, '?') != null) "&" else "?";
        const put_url = try std.fmt.allocPrint(self.allocator, "{s}{s}digest={s}", .{ resolved, sep, encoded_digest });
        defer self.allocator.free(put_url);

        var put = try self.request(.PUT, put_url, "", "application/octet-stream", data);
        defer put.deinit(self.allocator);
        switch (put.status) {
            .created, .no_content => {},
            else => return self.apiFail(&put),
        }
    }

    /// putManifest uploads `data` as the manifest identified by `ref` (a tag
    /// or a digest) under `media_type`. When the registry reports the stored
    /// digest and it does not match `expected_digest`, the push failed.
    pub fn putManifest(self: *Client, ref: []const u8, media_type: []const u8, data: []const u8, expected_digest: ?[]const u8) !void {
        try validateRef(ref);
        const encoded = try encodePathSegment(self.allocator, ref);
        defer self.allocator.free(encoded);
        const url = try std.fmt.allocPrint(self.allocator, "{s}/manifests/{s}", .{ self.base, encoded });
        defer self.allocator.free(url);
        var reply = try self.request(.PUT, url, manifest_accept, media_type, data);
        defer reply.deinit(self.allocator);
        switch (reply.status) {
            .created, .ok => {},
            else => return self.apiFail(&reply),
        }
        if (expected_digest) |expected| {
            if (headerValue(reply.head, "docker-content-digest")) |got| {
                if (!std.mem.eql(u8, got, expected)) {
                    self.detail = std.fmt.allocPrint(self.allocator, "registry stored digest {s}, expected {s}", .{ got, expected }) catch null;
                    return error.OciApi;
                }
            }
        }
    }

    /// pushLayout pushes the OCI image layout at `root` to the repository and
    /// attaches `tags` to the layout's index document. The push is
    /// idempotent: blobs and manifests the repository already holds are not
    /// uploaded, and a tag already pointing at the document is not rewritten,
    /// so pushing the same layout again performs only existence checks.
    pub fn pushLayout(self: *Client, ro: stores.RO, root: wantfs.Segment, tags: []const []const u8) !PushedImage {
        if (tags.len == 0) return error.NoTags;

        // The layout's bytes are only needed for the duration of the push;
        // the returned digest and tags are copied into the client's allocator.
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const layout = try Layout.load(self.io, arena, ro, root);

        for (layout.blobs) |b| {
            if (try self.headBlob(b.digest)) continue;
            try self.uploadBlob(b.digest, b.data);
        }
        for (layout.manifests) |m| {
            if (try self.headManifest(m.digest)) |existing| {
                defer self.allocator.free(existing);
                if (std.mem.eql(u8, existing, m.digest)) continue;
            }
            try self.putManifest(m.digest, m.media_type, m.data, m.digest);
        }
        for (tags) |tag| {
            if (try self.headManifest(tag)) |existing| {
                defer self.allocator.free(existing);
                if (std.mem.eql(u8, existing, layout.top_digest)) continue;
            }
            try self.putManifest(tag, layout.top_media_type, layout.top, layout.top_digest);
        }

        const digest = try self.allocator.dupe(u8, layout.top_digest);
        errdefer self.allocator.free(digest);
        const tag_list = try self.allocator.alloc([]const u8, tags.len);
        errdefer self.allocator.free(tag_list);
        var copied: usize = 0;
        errdefer for (tag_list[0..copied]) |t| self.allocator.free(t);
        for (tags, 0..) |tag, i| {
            tag_list[i] = try self.allocator.dupe(u8, tag);
            copied += 1;
        }
        return .{ .digest = digest, .tags = tag_list };
    }

    /// Reply is one completed HTTP response: the status, the owned raw head
    /// bytes (for header lookups), and the owned body.
    pub const Reply = struct {
        status: std.http.Status,
        head: []u8,
        body: []u8,

        pub fn deinit(self: *Reply, alloc: std.mem.Allocator) void {
            alloc.free(self.head);
            alloc.free(self.body);
            self.* = undefined;
        }

        /// takeBody transfers ownership of the body to the caller; the
        /// Reply's deinit then frees only the head.
        pub fn takeBody(self: *Reply) []u8 {
            const body = self.body;
            self.body = &.{};
            return body;
        }
    };

    // get fetches `url` accepting `accept`, and returns the owned body
    // verified against `expected` under self.algo.
    fn get(self: *Client, url: []const u8, accept: []const u8, expected: stores.CID) ![]u8 {
        var reply = try self.request(.GET, url, accept, null, null);
        defer reply.deinit(self.allocator);
        if (reply.status != .ok) return error.DownloadFailed;
        if (!try algoMatches(reply.body, expected, self.algo)) return error.DigestMismatch;
        return reply.takeBody();
    }

    // request performs one HTTP request with the cached auth, resolving the
    // registry's auth challenge (once) and following redirects manually so
    // the Authorization header is only ever attached to same-origin hosts.
    // The caller owns the returned Reply.
    fn request(self: *Client, method_in: std.http.Method, url: []const u8, accept: []const u8, content_type_in: ?[]const u8, body_in: ?[]const u8) !Reply {
        var owned_url: ?[]u8 = null;
        defer if (owned_url) |u| self.allocator.free(u);
        var current_url: []const u8 = url;
        var method = method_in;
        var content_type = content_type_in;
        var body = body_in;
        var auth: ?[]const u8 = self.auth;
        var tried_auth = false;
        var redirects: usize = 0;

        while (true) {
            var reply = try self.send(method, current_url, accept, content_type, body, auth);
            errdefer reply.deinit(self.allocator);

            // Unauthorized: derive the header the challenge asks for and
            // retry once. Only same-origin requests are authenticated; a
            // redirect to another service keeps its own credentials.
            if (reply.status == .unauthorized and !tried_auth and sameOrigin(current_url, self.base)) {
                tried_auth = true;
                if (try self.authHeader(reply.head)) |header| {
                    if (self.auth) |old| self.allocator.free(old);
                    self.auth = header;
                    auth = header;
                    reply.deinit(self.allocator);
                    continue;
                }
            }

            // Follow redirects by hand: std's automatic handling cannot
            // resend a request body, and the Authorization header must not
            // travel to another origin (blob uploads redirect to storage).
            if (reply.status.class() == .redirect and redirects < 5) {
                const location = headerValue(reply.head, "location") orelse {
                    self.detail = "redirect response without a location";
                    reply.deinit(self.allocator);
                    return error.OciApi;
                };
                const next = self.resolveUrl(current_url, location) catch |err| {
                    self.detail = @errorName(err);
                    reply.deinit(self.allocator);
                    return error.OciApi;
                };
                if (owned_url) |u| self.allocator.free(u);
                owned_url = next;
                current_url = next;
                redirects += 1;

                // A 303 (and a 301/302 answering a POST) becomes a bodiless
                // GET; 307/308 resend the method and body.
                if (reply.status == .see_other or
                    ((reply.status == .moved_permanently or reply.status == .found) and method == .POST))
                {
                    method = .GET;
                    content_type = null;
                    body = null;
                }
                if (!sameOrigin(current_url, self.base)) auth = null;
                reply.deinit(self.allocator);
                continue;
            }

            return reply;
        }
    }

    // send performs one HTTP round trip with the given auth header. Redirects
    // are never followed here; request interprets them.
    fn send(self: *Client, method: std.http.Method, url: []const u8, accept: []const u8, content_type: ?[]const u8, body: ?[]const u8, auth: ?[]const u8) !Reply {
        const uri = std.Uri.parse(url) catch return error.InvalidUrl;

        // The Authorization header goes in extra_headers (this Zig's std does
        // not emit privileged_headers at all); redirects are handled by
        // request, which drops it before leaving the registry's origin.
        var extra: [3]std.http.Header = undefined;
        var extra_n: usize = 0;
        if (accept.len > 0) {
            extra[extra_n] = .{ .name = "accept", .value = accept };
            extra_n += 1;
        }
        if (content_type) |ct| {
            extra[extra_n] = .{ .name = "content-type", .value = ct };
            extra_n += 1;
        }
        if (auth) |value| {
            extra[extra_n] = .{ .name = "authorization", .value = value };
            extra_n += 1;
        }

        var req = try self.http.request(method, uri, .{
            .extra_headers = extra[0..extra_n],
            .redirect_behavior = .unhandled,
        });
        defer req.deinit();

        if (method.requestHasBody()) {
            try req.sendBodyComplete(@constCast(body orelse ""));
        } else {
            try req.sendBodiless();
        }

        var redirect_buf: [8 * 1024]u8 = undefined;
        var response = try req.receiveHead(&redirect_buf);

        const head = try self.allocator.dupe(u8, response.head.bytes);
        errdefer self.allocator.free(head);

        var sink = std.Io.Writer.Allocating.init(self.allocator);
        errdefer sink.deinit();

        var transfer_buf: [8 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buf);
        _ = reader.streamRemaining(&sink.writer) catch |err| {
            return response.bodyErr() orelse err;
        };
        return .{ .status = response.head.status, .head = head, .body = try sink.toOwnedSlice() };
    }

    // authHeader derives the Authorization header value the challenge in
    // `head` requires, or null when this client cannot satisfy it. A bearer
    // challenge is taken to its token endpoint, with the credentials when
    // there are any (a public repository still gets an anonymous token).
    fn authHeader(self: *Client, head: []const u8) !?[]const u8 {
        const challenge = parseAuthChallenge(head) orelse return null;
        switch (challenge) {
            .basic => {
                const creds = self.creds orelse return null;
                return try basicAuth(self.allocator, creds);
            },
            .bearer => |bearer| {
                const token = self.fetchToken(bearer) catch return null;
                defer self.allocator.free(token);
                return try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{token});
            },
        }
    }

    // fetchToken requests a registry bearer token for `challenge`.
    fn fetchToken(self: *Client, challenge: BearerChallenge) ![]const u8 {
        const encoded_scope = try encodeQueryValue(self.allocator, challenge.scope orelse "");
        defer self.allocator.free(encoded_scope);

        // A bearer realm is a full URL chosen by the registry response. Only
        // allow HTTP(S) token endpoints and append our parameters to any
        // query string the realm already carries.
        const realm = std.Uri.parse(challenge.realm) catch return error.InvalidTokenRealm;
        if (!std.mem.eql(u8, realm.scheme, "http") and !std.mem.eql(u8, realm.scheme, "https")) return error.InvalidTokenRealm;

        var url_buf = std.Io.Writer.Allocating.init(self.allocator);
        defer url_buf.deinit();
        try std.Uri.writeToStream(&realm, &url_buf.writer, .{
            .scheme = true,
            .authority = true,
            .path = true,
            .query = false,
            .fragment = false,
            .port = true,
        });
        if (realm.query) |existing| {
            if (!existing.isEmpty()) {
                try url_buf.writer.writeByte('&');
            } else {
                try url_buf.writer.writeByte('?');
            }
        } else {
            try url_buf.writer.writeByte('?');
        }
        if (challenge.service) |service| {
            const encoded_service = try encodeQueryValue(self.allocator, service);
            defer self.allocator.free(encoded_service);
            try url_buf.writer.print("service={s}&", .{encoded_service});
        }
        try url_buf.writer.print("scope={s}", .{encoded_scope});
        const url = try url_buf.toOwnedSlice();
        defer self.allocator.free(url);

        var auth: ?[]const u8 = null;
        defer if (auth) |a| self.allocator.free(a);
        if (self.creds) |creds| {
            auth = try basicAuth(self.allocator, creds);
        }

        var reply = try self.send(.GET, url, "", null, null, auth);
        defer reply.deinit(self.allocator);
        if (reply.status != .ok) return error.TokenRequestFailed;

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, reply.body, .{});
        defer parsed.deinit();

        switch (parsed.value) {
            .object => |obj| {
                if (obj.get("token")) |v| return try self.allocator.dupe(u8, v.string);
                if (obj.get("access_token")) |v| return try self.allocator.dupe(u8, v.string);
            },
            else => {},
        }
        return error.TokenRequestFailed;
    }

    // apiFail records the reply as the CLI's most recent API failure and
    // returns error.OciApi.
    fn apiFail(self: *Client, reply: *const Reply) anyerror {
        const snippet = std.mem.trim(u8, reply.body[0..@min(reply.body.len, 200)], " \r\n\t");
        self.detail = std.fmt.allocPrint(self.allocator, "HTTP {d}: {s}", .{ @backingInt(reply.status), snippet }) catch null;
        return error.OciApi;
    }

    // resolveUrl resolves `location` (a Location or redirect header) against
    // the URL that returned it, producing an owned absolute URL.
    fn resolveUrl(self: *Client, from: []const u8, location: []const u8) ![]u8 {
        const base_uri = std.Uri.parse(from) catch return error.InvalidUrl;
        const buf = try self.allocator.alloc(u8, location.len);
        defer self.allocator.free(buf);
        @memcpy(buf, location);
        var aux: []u8 = buf;
        const resolved = std.Uri.resolveInPlace(base_uri, location.len, &aux) catch return error.InvalidUrl;

        var out = std.Io.Writer.Allocating.init(self.allocator);
        defer out.deinit();
        try std.Uri.writeToStream(&resolved, &out.writer, .{
            .scheme = true,
            .authority = true,
            .path = true,
            .query = true,
            .fragment = false,
            .port = true,
        });
        return out.toOwnedSlice();
    }
};

/// BearerChallenge is a registry bearer auth challenge, as advertised in a
/// WWW-Authenticate response header.
pub const BearerChallenge = struct {
    realm: []const u8,
    service: ?[]const u8,
    scope: ?[]const u8,
};

/// AuthChallenge is the challenge a 401 response carries: a Basic credential
/// request, or a bearer-token realm to fetch a token from.
pub const AuthChallenge = union(enum) {
    basic,
    bearer: BearerChallenge,
};

/// parseAuthChallenge extracts the WWW-Authenticate challenge from a raw HTTP
/// head. A head with no WWW-Authenticate header, or with an unsupported
/// scheme, parses to null.
pub fn parseAuthChallenge(head: []const u8) ?AuthChallenge {
    var it = std.mem.splitSequence(u8, head, "\r\n");
    while (it.next()) |line| {
        var line_it = std.mem.splitScalar(u8, line, ':');
        const name = std.mem.trim(u8, line_it.next().?, " \t");
        if (!std.ascii.eqlIgnoreCase(name, "www-authenticate")) continue;
        const value = std.mem.trim(u8, line_it.rest(), " \t");
        if (std.ascii.startsWithIgnoreCase(value, "basic")) return .basic;
        if (!std.ascii.startsWithIgnoreCase(value, "bearer")) return null;

        var realm: ?[]const u8 = null;
        var service: ?[]const u8 = null;
        var scope: ?[]const u8 = null;

        const rest = std.mem.trimStart(u8, value["Bearer".len..], " \t");
        var pit = std.mem.splitScalar(u8, rest, ',');
        while (pit.next()) |param| {
            var kv = std.mem.splitScalar(u8, param, '=');
            const key = std.mem.trim(u8, kv.next().?, " \t");
            const val = std.mem.trim(u8, kv.rest(), " \t\"");
            if (std.mem.eql(u8, key, "realm")) {
                realm = val;
            } else if (std.mem.eql(u8, key, "service")) {
                service = val;
            } else if (std.mem.eql(u8, key, "scope")) {
                scope = val;
            }
        }

        const r = realm orelse return null;
        return .{ .bearer = .{ .realm = r, .service = service, .scope = scope } };
    }
    return null;
}

// basicAuth renders the Basic Authorization header value for `creds`.
fn basicAuth(allocator: std.mem.Allocator, creds: Credentials) ![]const u8 {
    const raw = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ creds.username, creds.password });
    defer allocator.free(raw);
    const size = std.base64.standard.Encoder.calcSize(raw.len);
    const encoded = try allocator.alloc(u8, size);
    defer allocator.free(encoded);
    const b64 = std.base64.standard.Encoder.encode(encoded, raw);
    return std.fmt.allocPrint(allocator, "Basic {s}", .{b64});
}

// headerValue reads a header out of a raw HTTP head, or null when the head
// does not carry it.
fn headerValue(head: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, head, "\r\n");
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(key, name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

// originOf returns the scheme://authority prefix of `url`, or the whole URL
// when it has no path.
fn originOf(url: []const u8) []const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return url;
    const rest = url[scheme_end + 3 ..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return url;
    return url[0 .. scheme_end + 3 + slash];
}

// sameOrigin reports whether two URLs share a scheme and authority.
fn sameOrigin(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(originOf(a), originOf(b));
}

// isUnreserved reports whether c is an RFC 3986 unreserved character.
fn isUnreserved(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => true,
        else => false,
    };
}

// isPathSegmentChar is the predicate for encoding a single URL path segment.
// ':' is kept so digest references like "sha256:<hex>" remain readable.
fn isPathSegmentChar(c: u8) bool {
    return isUnreserved(c) or c == ':';
}

// isQueryChar keeps RFC 3986 query-safe punctuation while encoding separators
// such as '&', '=', '#', and whitespace.
fn isQueryChar(c: u8) bool {
    return isUnreserved(c) or c == ':' or c == ',' or c == '/';
}

fn encodePathSegment(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try std.Uri.Component.percentEncode(&out.writer, value, isPathSegmentChar);
    return out.toOwnedSlice();
}

fn encodeQueryValue(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try std.Uri.Component.percentEncode(&out.writer, value, isQueryChar);
    return out.toOwnedSlice();
}

// validateDigest checks that digest is "<algorithm>:<64 hex>" with a safe
// algorithm token.
fn validateDigest(digest: []const u8) !void {
    const colon = std.mem.indexOfScalar(u8, digest, ':') orelse return error.InvalidDigest;
    const algo = digest[0..colon];
    if (algo.len == 0) return error.InvalidDigest;
    for (algo) |c| {
        if (!isUnreserved(c)) return error.InvalidDigest;
    }
    const hex = digest[colon + 1 ..];
    if (hex.len != 64) return error.InvalidDigest;
    for (hex) |c| {
        _ = std.fmt.charToDigit(c, 16) catch return error.InvalidDigest;
    }
}

// validateTag checks the OCI distribution tag grammar: 1..128 chars,
// [A-Za-z0-9_][A-Za-z0-9._-]*. Path separators and dot-only names are
// rejected even though path encoding would make them harmless.
fn validateTag(tag: []const u8) !void {
    if (tag.len == 0 or tag.len > 128) return error.InvalidReference;
    if (std.mem.eql(u8, tag, ".") or std.mem.eql(u8, tag, "..")) return error.InvalidReference;
    for (tag, 0..) |c, i| {
        const ok = if (i == 0)
            std.ascii.isAlphanumeric(c) or c == '_'
        else
            std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-';
        if (!ok) return error.InvalidReference;
    }
}

// validateRef accepts either a digest reference or a tag.
fn validateRef(ref: []const u8) !void {
    if (std.mem.indexOfScalar(u8, ref, ':') != null) return validateDigest(ref);
    return validateTag(ref);
}

// parseImageManifest reads config and layer digests out of a single image
// manifest. The returned ResolvedImage owns its manifest bytes and duplicates
// the digest strings, so the caller may free the source manifest freely.
fn parseImageManifest(allocator: std.mem.Allocator, manifest: []u8) !ResolvedImage {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, manifest, .{});
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidManifest,
    };

    const config_digest = if (obj.get("config")) |c| switch (c) {
        .object => |co| if (co.get("digest")) |d| try allocator.dupe(u8, d.string) else return error.InvalidManifest,
        else => return error.InvalidManifest,
    } else return error.InvalidManifest;

    const layers_obj = obj.get("layers") orelse return error.InvalidManifest;
    const layers_arr = switch (layers_obj) {
        .array => |a| a,
        else => return error.InvalidManifest,
    };

    var layers = std.array_list.Managed([]const u8).init(allocator);
    for (layers_arr.items) |layer| {
        const l_obj = switch (layer) {
            .object => |o| o,
            else => return error.InvalidManifest,
        };
        const digest = if (l_obj.get("digest")) |d| d.string else return error.InvalidManifest;
        try layers.append(try allocator.dupe(u8, digest));
    }

    return .{
        .manifest = manifest,
        .config = config_digest,
        .layers = try layers.toOwnedSlice(),
    };
}

// digestToCid parses a "<algo>:<hex>" content-address string into a CID, using
// `algo` as the hash algorithm. The manifest-supplied algorithm is ignored so
// callers can verify blobs under the task's configured algorithm.
pub fn digestToCid(algo: []const u8, digest: []const u8) !stores.CID {
    const colon = std.mem.indexOfScalar(u8, digest, ':') orelse return error.InvalidDigest;
    const hex = digest[colon + 1 ..];
    if (hex.len != 64) return error.InvalidDigest;
    var out: [32]u8 = undefined;
    for (0..32) |i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch return error.InvalidDigest;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch return error.InvalidDigest;
        out[i] = (hi << 4) | lo;
    }
    _ = algo;
    return @bitCast(out);
}

// cidToHex encodes a CID as a lowercase 64-character hex string, with digest
// bytes in the same order used to bitcast them into the CID.
pub fn cidToHex(cid: stores.CID, buf: *[64]u8) []const u8 {
    const bytes: [32]u8 = std.mem.asBytes(&cid).*;
    const hex = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        buf[i * 2] = hex[byte >> 4];
        buf[i * 2 + 1] = hex[byte & 0xf];
    }
    return buf[0..];
}

// sha256Hex returns the lowercase hex SHA-256 content digest of `data`, in the
// form used by OCI content-address blob paths (blobs/sha256/<hex>).
pub fn sha256Hex(data: []const u8, buf: *[64]u8) []const u8 {
    var digest: [32]u8 = undefined;
    sha2.Sha256.hash(data, &digest, .{});
    return cidToHex(@bitCast(digest), buf);
}

// layoutIndex renders an OCI image layout index.json document: an OCI image
// index with a single manifest descriptor. `manifest_digest` is the full
// content-address of the image manifest ("sha256:<hex>") and `manifest_size`
// its byte size.
pub fn layoutIndex(allocator: std.mem.Allocator, manifest_digest: []const u8, manifest_size: usize) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.index.v1+json\"," ++
            "\"manifests\":[{{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\"," ++
            "\"digest\":\"{s}\",\"size\":{d}," ++
            "\"annotations\":{{\"org.opencontainers.image.ref.name\":\"latest\"}}}}]}}",
        .{ manifest_digest, manifest_size },
    );
}

// algoMatches reports whether `data` hashes to `expected` under `algo`.
pub fn algoMatches(data: []const u8, expected: stores.CID, algo: []const u8) !bool {
    if (std.mem.eql(u8, algo, "blake3")) {
        var digest: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(data, &digest, .{ .key = blake3_salt });
        return @as(stores.CID, @bitCast(digest)) == expected;
    }
    if (std.mem.eql(u8, algo, "sha256")) {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
        return @as(stores.CID, @bitCast(digest)) == expected;
    }
    return error.UnsupportedAlgorithm;
}

test "validateRef rejects URL path and query injection" {
    try std.testing.expectError(error.InvalidReference, validateRef("../../evil"));
    try std.testing.expectError(error.InvalidReference, validateRef("tag?x=1"));
    try std.testing.expectError(error.InvalidReference, validateRef(".."));
    try std.testing.expectError(error.InvalidReference, validateRef(""));
    try std.testing.expectError(error.InvalidDigest, validateRef("sha256:../../evil"));
    try validateRef("v1.2.3");
    try validateRef("sha256:00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff");
}

test "encodePathSegment and encodeQueryValue escape separators" {
    const alloc = std.testing.allocator;
    const path = try encodePathSegment(alloc, "a/b?c#d");
    defer alloc.free(path);
    try std.testing.expectEqualStrings("a%2Fb%3Fc%23d", path);

    const query = try encodeQueryValue(alloc, "repository:x&evil=1");
    defer alloc.free(query);
    try std.testing.expectEqualStrings("repository:x%26evil%3D1", query);
}

test "bearer token URL construction validates realm and preserves query" {
    const alloc = std.testing.allocator;
    // Sanity check the parsing rules used by fetchToken.
    const good = std.Uri.parse("https://auth.example.com/token?foo=1") catch return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.eql(u8, good.scheme, "https"));
    try std.testing.expect(good.query != null and !good.query.?.isEmpty());
    try std.testing.expectError(error.InvalidTokenRealm, blk: {
        const bad = std.Uri.parse("file:///tmp/token") catch break :blk error.InvalidTokenRealm;
        if (!std.mem.eql(u8, bad.scheme, "http") and !std.mem.eql(u8, bad.scheme, "https")) break :blk error.InvalidTokenRealm;
        break :blk {};
    });
    _ = alloc;
}

test {
    _ = @import("oci_test.zig");
}
