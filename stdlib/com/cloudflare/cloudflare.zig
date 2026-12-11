//! cloudflare.zig is the guest-side Cloudflare Pages Direct Upload client. It
//! runs as a dnu usermode program (see main.zig): requests travel over the
//! usermode HTTP device, and the host injects the account API token from its
//! granted HTTPClient capability. The short-lived upload JWT is fetched by the
//! guest and sent as its own authorization header (the host lets a request
//! header override the client's credential header).

const std = @import("std");
const svc = @import("dnu/svc");
const http = svc.http;

/// max_file_size is Pages' per-file limit (25 MiB).
pub const max_file_size: usize = 25 * 1024 * 1024;
/// max_file_count is the default per-deployment file limit.
pub const max_file_count: usize = 20_000;
/// max_bucket_size and max_bucket_files cap one asset upload request.
pub const max_bucket_size: usize = 40 * 1024 * 1024;
pub const max_bucket_files: usize = 2_000;
/// max_commit_message_bytes is Pages' commit-message ceiling (384 bytes).
pub const max_commit_message_bytes: usize = 384;

/// Asset is one file to deploy: its path (relative to the asset root, no
/// leading slash), the hash Pages keys it by, its size, and its MIME type.
pub const Asset = struct {
    path: []const u8,
    /// hash is 32 lowercase hex characters: the first 16 bytes of
    /// blake3(base64(contents) ++ extension), Pages' asset key.
    hash: [32]u8,
    size: usize,
    content_type: []const u8,
};

/// Upload is one asset in an upload bucket.
pub const Upload = struct {
    hash: []const u8,
    content_type: []const u8,
    data: []const u8,
};

/// PagesDeployment is the deployment Cloudflare created.
pub const PagesDeployment = struct {
    id: []const u8,
    url: []const u8,
    environment: []const u8,
    short_id: []const u8,
    project_name: []const u8,
};

