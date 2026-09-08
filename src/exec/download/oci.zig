// oci.zig is a client for the Docker Distribution (OCI) registry HTTP API v2.
//
// Registry owns an HTTP client and exposes the registry's content-address
// endpoints (manifests and blobs) as methods. Requests transparently handle
// the bearer-token challenge (401 -> token -> retry), and every downloaded
// body is verified against its expected digest before being returned.

const std = @import("std");
const stores = @import("stores");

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

/// ResolvedImage is a single image manifest together with the content-address
/// references for its config and layer blobs, ready to be downloaded.
pub const ResolvedImage = struct {
    manifest: []u8,
    config: []const u8,
    layers: []const []const u8,
};

/// Registry is a client for one repository of a Docker/OCI registry. It owns
/// the HTTP client and presents the registry API as methods: fetch a manifest
/// by image digest, fetch a blob by its digest, and resolve an image manifest
/// out of a possibly-multi-arch document.
pub const Registry = struct {
    allocator: std.mem.Allocator,
    client: std.http.Client,
    /// base is the normalized repository base URL, e.g.
    /// "https://registry.example.com/v2/library/alpine".
    base: []const u8,
    /// algo is the digest algorithm used to verify downloaded content.
    algo: []const u8,

    /// init parses `url` (the repository base URL) and opens an HTTP client.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, url: []const u8, algo: []const u8) !Registry {
        const base_uri = std.Uri.parse(url) catch return error.InvalidUrl;
        if (!std.mem.eql(u8, base_uri.scheme, "http") and !std.mem.eql(u8, base_uri.scheme, "https")) return error.InvalidUrl;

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
            .client = std.http.Client{ .allocator = allocator, .io = io },
            .base = try base_sink.toOwnedSlice(),
            .algo = algo,
        };
    }

    pub fn deinit(self: *Registry) void {
        self.client.deinit();
        self.allocator.free(self.base);
        self.* = undefined;
    }

    /// manifest fetches the document served for the image digest `hash` (the
    /// image id) and returns its verified bytes. The returned document may be a
    /// single image manifest or an index/manifest list; narrow it to a concrete
    /// image with resolveManifest.
    pub fn manifest(self: *Registry, hash: stores.CID) ![]u8 {
        var hex_ref: [64]u8 = undefined;
        const ref = cidToHex(hash, &hex_ref);
        const path = try std.fmt.allocPrint(self.allocator, "{s}/manifests/{s}:{s}", .{ self.base, self.algo, ref });
        defer self.allocator.free(path);
        return try self.get(path, manifest_accept, hash);
    }

    /// blob fetches the blob referenced by `digest` ("<algo>:<hex>") and
    /// returns its verified bytes.
    pub fn blob(self: *Registry, digest: []const u8) ![]u8 {
        const expected = try digestToCid(self.algo, digest);
        const path = try std.fmt.allocPrint(self.allocator, "{s}/blobs/{s}", .{ self.base, digest });
        defer self.allocator.free(path);
        return try self.get(path, "", expected);
    }

    /// resolveManifest narrows the document served for the image id (`index`)
    /// to a single image manifest, fetching it if `index` is an index or
    /// manifest list.
    pub fn resolveManifest(self: *Registry, index: []const u8) !ResolvedImage {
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

    // get fetches `url` accepting `accept`, transparently performing the
    // bearer-token challenge dance (401 -> fetch token -> retry), and returns
    // the owned body verified against `expected` under self.algo.
    fn get(self: *Registry, url: []const u8, accept: []const u8, expected: stores.CID) ![]u8 {
        const first = try fetchBody(self, url, accept, null);

        if (first.status == .ok) {
            if (!try algoMatches(first.body, expected, self.algo)) {
                self.allocator.free(first.body);
                return error.DigestMismatch;
            }
            // Ownership of first.body passes to the caller.
            return first.body;
        }

        // Unauthorized: resolve the bearer challenge and retry once with a token.
        self.allocator.free(first.body);
        if (first.status != .unauthorized) return error.DownloadFailed;

        const head = try fetchHead(self, url, accept, null);
        defer self.allocator.free(head.head);
        const challenge = parseAuthChallenge(head.head) orelse return error.DownloadFailed;

        const token = try fetchToken(self, challenge);
        defer self.allocator.free(token);
        const bearer = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{token});
        defer self.allocator.free(bearer);
        const headers = [_]std.http.Header{
            .{ .name = "accept", .value = accept },
            .{ .name = "authorization", .value = bearer },
        };

        const resp = try fetchBody(self, url, accept, &headers);
        if (resp.status != .ok) {
            self.allocator.free(resp.body);
            return error.DownloadFailed;
        }
        if (!try algoMatches(resp.body, expected, self.algo)) {
            self.allocator.free(resp.body);
            return error.DigestMismatch;
        }
        return resp.body;
    }
};

