//! cloudflare.zig is a client for Cloudflare's Pages Direct Upload API and
//! the `upload.cloudflare_pages_deploy` operator that uses it.
//!
//! The operator deploys a wantfs asset tree to a Pages project through the
//! Direct Upload API: it uploads the assets the account does not already hold
//! (keyed by the hash Pages computes) and creates the deployment from a
//! manifest. An empty branch deploys to the project's production branch (a
//! production deployment); any other branch creates a preview.
//!
//! `Client` owns every API call; `execPagesDeploy` is the executor entry
//! point that walks the asset tree, resolves the credentials port, and drives
//! the client. Secrets stay out of the store: only the port token travels in
//! the task, and the account id and API token never leave this op.
const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");

pub const OP_PAGES_DEPLOY = "upload.cloudflare_pages_deploy";

// op_names is the cloudflare op family, advertised by the io executor.
pub const op_names = [_][]const u8{OP_PAGES_DEPLOY};

/// default_api_base is the public Cloudflare API v4 base URL.
pub const default_api_base = "https://api.cloudflare.com/client/v4";

/// token_key is the secrets-map key holding an API token with Pages write
/// access.
pub const token_key = "CLOUDFLARE_API_TOKEN";

/// account_key is the secrets-map key holding the ID of the account that owns
/// the Pages project.
pub const account_key = "CLOUDFLARE_ACCOUNT_ID";

/// max_file_size is Pages' per-file limit (25 MiB).
const max_file_size = 25 * 1024 * 1024;
/// max_file_count is the default per-deployment file limit.
const max_file_count = 20_000;
/// max_bucket_size and max_bucket_files cap one asset upload request, so a
/// large site is uploaded in several bounded bodies.
const max_bucket_size = 40 * 1024 * 1024;
const max_bucket_files = 2_000;
/// max_commit_message_bytes is Pages' commit-message ceiling (384 bytes).
const max_commit_message_bytes = 384;

/// PagesDeployTask is the input to the upload.cloudflare_pages_deploy
/// operator: the project to deploy to, the branch to deploy as, and the asset
/// tree to upload. `project` is required; `secrets` is the credentials port
/// supplied with --secrets and must resolve to a map carrying account_key and
/// token_key.
pub const PagesDeployTask = struct {
    project: []const u8,
    /// branch names the deployment's branch. An empty branch deploys to the
    /// project's production branch (a production deployment); a non-empty
    /// branch selects that branch, a preview unless it is the project's
    /// production branch.
    branch: []const u8,
    commit_message: []const u8 = "",
    /// assets is the tree to deploy: every file below it becomes an asset.
    assets: wantfs.Segment,
    /// secrets resolves to a `.secrets` map with account_key and token_key
    /// entries.
    secrets: myc.Port(void, void),
};

/// PagesDeployment is the operator's result: the deployment Cloudflare
/// created. environment is "production" for a deployment on the project's
/// production branch, "preview" otherwise.
pub const PagesDeployment = struct {
    id: []const u8,
    url: []const u8,
    environment: []const u8,
    short_id: []const u8,
    project_name: []const u8,
};

/// Asset is one file to deploy: its path (relative to the asset tree root,
/// no leading slash), the hash Pages keys it by, its size, and the MIME type
/// its upload carries.
pub const Asset = struct {
    path: []const u8,
    /// hash is 32 lowercase hex characters: the first 16 bytes of
    /// blake3(base64(contents) ++ extension), Pages' asset key.
    hash: [32]u8,
    size: usize,
    content_type: []const u8,
};

/// Upload is one asset read back for an upload request.
pub const Upload = struct {
    hash: []const u8,
    content_type: []const u8,
    data: []const u8,
};

