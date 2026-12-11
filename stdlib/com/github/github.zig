//! github.zig is the guest-side GitHub Releases client. It runs as a dnu
//! usermode program (see main.zig): requests travel over the usermode HTTP
//! device (`dnu/svc/http.zig`), and the host injects the token from its
//! granted HTTPClient capability, so the token never enters the guest.
//!
//! The API surface mirrors the former host client: resolve a release by tag,
//! page through its assets, delete a same-named asset, and upload a file. The
//! caller (main.zig) reads the request from the mounted filesystem and writes
//! the result back to the writable upper.

const std = @import("std");
const svc = @import("dnu/svc");
const http = svc.http;

/// max_asset_size is GitHub's per-file limit (2 GiB).
pub const max_asset_size: usize = 2 * 1024 * 1024 * 1024;
/// assets_per_page is the page size used when listing a release's assets.
pub const assets_per_page: u64 = 100;

/// apiBase is the public GitHub REST API base URL.
pub const apiBase = "https://api.github.com";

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

/// ReleaseUpload is the run's result, written to /result.json.
pub const ReleaseUpload = struct {
    owner: []const u8,
    repo: []const u8,
    tag: []const u8,
    release_id: u64,
    assets: []const Asset,
};

/// Client is an authenticated GitHub API client. Every method performs one
/// endpoint's request and parses its response; on an API-level failure the
/// method returns error.GithubApi and leaves a human-readable message in
/// `detail`.
pub const Client = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// http is the host-granted HTTP device. `base` is the API base URL; a
    /// request's absolute URL is passed as the device's session URL.
    http: *http.Client,
    base: []const u8,
    /// detail is the message from the most recent API failure.
    detail: ?[]const u8 = null,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, dev: *http.Client, base: []const u8) Client {
        return .{ .alloc = alloc, .io = io, .http = dev, .base = base };
    }

    /// releaseByTag resolves the release whose tag is `tag`.
    pub fn releaseByTag(self: *Client, owner: []const u8, repo: []const u8, tag: []const u8) !Release {
        var url = std.Io.Writer.Allocating.init(self.alloc);
        defer url.deinit();
        try url.writer.print("{s}/repos/{s}/{s}/releases/tags/", .{ self.base, owner, repo });
        try percentEncode(&url.writer, tag);

        var parsed = try self.requestJson(.GET, url.written(), null, "");
        defer parsed.deinit();
        const id = jsonUint(parsed.value, "id") orelse return self.malformed("release");
        const tag_name = (try self.dupeString(parsed.value, "tag_name")) orelse return self.malformed("release");
        const raw_upload = (try self.dupeString(parsed.value, "upload_url")) orelse return self.malformed("release");
        const brace = std.mem.indexOfScalar(u8, raw_upload, '{') orelse raw_upload.len;
        return .{ .id = id, .tag_name = tag_name, .upload_url = raw_upload[0..brace] };
    }

    /// findAsset returns the id of the release asset named `name`, or null.
    pub fn findAsset(self: *Client, owner: []const u8, repo: []const u8, release_id: u64, name: []const u8) !?u64 {
        var page: u64 = 1;
        while (true) : (page += 1) {
            const url = try std.fmt.allocPrint(self.alloc, "{s}/repos/{s}/{s}/releases/{d}/assets?per_page={d}&page={d}", .{ self.base, owner, repo, release_id, assets_per_page, page });
            defer self.alloc.free(url);

            var parsed = try self.requestJson(.GET, url, null, "");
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
        const raw = try self.request(.DELETE, url, null, "");
        self.alloc.free(raw);
    }

    /// uploadAsset uploads `data` as an asset named `name` on `release`.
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

    fn assetFrom(self: *Client, value: std.json.Value) !Asset {
        return .{
            .id = jsonUint(value, "id") orelse return self.malformed("asset"),
            .name = (try self.dupeString(value, "name")) orelse return self.malformed("asset"),
            .size = jsonUint(value, "size") orelse 0,
            .content_type = (try self.dupeString(value, "content_type")) orelse "",
            .browser_download_url = (try self.dupeString(value, "browser_download_url")) orelse "",
        };
    }

    fn requestJson(self: *Client, method: http.Method, url: []const u8, content_type: ?[]const u8, body: []const u8) !std.json.Parsed(std.json.Value) {
        const raw = try self.request(method, url, content_type, body);
        defer self.alloc.free(raw);
        return std.json.parseFromSlice(std.json.Value, self.alloc, raw, .{ .allocate = .alloc_always }) catch {
            self.detail = "malformed GitHub response";
            return error.GithubApi;
        };
    }

    /// request performs one HTTP request and returns the owned response body.
    /// The token is not sent here: the host's HTTPClient injects it.
    fn request(self: *Client, method: http.Method, url: []const u8, content_type: ?[]const u8, body: []const u8) ![]u8 {
        var headers_buf: [3]http.Header = undefined;
        headers_buf[0] = .{ .key = "accept", .value = "application/vnd.github+json" };
        headers_buf[1] = .{ .key = "x-github-api-version", .value = "2022-11-28" };
        var n: usize = 2;
        if (content_type) |ct| {
            headers_buf[n] = .{ .key = "content-type", .value = ct };
            n += 1;
        }

        // The absolute URL is the device's session URL; the host checks it
        // against the granted client's allowed prefixes.
        const resp = self.http.do(self.io, .{
            .method = method,
            .url = url,
            .path = "",
            .headers = headers_buf[0..n],
            .body = body,
        }) catch {
            self.detail = "GitHub request failed";
            return error.GithubApi;
        };
        const raw = try self.alloc.dupe(u8, resp.body);
        if (resp.status < 200 or resp.status >= 300) {
            self.detail = try std.fmt.allocPrint(self.alloc, "HTTP {d}: {s}", .{ resp.status, std.mem.trim(u8, raw[0..@min(raw.len, 200)], " \r\n\t") });
            self.alloc.free(raw);
            return error.GithubApi;
        }
        return raw;
    }

    fn malformed(self: *Client, what: []const u8) anyerror {
        self.detail = std.fmt.allocPrint(self.alloc, "malformed {s} response", .{what}) catch null;
        return error.GithubApi;
    }

    fn dupeString(self: *Client, value: std.json.Value, key: []const u8) !?[]const u8 {
        const s = jsonString(value, key) orelse return null;
        return try self.alloc.dupe(u8, s);
    }
};

/// percentEncode writes `raw` percent-encoded, leaving RFC 3986 unreserved
/// characters as-is.
pub fn percentEncode(w: *std.Io.Writer, raw: []const u8) !void {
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

fn jsonField(value: std.json.Value, key: []const u8) ?std.json.Value {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    return obj.get(key);
}

fn jsonString(value: std.json.Value, key: []const u8) ?[]const u8 {
    const field = jsonField(value, key) orelse return null;
    return switch (field) {
        .string => |s| s,
        else => null,
    };
}

fn jsonUint(value: std.json.Value, key: []const u8) ?u64 {
    const field = jsonField(value, key) orelse return null;
    return switch (field) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .float => |f| if (f >= 0 and f == @floor(f)) @intFromFloat(f) else null,
        else => null,
    };
}

/// contentTypeFor maps an asset path's extension to the MIME type its upload
/// carries. Unknown extensions fall back to application/octet-stream.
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
