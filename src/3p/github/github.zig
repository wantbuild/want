//! github.zig is a client for GitHub's Releases REST API and the
//! `io.push_github_release` operator that uses it.
//!
//! The operator uploads a directory's files as the assets of an existing
//! release: it resolves the release by tag, replaces any asset already
//! carrying a file's name, and uploads the file. `Client` owns every API
//! call; `execReleaseUpload` is the executor entry point that walks the asset
//! tree, resolves the credentials port, and drives the client. Secrets stay
//! out of the store: only the port token travels in the task, and the
//! `GITHUB_TOKEN` behind it never leaves this op.
//!
//! The preferred way to supply the token is a spore file passed to
//! `--secrets`:
//!
//!   // ~/.config/want/github.sp
//!   .GITHUB_TOKEN = "..."
//!
//!   want build --publish --secrets github:~/.config/want/github.sp
const std = @import("std");
const sys = @import("sys");
const exec_root = @import("exec");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const mime = @import("mime");

pub const OP_PUSH_GITHUB_RELEASE = "io.push_github_release";

// op_names is the github op family, advertised by the io executor.
pub const op_names = [_][]const u8{OP_PUSH_GITHUB_RELEASE};

/// default_api_base is the public GitHub REST API base URL.
pub const default_api_base = "https://api.github.com";

/// token_key is the secrets-map key holding a token with write access to the
/// repository's releases (contents: write). The preferred way to supply it is
/// a spore file passed to --secrets:
///
///   // ~/.config/want/github.sp
///   .GITHUB_TOKEN = "..."
///
///   want build --publish --secrets github:~/.config/want/github.sp
pub const token_key = "GITHUB_TOKEN";

/// max_asset_size is GitHub's per-file limit (2 GiB).
const max_asset_size = 2 * 1024 * 1024 * 1024;
/// assets_per_page is the page size used when listing a release's assets.
const assets_per_page = 100;

/// ReleaseUploadTask is the input to the io.push_github_release operator: the
/// existing release to attach assets to (by owner, repository, and tag), the
/// directory whose files become assets, and the credentials port. `secrets`
/// is the port supplied with `--secrets` and must resolve to a map carrying
/// token_key.
pub const ReleaseUploadTask = struct {
    owner: []const u8,
    repo: []const u8,
    /// tag names the existing release the assets are uploaded to.
    tag: []const u8,
    /// assets is the directory tree: every top-level file becomes one release
    /// asset, named by its path. An asset whose name already exists on the
    /// release is replaced.
    assets: wantfs.Segment,
    /// secrets resolves to a `.secrets` map with a token_key entry.
    secrets: myc.Port(void, void),
};

/// Release is the release a tag names, as the upload endpoints need it.
pub const Release = struct {
    id: u64,
    tag_name: []const u8,
    /// upload_url is the asset upload endpoint with GitHub's `{?name,label}`
    /// URI template suffix removed.
    upload_url: []const u8,
};

/// Asset is one uploaded release asset, as GitHub reports it.
pub const Asset = struct {
    id: u64,
    name: []const u8,
    size: u64,
    content_type: []const u8,
    browser_download_url: []const u8,
};

/// ReleaseUpload is the operator's result: the release and the assets it now
/// carries.
pub const ReleaseUpload = struct {
    owner: []const u8,
    repo: []const u8,
    tag: []const u8,
    release_id: u64,
    assets: []const Asset,
};