/// Client is an authenticated Cloudflare API client. Every method performs
/// one endpoint's request and parses its `result`; on an API-level failure
/// (non-2xx, `success: false`, or a malformed body) the method returns
/// error.CloudflareApi and leaves a human-readable message in `detail` for
/// the caller to surface. Transport errors propagate unchanged.
pub const Client = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// base is the API base URL, e.g. default_api_base.
    base: []const u8,
    /// token is the account API token (the upload-token JWT is passed
    /// separately to the asset endpoints).
    token: []const u8,
    /// detail is the message from the most recent API failure. It is owned by
    /// alloc and valid until the next call.
    detail: ?[]const u8 = null,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, base: []const u8, token: []const u8) Client {
        return .{ .alloc = alloc, .io = io, .base = base, .token = token };
    }

    /// uploadToken fetches a short-lived JWT for the project's asset
    /// operations. A missing project or a token without Pages access is an
    /// API failure (its message names the reason).
    pub fn uploadToken(self: *Client, account: []const u8, name: []const u8) ![]const u8 {
        const path = try std.fmt.allocPrint(self.alloc, "/accounts/{s}/pages/projects/{s}/upload-token", .{ account, name });
        defer self.alloc.free(path);
        var parsed = try self.requestResult(.GET, path, self.token, null, null);
        defer parsed.deinit();
        const result = jsonField(parsed.value, "result") orelse return self.malformed("upload-token");
        return (try self.dupeString(result, "jwt")) orelse return self.malformed("upload-token");
    }

    /// checkMissing asks which of the assets' hashes the account does not
    /// already hold. The result has one flag per asset, in order: true means
    /// the asset must be uploaded.
    pub fn checkMissing(self: *Client, jwt: []const u8, assets: []const Asset) ![]bool {
        var body = std.Io.Writer.Allocating.init(self.alloc);
        defer body.deinit();
        try body.writer.writeAll("{\"hashes\":[");
        for (assets, 0..) |a, i| {
            if (i > 0) try body.writer.writeByte(',');
            try std.json.Stringify.value(a.hash[0..], .{}, &body.writer);
        }
        try body.writer.writeAll("]}");

        var parsed = try self.requestResult(.POST, "/pages/assets/check-missing", jwt, "application/json", body.written());
        defer parsed.deinit();
        const result = jsonField(parsed.value, "result") orelse return self.malformed("check-missing");
        const arr = switch (result) {
            .array => |a| a,
            else => return self.malformed("check-missing"),
        };

        const missing = try self.alloc.alloc(bool, assets.len);
        @memset(missing, false);
        var index = std.StringHashMap(usize).init(self.alloc);
        defer index.deinit();
        // Iterate by pointer: the keys must reference the assets themselves,
        // not a per-iteration copy of the hash.
        for (assets, 0..) |*a, i| try index.put(a.hash[0..], i);
        for (arr.items) |item| {
            const hash = switch (item) {
                .string => |s| s,
                else => continue,
            };
            if (index.get(hash)) |i| missing[i] = true;
        }
        return missing;
    }

    /// uploadAssets uploads one bucket of assets. The body is the KV bulk
    /// write shape the endpoint documents: every value base64 encoded and
    /// tagged with its content type.
    pub fn uploadAssets(self: *Client, jwt: []const u8, ups: []const Upload) !void {
        var body = std.Io.Writer.Allocating.init(self.alloc);
        defer body.deinit();
        try body.writer.writeByte('[');
        for (ups, 0..) |u, i| {
            if (i > 0) try body.writer.writeByte(',');
            try body.writer.writeAll("{\"base64\":true,\"key\":");
            try std.json.Stringify.value(u.hash, .{}, &body.writer);
            try body.writer.writeAll(",\"metadata\":{\"contentType\":");
            try std.json.Stringify.value(u.content_type, .{}, &body.writer);
            try body.writer.writeAll("},\"value\":\"");
            try std.base64.standard.Encoder.encodeWriter(&body.writer, u.data);
            try body.writer.writeAll("\"}");
        }
        try body.writer.writeByte(']');

        var parsed = try self.requestResult(.POST, "/pages/assets/upload", jwt, "application/json", body.written());
        defer parsed.deinit();
    }

    /// upsertHashes registers the deployment's hashes as recently uploaded,
    /// so later deployments skip re-uploading them.
    pub fn upsertHashes(self: *Client, jwt: []const u8, assets: []const Asset) !void {
        var body = std.Io.Writer.Allocating.init(self.alloc);
        defer body.deinit();
        try body.writer.writeAll("{\"hashes\":[");
        for (assets, 0..) |a, i| {
            if (i > 0) try body.writer.writeByte(',');
            try std.json.Stringify.value(a.hash[0..], .{}, &body.writer);
        }
        try body.writer.writeAll("]}");

        var parsed = try self.requestResult(.POST, "/pages/assets/upsert-hashes", jwt, "application/json", body.written());
        defer parsed.deinit();
    }

    /// createDeployment creates the deployment from `manifest` (the
    /// `/path` -> hash JSON object) on `branch`. `message` may be empty.
    pub fn createDeployment(self: *Client, account: []const u8, name: []const u8, manifest: []const u8, branch: []const u8, message: []const u8) !PagesDeployment {
        var rnd: [16]u8 = undefined;
        self.io.random(&rnd);
        const hex = std.fmt.bytesToHex(rnd, .lower);
        const boundary = try std.fmt.allocPrint(self.alloc, "want-{s}", .{hex[0..]});
        defer self.alloc.free(boundary);

        var body = std.Io.Writer.Allocating.init(self.alloc);
        defer body.deinit();
        const w = &body.writer;
        try w.print("--{s}\r\nContent-Disposition: form-data; name=\"manifest\"\r\n\r\n", .{boundary});
        try w.writeAll(manifest);
        // An empty branch omits the part: Cloudflare then deploys to the
        // project's production branch, which is how a production deployment is
        // requested (wrangler does the same).
        if (branch.len > 0) {
            try w.print("\r\n--{s}\r\nContent-Disposition: form-data; name=\"branch\"\r\n\r\n", .{boundary});
            try w.writeAll(branch);
        }
        if (message.len > 0) {
            const text = message[0..@min(message.len, max_commit_message_bytes)];
            try w.print("\r\n--{s}\r\nContent-Disposition: form-data; name=\"commit_message\"\r\n\r\n", .{boundary});
            try w.writeAll(text);
        }
        try w.print("\r\n--{s}--\r\n", .{boundary});

        const content_type = try std.fmt.allocPrint(self.alloc, "multipart/form-data; boundary={s}", .{boundary});
        defer self.alloc.free(content_type);
        const path = try std.fmt.allocPrint(self.alloc, "/accounts/{s}/pages/projects/{s}/deployments", .{ account, name });
        defer self.alloc.free(path);

        var parsed = try self.requestResult(.POST, path, self.token, content_type, body.written());
        defer parsed.deinit();
        const result = jsonField(parsed.value, "result") orelse return self.malformed("deployment");
        return .{
            .id = (try self.dupeString(result, "id")) orelse return self.malformed("deployment"),
            .url = (try self.dupeString(result, "url")) orelse return self.malformed("deployment"),
            .environment = (try self.dupeString(result, "environment")) orelse return self.malformed("deployment"),
            .short_id = (try self.dupeString(result, "short_id")) orelse "",
            .project_name = (try self.dupeString(result, "project_name")) orelse "",
        };
    }

    /// manifestJson renders the deployment manifest: a JSON object mapping
    /// each asset's `/path` to its hash.
    pub fn manifestJson(self: *Client, assets: []const Asset) ![]u8 {
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        try out.writer.writeByte('{');
        for (assets, 0..) |a, i| {
            if (i > 0) try out.writer.writeByte(',');
            const key = try std.fmt.allocPrint(self.alloc, "/{s}", .{a.path});
            defer self.alloc.free(key);
            try std.json.Stringify.value(key, .{}, &out.writer);
            try out.writer.writeByte(':');
            try std.json.Stringify.value(a.hash[0..], .{}, &out.writer);
        }
        try out.writer.writeByte('}');
        return out.toOwnedSlice();
    }

    /// contentType returns the MIME type an asset at `path` is uploaded
    /// with; unknown extensions fall back to application/octet-stream.
    pub fn contentType(self: *Client, path: []const u8) []const u8 {
        _ = self;
        return contentTypeFor(path);
    }

    /// hashAsset computes the key Pages uses for a file at `path`: the first
    /// 16 bytes of unkeyed blake3 over the base64 of the contents followed by
    /// the extension (without the dot), hex encoded.
    pub fn hashAsset(self: *Client, data: []const u8, path: []const u8) ![32]u8 {
        const encoded = try self.alloc.alloc(u8, std.base64.standard.Encoder.calcSize(data.len));
        defer self.alloc.free(encoded);
        const b64 = std.base64.standard.Encoder.encode(encoded, data);

        var hasher = std.crypto.hash.Blake3.init(.{});
        hasher.update(b64);
        hasher.update(extensionOf(path));
        var digest: [32]u8 = undefined;
        hasher.final(&digest);

        var out: [32]u8 = undefined;
        const hex_chars = "0123456789abcdef";
        for (digest[0..16], 0..) |b, i| {
            out[i * 2] = hex_chars[b >> 4];
            out[i * 2 + 1] = hex_chars[b & 0xf];
        }
        return out;
    }

    // requestResult performs one request and returns the parsed response
    // envelope. A non-2xx status, a `success: false` envelope, or an
    // unparsable body sets `detail` and returns error.CloudflareApi.
    fn requestResult(self: *Client, method: std.http.Method, path: []const u8, bearer: []const u8, content_type: ?[]const u8, body: ?[]const u8) !std.json.Parsed(std.json.Value) {
        const raw = try self.request(method, path, bearer, content_type, body);
        defer self.alloc.free(raw);
        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, raw, .{}) catch {
            self.detail = "malformed Cloudflare response";
            return error.CloudflareApi;
        };
        errdefer parsed.deinit();
        try self.checkSuccess(parsed.value);
        return parsed;
    }

    // request performs one HTTP request and returns the owned response body.
    // A non-2xx status is an API failure with the body (trimmed) as detail.
    fn request(self: *Client, method: std.http.Method, path: []const u8, bearer: []const u8, content_type: ?[]const u8, body: ?[]const u8) ![]u8 {
        const url = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ self.base, path });
        defer self.alloc.free(url);
        const uri = std.Uri.parse(url) catch {
            self.detail = "invalid Cloudflare API URL";
            return error.CloudflareApi;
        };
        const auth = try std.fmt.allocPrint(self.alloc, "Bearer {s}", .{bearer});
        defer self.alloc.free(auth);

        // std.http serializes extra_headers (privileged_headers only survive
        // redirects), so the token goes in extra_headers and redirects are
        // refused rather than followed, keeping the token on the API host.
        var headers_buf: [2]std.http.Header = undefined;
        headers_buf[0] = .{ .name = "authorization", .value = auth };
        var n: usize = 1;
        if (content_type) |ct| {
            headers_buf[n] = .{ .name = "content-type", .value = ct };
            n += 1;
        }

        var client = std.http.Client{ .allocator = self.alloc, .io = self.io };
        defer client.deinit();
        var sink = std.Io.Writer.Allocating.init(self.alloc);
        defer sink.deinit();

        // Ask for identity encoding through the client's overridable header
        // (an extra_headers entry would coexist with the client's default
        // accept-encoding and the server could still compress): API failures
        // embed the response body in `detail`, and a compressed body would be
        // unreadable there.
        var req = try client.request(method, uri, .{
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
            .extra_headers = headers_buf[0..n],
            .redirect_behavior = .not_allowed,
        });
        defer req.deinit();
        if (body) |b| {
            try req.sendBodyComplete(@constCast(b));
        } else {
            try req.sendBodiless();
        }

        var redirect_buf: [8 * 1024]u8 = undefined;
        var response = try req.receiveHead(&redirect_buf);
        var transfer_buf: [8 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buf);
        _ = reader.streamRemaining(&sink.writer) catch |err| {
            return response.bodyErr() orelse err;
        };
        const raw = try sink.toOwnedSlice();

        if (response.head.status.class() != .success) {
            self.detail = try std.fmt.allocPrint(self.alloc, "HTTP {d}: {s}", .{ @backingInt(response.head.status), std.mem.trim(u8, raw[0..@min(raw.len, 200)], " \r\n\t") });
            self.alloc.free(raw);
            return error.CloudflareApi;
        }
        return raw;
    }

    // checkSuccess rejects an envelope whose `success` is not true, using its
    // first error's message as the detail.
    fn checkSuccess(self: *Client, root: std.json.Value) !void {
        const obj = switch (root) {
            .object => |o| o,
            else => {
                self.detail = "malformed Cloudflare response";
                return error.CloudflareApi;
            },
        };
        const success = switch (obj.get("success") orelse std.json.Value{ .bool = false }) {
            .bool => |b| b,
            else => false,
        };
        if (success) return;

        var code: ?i64 = null;
        var message: []const u8 = "Cloudflare API error";
        if (obj.get("errors")) |errors| switch (errors) {
            .array => |arr| if (arr.items.len > 0) {
                const first = arr.items[0];
                if (jsonField(first, "code")) |c| switch (c) {
                    .integer => |i| code = i,
                    .float => |f| code = @intFromFloat(f),
                    else => {},
                };
                if (jsonField(first, "message")) |m| switch (m) {
                    .string => |s| message = s,
                    else => {},
                };
            },
            else => {},
        };
        self.detail = if (code) |c|
            try std.fmt.allocPrint(self.alloc, "{d}: {s}", .{ c, message })
        else
            try std.fmt.allocPrint(self.alloc, "{s}", .{message});
        return error.CloudflareApi;
    }

    // malformed records a malformed-response detail for `what` and returns
    // the API failure.
    fn malformed(self: *Client, what: []const u8) anyerror {
        self.detail = std.fmt.allocPrint(self.alloc, "malformed {s} response", .{what}) catch null;
        return error.CloudflareApi;
    }

    // dupeString reads `key` out of the object `value` and copies the string
    // into the client's allocator (the parsed tree is freed by the caller).
    fn dupeString(self: *Client, value: std.json.Value, key: []const u8) !?[]const u8 {
        const field = jsonField(value, key) orelse return null;
        const s = switch (field) {
            .string => |x| x,
            else => return null,
        };
        return try self.alloc.dupe(u8, s);
    }
};