/// Client is an authenticated Cloudflare API client. Every method performs one
/// endpoint's request and parses its `result`; on an API-level failure the
/// method returns error.CloudflareApi and leaves a message in `detail`.
pub const Client = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    http: *http.Client,
    base: []const u8,
    detail: ?[]const u8 = null,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, dev: *http.Client, base: []const u8) Client {
        return .{ .alloc = alloc, .io = io, .http = dev, .base = base };
    }

    /// uploadToken fetches a short-lived JWT for the project's asset
    /// operations. The account API token is injected by the host.
    pub fn uploadToken(self: *Client, account: []const u8, name: []const u8) ![]const u8 {
        const path = try std.fmt.allocPrint(self.alloc, "/accounts/{s}/pages/projects/{s}/upload-token", .{ account, name });
        defer self.alloc.free(path);
        var parsed = try self.requestResult(.GET, path, null, null, "");
        defer parsed.deinit();
        const result = jsonField(parsed.value, "result") orelse return self.malformed("upload-token");
        return (try self.dupeString(result, "jwt")) orelse return self.malformed("upload-token");
    }

    /// checkMissing asks which of the assets' hashes the account does not
    /// already hold, one flag per asset in order (true means upload).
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

    /// uploadAssets uploads one bucket of assets: base64 values tagged with
    /// their content type, the KV bulk write shape.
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

    /// upsertHashes registers the deployment's hashes as recently uploaded.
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

    /// createDeployment creates the deployment from `manifest` on `branch`.
    /// The account API token is injected by the host.
    pub fn createDeployment(self: *Client, account: []const u8, name: []const u8, manifest: []const u8, branch: []const u8, message: []const u8) !PagesDeployment {
        // A fixed boundary is enough: the multipart parts are a JSON object
        // and short strings, none of which can contain this token.
        const boundary = "want-pages-boundary-7MA4YWxkTrZu0gW";

        var body = std.Io.Writer.Allocating.init(self.alloc);
        defer body.deinit();
        const w = &body.writer;
        try w.print("--{s}\r\nContent-Disposition: form-data; name=\"manifest\"\r\n\r\n", .{boundary});
        try w.writeAll(manifest);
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

        var parsed = try self.requestResult(.POST, path, null, content_type, body.written());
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

    /// manifestJson renders the deployment manifest: `"/path" -> hash`.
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

    fn requestResult(self: *Client, method: http.Method, path: []const u8, jwt: ?[]const u8, content_type: ?[]const u8, body: []const u8) !std.json.Parsed(std.json.Value) {
        const raw = try self.request(method, path, jwt, content_type, body);
        defer self.alloc.free(raw);
        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, raw, .{ .allocate = .alloc_always }) catch {
            self.detail = "malformed Cloudflare response";
            return error.CloudflareApi;
        };
        errdefer parsed.deinit();
        try self.checkSuccess(parsed.value);
        return parsed;
    }

    fn request(self: *Client, method: http.Method, path: []const u8, jwt: ?[]const u8, content_type: ?[]const u8, body: []const u8) ![]u8 {
        const url = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ self.base, path });
        defer self.alloc.free(url);

        var headers_buf: [2]http.Header = undefined;
        var n: usize = 0;
        var auth: []const u8 = "";
        if (jwt) |j| {
            auth = try std.fmt.allocPrint(self.alloc, "Bearer {s}", .{j});
            headers_buf[n] = .{ .key = "authorization", .value = auth };
            n += 1;
        }
        defer if (jwt != null) self.alloc.free(auth);
        if (content_type) |ct| {
            headers_buf[n] = .{ .key = "content-type", .value = ct };
            n += 1;
        }

        const resp = self.http.do(self.io, .{
            .method = method,
            .url = url,
            .path = "",
            .headers = headers_buf[0..n],
            .body = body,
        }) catch {
            self.detail = "Cloudflare request failed";
            return error.CloudflareApi;
        };
        const raw = try self.alloc.dupe(u8, resp.body);
        if (resp.status < 200 or resp.status >= 300) {
            self.detail = try std.fmt.allocPrint(self.alloc, "HTTP {d}: {s}", .{ resp.status, std.mem.trim(u8, raw[0..@min(raw.len, 200)], " \r\n\t") });
            self.alloc.free(raw);
            return error.CloudflareApi;
        }
        return raw;
    }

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

    fn malformed(self: *Client, what: []const u8) anyerror {
        self.detail = std.fmt.allocPrint(self.alloc, "malformed {s} response", .{what}) catch null;
        return error.CloudflareApi;
    }

    fn dupeString(self: *Client, value: std.json.Value, key: []const u8) !?[]const u8 {
        const field = jsonField(value, key) orelse return null;
        const s = switch (field) {
            .string => |x| x,
            else => return null,
        };
        return try self.alloc.dupe(u8, s);
    }
};

/// isPagesFunctionFile reports whether `path` names a file Pages treats as
/// Functions configuration rather than an asset.
pub fn isPagesFunctionFile(path: []const u8) bool {
    const names = [_][]const u8{ "_worker.js", "_worker.bundle", "_routes.json", "_redirects", "_headers" };
    for (names) |name| {
        if (std.mem.eql(u8, path, name)) return true;
    }
    return std.mem.startsWith(u8, path, "functions/") or std.mem.eql(u8, path, "functions");
}

/// assetLess orders assets largest first, then by path, so bucketing is
/// deterministic.
pub fn assetLess(_: void, a: Asset, b: Asset) bool {
    if (a.size != b.size) return a.size > b.size;
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn jsonField(value: std.json.Value, key: []const u8) ?std.json.Value {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    return obj.get(key);
}

/// contentTypeFor maps an asset path's extension to its MIME type.
pub fn contentTypeFor(path: []const u8) []const u8 {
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

fn extensionOf(path: []const u8) []const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    if (dot == 0 or dot + 1 == base.len) return "";
    return base[dot + 1 ..];
}