/// Client is an authenticated GitHub API client. Every method performs one
/// endpoint's request and parses its response; on an API-level failure
/// (non-2xx status or a malformed body) the method returns error.GithubApi
/// and leaves a human-readable message in `detail` for the caller to
/// surface. Transport errors propagate unchanged.
pub const Client = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// base is the REST API base URL, e.g. default_api_base.
    base: []const u8,
    /// token is the bearer token sent with every request.
    token: []const u8,
    /// detail is the message from the most recent API failure. It is owned by
    /// alloc and valid until the next call.
    detail: ?[]const u8 = null,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, base: []const u8, token: []const u8) Client {
        return .{ .alloc = alloc, .io = io, .base = base, .token = token };
    }

    /// releaseByTag resolves the release whose tag is `tag`. A missing release
    /// is an API failure (its detail carries GitHub's 404 body).
    pub fn releaseByTag(self: *Client, owner: []const u8, repo: []const u8, tag: []const u8) !Release {
        var url = std.Io.Writer.Allocating.init(self.alloc);
        defer url.deinit();
        try url.writer.print("{s}/repos/{s}/{s}/releases/tags/", .{ self.base, owner, repo });
        // A tag may contain '/', so it has to survive as one path segment.
        try percentEncode(&url.writer, tag);

        var parsed = try self.requestJson(.GET, url.written(), null, null);
        defer parsed.deinit();
        const id = jsonUint(parsed.value, "id") orelse return self.malformed("release");
        const tag_name = (try self.dupeString(parsed.value, "tag_name")) orelse return self.malformed("release");
        const raw_upload = (try self.dupeString(parsed.value, "upload_url")) orelse return self.malformed("release");
        // The endpoint is a URI template: drop the `{?name,label}` suffix so
        // the name query can be appended directly. The slice keeps referencing
        // the owned string.
        const brace = std.mem.indexOfScalar(u8, raw_upload, '{') orelse raw_upload.len;
        return .{ .id = id, .tag_name = tag_name, .upload_url = raw_upload[0..brace] };
    }

    /// findAsset returns the id of the release asset named `name`, or null
    /// when the release does not carry one. The release's assets are listed
    /// page by page until the name appears or the list ends.
    pub fn findAsset(self: *Client, owner: []const u8, repo: []const u8, release_id: u64, name: []const u8) !?u64 {
        var page: u64 = 1;
        while (true) : (page += 1) {
            const url = try std.fmt.allocPrint(self.alloc, "{s}/repos/{s}/{s}/releases/{d}/assets?per_page={d}&page={d}", .{ self.base, owner, repo, release_id, assets_per_page, page });
            defer self.alloc.free(url);

            var parsed = try self.requestJson(.GET, url, null, null);
            defer parsed.deinit();
            const arr = switch (parsed.value) {
                .array => |a| a,
                else => return self.malformed("assets"),
            };
            for (arr.items) |item| {
                const item_name = jsonString(item, "name") orelse continue;
                if (!std.mem.eql(u8, item_name, name)) continue;
                return jsonUint(item, "id") orelse return self.malformed("asset");
            }
            if (arr.items.len < assets_per_page) return null;
        }
    }

    /// deleteAsset deletes one release asset by id.
    pub fn deleteAsset(self: *Client, owner: []const u8, repo: []const u8, asset_id: u64) !void {
        const url = try std.fmt.allocPrint(self.alloc, "{s}/repos/{s}/{s}/releases/assets/{d}", .{ self.base, owner, repo, asset_id });
        defer self.alloc.free(url);
        const raw = try self.request(.DELETE, url, null, null);
        self.alloc.free(raw);
    }

    /// uploadAsset uploads `data` as an asset named `name` on `release`. The
    /// upload target is the release's upload_url, with the name carried as its
    /// percent-encoded `name` query parameter.
    pub fn uploadAsset(self: *Client, release: Release, name: []const u8, content_type: []const u8, data: []const u8) !Asset {
        var url = std.Io.Writer.Allocating.init(self.alloc);
        defer url.deinit();
        try url.writer.writeAll(release.upload_url);
        try url.writer.writeAll("?name=");
        try percentEncode(&url.writer, name);

        var parsed = try self.requestJson(.POST, url.written(), content_type, data);
        defer parsed.deinit();
        return self.assetFrom(parsed.value);
    }

    // assetFrom parses one asset object from the API. Fields GitHub always
    // sends are required; the informational ones fall back to empty.
    fn assetFrom(self: *Client, value: std.json.Value) !Asset {
        return .{
            .id = jsonUint(value, "id") orelse return self.malformed("asset"),
            .name = (try self.dupeString(value, "name")) orelse return self.malformed("asset"),
            .size = jsonUint(value, "size") orelse 0,
            .content_type = (try self.dupeString(value, "content_type")) orelse "",
            .browser_download_url = (try self.dupeString(value, "browser_download_url")) orelse "",
        };
    }

    // requestJson performs one request and parses the response body as a JSON
    // value. A non-2xx status or an unparsable body sets `detail` and returns
    // error.GithubApi.
    fn requestJson(self: *Client, method: std.http.Method, url: []const u8, content_type: ?[]const u8, body: ?[]const u8) !std.json.Parsed(std.json.Value) {
        const raw = try self.request(method, url, content_type, body);
        defer self.alloc.free(raw);
        return std.json.parseFromSlice(std.json.Value, self.alloc, raw, .{}) catch {
            self.detail = "malformed GitHub response";
            return error.GithubApi;
        };
    }

    // request performs one HTTP request and returns the owned response body.
    // A non-2xx status is an API failure with the body (trimmed) as detail.
    fn request(self: *Client, method: std.http.Method, url: []const u8, content_type: ?[]const u8, body: ?[]const u8) ![]u8 {
        const uri = std.Uri.parse(url) catch {
            self.detail = "invalid GitHub API URL";
            return error.GithubApi;
        };
        const auth = try std.fmt.allocPrint(self.alloc, "Bearer {s}", .{self.token});
        defer self.alloc.free(auth);

        // std.http serializes extra_headers (privileged_headers only survive
        // redirects), so the token goes in extra_headers and redirects are
        // refused rather than followed, keeping the token on the API host.
        var headers_buf: [4]std.http.Header = undefined;
        headers_buf[0] = .{ .name = "authorization", .value = auth };
        headers_buf[1] = .{ .name = "accept", .value = "application/vnd.github+json" };
        headers_buf[2] = .{ .name = "x-github-api-version", .value = "2022-11-28" };
        var n: usize = 3;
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
            return error.GithubApi;
        }
        return raw;
    }

    // malformed records a malformed-response detail for `what` and returns
    // the API failure.
    fn malformed(self: *Client, what: []const u8) anyerror {
        self.detail = std.fmt.allocPrint(self.alloc, "malformed {s} response", .{what}) catch null;
        return error.GithubApi;
    }

    // dupeString reads `key` out of the object `value` and copies the string
    // into the client's allocator (the parsed tree is freed by the caller).
    fn dupeString(self: *Client, value: std.json.Value, key: []const u8) !?[]const u8 {
        const s = jsonString(value, key) orelse return null;
        return try self.alloc.dupe(u8, s);
    }
};