// AuthChallenge is a registry bearer auth challenge, as advertised in a
// WWW-Authenticate response header.
const AuthChallenge = struct {
    realm: []const u8,
    service: ?[]const u8,
    scope: ?[]const u8,
};

// HttpHead is the status and raw head bytes of a GET response. Reading only the
// head (without the body) lets callers inspect headers like WWW-Authenticate
// without materializing the body.
const HttpHead = struct {
    status: std.http.Status,
    head: []u8,
};

// HttpBody is the status and owned (decompressed) response body of a GET.
const HttpBody = struct {
    status: std.http.Status,
    body: []u8,
};

// fetchHead issues a single GET and returns only the status and raw head bytes.
fn fetchHead(reg: *Registry, url: []const u8, accept: []const u8, extra: ?[]const std.http.Header) !HttpHead {
    const uri = try std.Uri.parse(url);
    const headers: []const std.http.Header = extra orelse &.{
        .{ .name = "accept", .value = accept },
    };

    var req = try reg.client.request(.GET, uri, .{ .extra_headers = headers });
    defer req.deinit();

    try req.sendBodiless();
    var redirect_buf: [8192]u8 = undefined;
    const response = try req.receiveHead(&redirect_buf);

    const head = try reg.allocator.dupe(u8, response.head.bytes);
    return .{ .status = response.head.status, .head = head };
}

// fetchBody GETs `url` and returns the status and owned response body, using
// std.http.Client.fetch whose body streaming is exercised by the existing
// download.file/tree paths.
fn fetchBody(reg: *Registry, url: []const u8, accept: []const u8, extra: ?[]const std.http.Header) !HttpBody {
    const uri = try std.Uri.parse(url);
    const headers: []const std.http.Header = extra orelse &.{
        .{ .name = "accept", .value = accept },
    };

    var sink = std.Io.Writer.Allocating.init(reg.allocator);
    defer sink.deinit();

    const res = try reg.client.fetch(.{
        .location = .{ .uri = uri },
        .response_writer = &sink.writer,
        .extra_headers = headers,
    });
    return .{ .status = res.status, .body = try sink.toOwnedSlice() };
}

// parseAuthChallenge extracts the WWW-Authenticate "Bearer" challenge info
// (realm/service/scope) from a raw HTTP head.
fn parseAuthChallenge(head: []const u8) ?AuthChallenge {
    var it = std.mem.splitSequence(u8, head, "\r\n");
    while (it.next()) |line| {
        var line_it = std.mem.splitScalar(u8, line, ':');
        const name = std.mem.trim(u8, line_it.next().?, " \t");
        if (!std.ascii.eqlIgnoreCase(name, "www-authenticate")) continue;
        const value = std.mem.trim(u8, line_it.rest(), " \t");
        if (!std.mem.startsWith(u8, value, "Bearer ") and !std.mem.eql(u8, value, "Bearer")) continue;

        var realm: ?[]const u8 = null;
        var service: ?[]const u8 = null;
        var scope: ?[]const u8 = null;

        const rest = std.mem.trimStart(u8, value[6..], " \t");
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
        return .{ .realm = r, .service = service, .scope = scope };
    }
    return null;
}

// fetchToken requests a registry bearer token for `challenge`.
fn fetchToken(reg: *Registry, challenge: AuthChallenge) ![]const u8 {
    const scope = challenge.scope orelse "";
    const url = if (challenge.service) |service|
        try std.fmt.allocPrint(reg.allocator, "{s}?service={s}&scope={s}", .{ challenge.realm, service, scope })
    else
        try std.fmt.allocPrint(reg.allocator, "{s}?scope={s}", .{ challenge.realm, scope });
    defer reg.allocator.free(url);

    const resp = try fetchBody(reg, url, "", null);
    defer reg.allocator.free(resp.body);
    if (resp.status != .ok) return error.TokenRequestFailed;

    var parsed = try std.json.parseFromSlice(std.json.Value, reg.allocator, resp.body, .{});
    defer parsed.deinit();

    switch (parsed.value) {
        .object => |obj| {
            if (obj.get("token")) |v| return try reg.allocator.dupe(u8, v.string);
            if (obj.get("access_token")) |v| return try reg.allocator.dupe(u8, v.string);
        },
        else => {},
    }
    return error.TokenRequestFailed;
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

test {
    _ = @import("oci_test.zig");
}