/// execPagesDeploy is the upload.cloudflare_pages_deploy operator: it resolves
/// the credentials map, hashes and uploads the asset tree, and creates the
/// deployment on the requested branch. Success is never cached (the op has
/// side effects).
pub fn execPagesDeploy(jc: *sys.Ctx, base: []const u8, task: PagesDeployTask) !sys.Result {
    var arena = std.heap.ArenaAllocator.init(jc.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (task.project.len == 0) return error.ProjectMissing;

    const creds = try resolveCredentials(jc, task.secrets);
    var client = Client.init(alloc, jc.io, base, creds.token);

    // Local checks first: the asset tree's shape is validated before any
    // network call, so a bad tree fails without touching Cloudflare.
    const assets = try collectAssets(jc, &client, alloc, task.assets);
    if (assets.len == 0) return error.NoAssets;
    if (assets.len > max_file_count) return error.TooManyFiles;
    // Largest first: the upload buckets pack tightly and the order is
    // deterministic (size descending, then path).
    std.mem.sort(Asset, assets, {}, assetLess);

    const manifest = try client.manifestJson(assets);
    defer alloc.free(manifest);

    const jwt = client.uploadToken(creds.account, task.project) catch |err| return apiError(jc, &client, err);
    const missing = client.checkMissing(jwt, assets) catch |err| return apiError(jc, &client, err);
    uploadMissing(jc, &client, alloc, task.assets, assets, missing, jwt) catch |err| return apiError(jc, &client, err);

    // Best effort: a failure here only costs re-uploads next time.
    client.upsertHashes(jwt, assets) catch |err| {
        // Routine diagnostic; skipped in test builds, where the API-error
        // tests exercise this path on purpose (see DEV.md).
        if (comptime !builtin.is_test) {
            std.log.warn("cloudflare: upsert-hashes failed: {s}", .{if (err == error.CloudflareApi) client.detail orelse "" else @errorName(err)});
        }
    };

    const deployment = client.createDeployment(creds.account, task.project, manifest, task.branch, task.commit_message) catch |err| return apiError(jc, &client, err);

    std.log.info("cloudflare: pages: deployed {s} to {s} ({s})", .{ task.project, deployment.url, deployment.environment });
    return .{ .ok = .{
        .value = try exec_root.task_marshaller.makeAnyValue(PagesDeployment, jc.io, jc.store.wo(), deployment),
        .do_not_cache = true,
    } };
}

/// Credentials is the pair of secrets-map values the Pages op runs with: the
/// account that owns the project and the API token to act with.
const Credentials = struct {
    token: []const u8,
    account: []const u8,
};

// resolveCredentials resolves the credentials port to an account id and API
// token: the port must be a `.secrets` map (a --secrets spore module) carrying
// both keys. A raw `.secret` port is bytes with nowhere to carry an account,
// so it is rejected.
fn resolveCredentials(jc: *sys.Ctx, port: myc.Port(void, void)) !Credentials {
    const cap = jc.system().get_port(port) orelse return error.UnknownSecretsPort;
    return switch (cap) {
        .secrets => |map| blk: {
            const account = map.get(account_key) orelse return error.MissingCloudflareAccount;
            const token = map.get(token_key) orelse return error.MissingCloudflareToken;
            if (account.len == 0) return error.MissingCloudflareAccount;
            if (token.len == 0) return error.MissingCloudflareToken;
            break :blk .{ .token = token, .account = account };
        },
        else => error.InvalidSecretsPort,
    };
}

// collectAssets walks the asset tree and hashes every file, rejecting the
// names Pages treats as Functions configuration (out of scope: this op
// deploys static sites only). The result is owned by alloc.
fn collectAssets(jc: *sys.Ctx, client: *Client, alloc: std.mem.Allocator, root: wantfs.Segment) ![]Asset {
    var assets = std.array_list.Managed(Asset).init(alloc);
    var it = try wantfs.Iter.init(jc.io, alloc, jc.store.ro(), root, .{});
    defer it.deinit();
    while (try it.next(jc.io)) |entry| {
        // The info entry names the file; extent entries share its path.
        const mode = switch (entry.value) {
            .info => |info| info.mode,
            .extent => continue,
        };
        if (mode & 0o170000 == 0o040000) continue;
        if (std.mem.endsWith(u8, entry.key.path, "/")) continue;
        // The iterator reuses its path buffer; the asset owns a copy.
        const path = try alloc.dupe(u8, entry.key.path);
        if (isPagesFunctionFile(path)) return error.UnsupportedPagesFile;

        const data = try wantfs.readFileAlloc(jc.io, alloc, jc.store.ro(), root, path);
        defer alloc.free(data);
        if (data.len > max_file_size) return error.FileTooLarge;
        try assets.append(.{
            .path = path,
            .hash = try client.hashAsset(data, path),
            .size = data.len,
            .content_type = contentTypeFor(path),
        });
    }
    return assets.toOwnedSlice();
}

// uploadMissing reads the assets check-missing marked missing, packs them
// into bounded buckets, and uploads each bucket.
fn uploadMissing(jc: *sys.Ctx, client: *Client, alloc: std.mem.Allocator, root: wantfs.Segment, assets: []const Asset, missing: []const bool, jwt: []const u8) !void {
    var ups = std.array_list.Managed(Upload).init(alloc);
    var reads = std.array_list.Managed([]const u8).init(alloc);
    var size: usize = 0;

    for (assets, 0..) |*a, i| {
        if (!missing[i]) continue;
        if (ups.items.len > 0 and (size + a.size > max_bucket_size or ups.items.len >= max_bucket_files)) {
            try client.uploadAssets(jwt, ups.items);
            for (reads.items) |data| alloc.free(data);
            reads.clearRetainingCapacity();
            ups.clearRetainingCapacity();
            size = 0;
        }
        const data = try wantfs.readFileAlloc(jc.io, alloc, jc.store.ro(), root, a.path);
        try reads.append(data);
        // The upload's hash must reference the asset, not a per-iteration copy.
        try ups.append(.{ .hash = a.hash[0..], .content_type = a.content_type, .data = data });
        size += a.size;
    }
    if (ups.items.len > 0) try client.uploadAssets(jwt, ups.items);
}

// apiError turns a Client API failure into the job's Failure result (so the
// message reaches the build log); any other error keeps propagating.
fn apiError(jc: *sys.Ctx, client: *Client, err: anyerror) anyerror!sys.Result {
    if (err != error.CloudflareApi) return err;
    const f = exec_root.Failure{
        .code = try zigcelium.marshal([]const u8, jc.io, jc.store.wo(), "CloudflareApi"),
        .message = try zigcelium.marshal([]const u8, jc.io, jc.store.wo(), client.detail orelse "Cloudflare API request failed"),
        .trace = try zigcelium.marshal([]const u8, jc.io, jc.store.wo(), ""),
    };
    return .{ .err = try exec_root.task_marshaller.makeAnyValue(exec_root.Failure, jc.io, jc.store.wo(), f) };
}

// isPagesFunctionFile reports whether `path` names a file Pages treats as
// Functions configuration rather than an asset. Static deployments may not
// carry them.
fn isPagesFunctionFile(path: []const u8) bool {
    const names = [_][]const u8{ "_worker.js", "_worker.bundle", "_routes.json", "_redirects", "_headers" };
    for (names) |name| {
        if (std.mem.eql(u8, path, name)) return true;
    }
    return std.mem.startsWith(u8, path, "functions/") or std.mem.eql(u8, path, "functions");
}

// assetLess orders assets largest first, then by path, so bucketing is
// deterministic.
fn assetLess(_: void, a: Asset, b: Asset) bool {
    if (a.size != b.size) return a.size > b.size;
    return std.mem.order(u8, a.path, b.path) == .lt;
}

// extensionOf returns a file path's extension without the dot, as Node's
// path.extname does: the segment after the last dot of the basename, or ""
// when there is none (dotfiles and trailing dots included).
fn extensionOf(path: []const u8) []const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    if (dot == 0 or dot + 1 == base.len) return "";
    return base[dot + 1 ..];
}