/// execReleaseUpload is the io.push_github_release operator: it resolves the
/// credentials map, collects the asset directory's top-level files, resolves
/// the release by tag, and for every file replaces any same-named asset and
/// uploads it. Success is never cached (the op has side effects).
pub fn execReleaseUpload(jc: *sys.Ctx, base: []const u8, task: ReleaseUploadTask) !sys.Result {
    var arena = std.heap.ArenaAllocator.init(jc.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (task.owner.len == 0) return error.MissingOwner;
    if (task.repo.len == 0) return error.MissingRepo;
    if (task.tag.len == 0) return error.MissingTag;

    const token = resolveToken(jc, task.secrets) catch |err| return credentialError(jc, err);
    var client = Client.init(alloc, jc.io, base, token);

    // Local checks first: the asset tree's shape is validated before any
    // network call, so a bad tree fails without touching GitHub.
    const names = try collectAssets(jc, alloc, task.assets);
    if (names.len == 0) return error.NoAssets;
    // Sort by name so the upload order (and request order) is deterministic.
    std.mem.sort([]const u8, names, {}, nameLess);

    const release = client.releaseByTag(task.owner, task.repo, task.tag) catch |err| return apiError(jc, &client, err);

    var uploaded = std.array_list.Managed(Asset).init(alloc);
    for (names) |name| {
        // An existing same-named asset is replaced: GitHub has no atomic
        // replace, so the old asset is deleted before the upload.
        const existing = client.findAsset(task.owner, task.repo, release.id, name) catch |err| return apiError(jc, &client, err);
        if (existing) |asset_id| {
            client.deleteAsset(task.owner, task.repo, asset_id) catch |err| return apiError(jc, &client, err);
        }
        const data = try wantfs.readFileAlloc(jc.io, alloc, jc.store.ro(), task.assets, name);
        defer alloc.free(data);
        if (data.len > max_asset_size) return error.AssetTooLarge;
        const asset = client.uploadAsset(release, name, mime.contentTypeFor(name), data) catch |err| return apiError(jc, &client, err);
        try uploaded.append(asset);
    }

    const result = ReleaseUpload{
        .owner = task.owner,
        .repo = task.repo,
        .tag = task.tag,
        .release_id = release.id,
        .assets = try uploaded.toOwnedSlice(),
    };
    std.log.info("github: uploaded {d} assets to {s}/{s} release {s}", .{ result.assets.len, task.owner, task.repo, task.tag });
    return .{ .ok = .{
        .value = try exec_root.task_marshaller.makeAnyValue(ReleaseUpload, jc.io, jc.store.wo(), result),
        .do_not_cache = true,
    } };
}

// resolveToken resolves the credentials port to a GitHub token: the port must
// be a `.secrets` map (a --secrets spore package, preferably a file exporting
// `.GITHUB_TOKEN`) carrying the token key. A raw `.secret` port is bytes with
// nowhere to carry the key, so it is rejected.
fn resolveToken(jc: *sys.Ctx, port: myc.Port(void, void)) ![]const u8 {
    const cap = jc.lookupPort(port) orelse return error.UnknownSecretsPort;
    return switch (cap) {
        .secrets => |map| blk: {
            const token = map.get(token_key) orelse return error.MissingGithubToken;
            if (token.len == 0) return error.MissingGithubToken;
            break :blk token;
        },
        else => error.InvalidSecretsPort,
    };
}

// collectAssets walks the asset tree and returns the names of its top-level
// files (owned by alloc). Nested files are rejected: a release asset's name
// cannot contain a '/'. The iterator reuses its path buffer, so every name is
// copied out before the next entry.
fn collectAssets(jc: *sys.Ctx, alloc: std.mem.Allocator, root: wantfs.Segment) ![][]const u8 {
    var names = std.array_list.Managed([]const u8).init(alloc);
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
        if (std.mem.indexOfScalar(u8, entry.key.path, '/') != null) return error.NestedAsset;
        try names.append(try alloc.dupe(u8, entry.key.path));
    }
    return names.toOwnedSlice();
}

// nameLess orders asset names lexicographically, making the upload order
// deterministic.
fn nameLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

// apiError turns a Client API failure into the job's Failure result (so the
// message reaches the build log); any other error keeps propagating.
fn apiError(jc: *sys.Ctx, client: *Client, err: anyerror) anyerror!sys.Result {
    if (err != error.GithubApi) return err;
    return failureResult(jc, "GithubApi", client.detail orelse "GitHub API request failed");
}

// credentialError turns a credentials-port failure into the job's Failure
// result, with a message naming the preferred --secrets spore file.
fn credentialError(jc: *sys.Ctx, err: anyerror) anyerror!sys.Result {
    const message = switch (err) {
        error.MissingGithubToken => "missing GITHUB_TOKEN: pass --secrets github:<file> with .GITHUB_TOKEN = \"...\"",
        error.InvalidSecretsPort => "invalid credentials port: pass --secrets github:<file>, not --secret",
        error.UnknownSecretsPort => "unknown credentials port: pass --secrets github:<file>",
        else => return err,
    };
    return failureResult(jc, @errorName(err), message);
}

// failureResult marshals an application failure into a sys.Result.err.
fn failureResult(jc: *sys.Ctx, code: []const u8, message: []const u8) !sys.Result {
    const f = exec_root.Failure{
        .code = try zigcelium.marshal([]const u8, jc.io, jc.store.wo(), code),
        .message = try zigcelium.marshal([]const u8, jc.io, jc.store.wo(), message),
        .trace = try zigcelium.marshal([]const u8, jc.io, jc.store.wo(), ""),
    };
    return .{ .err = try exec_root.task_marshaller.makeAnyValue(exec_root.Failure, jc.io, jc.store.wo(), f) };
}

// percentEncode writes `raw` percent-encoded, leaving only RFC 3986
// unreserved characters (ALPHA / DIGIT / "-" / "." / "_" / "~") as-is. It is
// used for URL path segments and query values alike: an asset name's spaces
// and a tag's slashes both have to survive as one component.
fn percentEncode(w: *std.Io.Writer, raw: []const u8) !void {
    var start: usize = 0;
    for (raw, 0..) |char, index| {
        switch (char) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => continue,
            else => {},
        }
        try w.print("{s}%{X:0>2}", .{ raw[start..index], char });
        start = index + 1;
    }
    try w.writeAll(raw[start..]);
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

// jsonString reads a string field, or null when it is absent or not a string.
fn jsonString(value: std.json.Value, key: []const u8) ?[]const u8 {
    const field = jsonField(value, key) orelse return null;
    return switch (field) {
        .string => |s| s,
        else => null,
    };
}

// jsonUint reads a non-negative integer field, or null when it is absent or
// not a number.
fn jsonUint(value: std.json.Value, key: []const u8) ?u64 {
    const field = jsonField(value, key) orelse return null;
    return switch (field) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .float => |f| if (f >= 0 and f == @floor(f)) @intFromFloat(f) else null,
        else => null,
    };
}

test {
    _ = @import("github_test.zig");
}