// contentTypeFor maps an asset path's extension to the MIME type its upload
// carries. Unknown extensions fall back to application/octet-stream.
fn contentTypeFor(path: []const u8) []const u8 {
    const ext = extensionOf(path);
    if (ext.len == 0) return "application/octet-stream";
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "html", "text/html" },
        .{ "htm", "text/html" },
        .{ "css", "text/css" },
        .{ "js", "text/javascript" },
        .{ "mjs", "text/javascript" },
        .{ "cjs", "text/javascript" },
        .{ "json", "application/json" },
        .{ "map", "application/json" },
        .{ "txt", "text/plain" },
        .{ "md", "text/markdown" },
        .{ "csv", "text/csv" },
        .{ "xml", "application/xml" },
        .{ "yaml", "application/yaml" },
        .{ "yml", "application/yaml" },
        .{ "toml", "application/toml" },
        .{ "svg", "image/svg+xml" },
        .{ "png", "image/png" },
        .{ "jpg", "image/jpeg" },
        .{ "jpeg", "image/jpeg" },
        .{ "gif", "image/gif" },
        .{ "webp", "image/webp" },
        .{ "avif", "image/avif" },
        .{ "ico", "image/x-icon" },
        .{ "bmp", "image/bmp" },
        .{ "tif", "image/tiff" },
        .{ "tiff", "image/tiff" },
        .{ "woff", "font/woff" },
        .{ "woff2", "font/woff2" },
        .{ "ttf", "font/ttf" },
        .{ "otf", "font/otf" },
        .{ "eot", "application/vnd.ms-fontobject" },
        .{ "wasm", "application/wasm" },
        .{ "pdf", "application/pdf" },
        .{ "mp3", "audio/mpeg" },
        .{ "mp4", "video/mp4" },
        .{ "webm", "video/webm" },
        .{ "ogg", "audio/ogg" },
        .{ "ogv", "video/ogg" },
        .{ "wav", "audio/wav" },
        .{ "flac", "audio/flac" },
        .{ "vtt", "text/vtt" },
        .{ "webmanifest", "application/manifest+json" },
        .{ "zip", "application/zip" },
        .{ "gz", "application/gzip" },
        .{ "tar", "application/x-tar" },
        .{ "atom", "application/atom+xml" },
        .{ "rss", "application/rss+xml" },
    });
    return map.get(ext) orelse "application/octet-stream";
}

// jsonField reads `key` out of a JSON object value, or null when the value
// is not an object or has no such key.
fn jsonField(value: std.json.Value, key: []const u8) ?std.json.Value {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    return obj.get(key);
}
