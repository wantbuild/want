//! serve_http.zig implements the HTTP server behind `want serve-http`. The
//! command (build.zig's serveHttp) builds the workspace and hands the built
//! output filesystem to `serve`: a wantfs.Segment for the tree's shape and a
//! stores.RO for the file bytes. The server is read-only: a directory renders
//! an HTML index of links, a file is written with a content type guessed from
//! its extension, and an unknown path is a 404.
//!
//! One response is served per connection and closes it (`Connection: close`),
//! so the single-threaded accept loop is never held open by a keep-alive
//! connection the client sends no further request on. The tree is a snapshot:
//! the server keeps serving what it was handed, no matter what the working
//! tree does afterwards.
const std = @import("std");
const builtin = @import("builtin");
const stores = @import("stores");
const wantfs = @import("wantfs");

/// parseListenAddress parses the `<listen-addr>` argument: an IPv4 or
/// bracketed-IPv6 literal with an explicit port ("127.0.0.1:8080",
/// "[::1]:8080"). ":8080" binds all interfaces. A bare address without a port
/// is rejected rather than silently binding an ephemeral one.
pub fn parseListenAddress(text: []const u8) error{ MissingPort, InvalidAddress, InvalidPort }!std.Io.net.IpAddress {
    if (text.len == 0) return error.InvalidAddress;
    if (text[0] == ':') {
        const port = std.fmt.parseInt(u16, text[1..], 10) catch return error.InvalidPort;
        return .{ .ip4 = std.Io.net.Ip4Address.unspecified(port) };
    }
    if (!hasPort(text)) return error.MissingPort;
    return std.Io.net.IpAddress.parseLiteral(text);
}

/// hasPort reports whether `text` names an explicit port: for a bracketed
/// IPv6 literal, a ':' after the closing ']'; otherwise any ':'.
fn hasPort(text: []const u8) bool {
    if (text[0] == '[') {
        const close = std.mem.findScalar(u8, text, ']') orelse return false;
        return close + 1 < text.len and text[close + 1] == ':';
    }
    return std.mem.findScalar(u8, text, ':') != null;
}

/// serve binds `address` and serves `segment` from `ro` until the io is
/// cancelled. A bind or accept failure is returned; a connection that fails
/// mid-request is dropped. The CLI runs this for the life of the process.
pub fn serve(io: std.Io, alloc: std.mem.Allocator, address: std.Io.net.IpAddress, segment: wantfs.Segment, ro: stores.RO) !void {
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    announce(io, listener.socket.address);
    return serveListener(io, alloc, &listener, segment, ro);
}

/// announce reports the bound address on stderr: the port is only known after
/// bind (0 requests an ephemeral one), and the default log level hides info
/// lines, so the server would otherwise start silently.
fn announce(io: std.Io, address: std.Io.net.IpAddress) void {
    // Tests must not write to their captured stderr (see DEV.md).
    if (comptime builtin.is_test) return;
    var buf: [160]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(.stderr(), io, &buf);
    fw.interface.print("serve-http: serving on http://{f}\n", .{address}) catch {};
    fw.interface.flush() catch {};
}

/// serveListener accepts and serves connections one at a time. Each connection
/// carries exactly one response, so a client can only delay the next accept
/// for as long as it takes to send one request head. A cancellation lands in
/// `accept`, so `error.Canceled` is what stops the loop.
fn serveListener(io: std.Io, alloc: std.mem.Allocator, listener: *std.Io.net.Server, segment: wantfs.Segment, ro: stores.RO) !void {
    while (true) {
        const stream = try listener.accept(io);
        handleConnection(io, alloc, stream, segment, ro);
    }
}

/// handleConnection serves exactly one request on `stream` and closes it. All
/// errors are swallowed: the connection is closing anyway, and a client
/// hanging up mid-response is routine, not a server error.
fn handleConnection(io: std.Io, alloc: std.mem.Allocator, stream: std.Io.net.Stream, segment: wantfs.Segment, ro: stores.RO) void {
    defer stream.close(io);
    var recv_buf: [16 * 1024]u8 = undefined;
    var send_buf: [16 * 1024]u8 = undefined;
    var reader = stream.reader(io, &recv_buf);
    var writer = stream.writer(io, &send_buf);
    var server: std.http.Server = .init(&reader.interface, &writer.interface);
    var request = server.receiveHead() catch return;
    handleRequest(io, alloc, &request, segment, ro) catch {};
}

/// handleRequest routes one request over the built tree. GET and HEAD map a
/// path to a directory listing or a file's bytes (HEAD gets the headers, and
/// std's responder elides the body); everything else is 405. Each response
/// sets `keep_alive = false`, matching the one-request-per-connection loop.
fn handleRequest(io: std.Io, alloc: std.mem.Allocator, request: *std.http.Server.Request, segment: wantfs.Segment, ro: stores.RO) !void {
    if (request.head.method != .GET and request.head.method != .HEAD) {
        const headers = [_]std.http.Header{.{ .name = "allow", .value = "GET, HEAD" }};
        return request.respond("405 method not allowed\n", .{
            .status = .method_not_allowed,
            .keep_alive = false,
            .extra_headers = &headers,
        });
    }

    // The target is origin-form: path plus optional query, which is ignored.
    const target = request.head.target;
    const raw = target[0 .. std.mem.findScalar(u8, target, '?') orelse target.len];
    const trailing_slash = raw.len > 0 and raw[raw.len - 1] == '/';

    var path_buf: [wantfs.MAX_PATH_LEN]u8 = undefined;
    const path = normalizePath(raw, &path_buf) catch |err| switch (err) {
        error.PathTooLong => return respondText(request, .uri_too_long, "414 uri too long\n"),
        else => return respondText(request, .bad_request, "400 bad request\n"),
    };

    const found = find(io, alloc, ro, segment, path) catch
        return respondText(request, .internal_server_error, "500 internal server error\n");
    switch (found) {
        .missing => return respondText(request, .not_found, "404 not found\n"),
        .file => {
            // "hello.txt/" is not a file URL; only directories take the slash.
            if (trailing_slash) return respondText(request, .not_found, "404 not found\n");
            const data = wantfs.readFileAlloc(io, alloc, ro, segment, path) catch |err| switch (err) {
                error.MissingInfoEntry, error.UnexpectedInfoEntry => return respondText(request, .not_found, "404 not found\n"),
                else => return respondText(request, .internal_server_error, "500 internal server error\n"),
            };
            defer alloc.free(data);
            const headers = [_]std.http.Header{.{ .name = "content-type", .value = contentTypeFor(path) }};
            return request.respond(data, .{ .keep_alive = false, .extra_headers = &headers });
        },
        .dir => {
            // A directory URL needs its trailing slash, so the listing's
            // relative links resolve under it.
            if (!trailing_slash) {
                var location = std.Io.Writer.Allocating.init(alloc);
                defer location.deinit();
                try location.writer.writeByte('/');
                try std.Uri.Component.percentEncode(&location.writer, path, isPathChar);
                try location.writer.writeByte('/');
                const headers = [_]std.http.Header{.{ .name = "location", .value = location.written() }};
                return request.respond("", .{
                    .status = .moved_permanently,
                    .keep_alive = false,
                    .extra_headers = &headers,
                });
            }

            var out = std.Io.Writer.Allocating.init(alloc);
            defer out.deinit();
            try writeListing(io, alloc, ro, segment, path, &out.writer);
            const headers = [_]std.http.Header{.{ .name = "content-type", .value = "text/html; charset=utf-8" }};
            return request.respond(out.written(), .{ .keep_alive = false, .extra_headers = &headers });
        },
    }
}

/// Found is find's result: what a normalized, root-relative path names in the
/// tree.
const Found = enum { file, dir, missing };

/// find classifies `path` in one pass: an info entry exactly at the path makes
/// it a file, or a directory when its mode says so; any entry under `path/`
/// makes it a directory even without its own entry (tar-style trees omit
/// directory entries). The root is always a directory. The iterator's path
/// buffer is reused, so it is only compared, never retained.
fn find(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, segment: wantfs.Segment, path: []const u8) !Found {
    if (path.len == 0) return .dir;
    var prefix_buf: [wantfs.MAX_PATH_LEN + 1]u8 = undefined;
    @memcpy(prefix_buf[0..path.len], path);
    prefix_buf[path.len] = '/';
    const prefix = prefix_buf[0 .. path.len + 1];

    var is_file = false;
    var is_dir = false;
    var it = try wantfs.Iter.init(io, alloc, ro, segment, .{});
    defer it.deinit();
    while (try it.next(io)) |ent| {
        const p = ent.key.path;
        if (ent.key.end_at == 0 and std.mem.eql(u8, p, path)) {
            switch (ent.value) {
                .info => |info| {
                    const type_bits = info.mode & 0o170000;
                    if (type_bits == 0o040000) is_dir = true else is_file = true;
                },
                .extent => {},
            }
        }
        if (std.mem.startsWith(u8, p, prefix)) is_dir = true;
    }
    if (is_dir) return .dir;
    if (is_file) return .file;
    return .missing;
}

/// Child is one immediate child of a listed directory.
const Child = struct { name: []const u8, is_dir: bool };

/// childOf returns the immediate child of `prefix` that `p` lives under, or
/// null when `p` is not strictly below `prefix`. An empty prefix is the root.
/// The listing mirrors want.listOutput's, so `ls` and a directory page agree.
fn childOf(prefix: []const u8, p: []const u8) ?Child {
    if (prefix.len == 0) {
        const slash = std.mem.findScalar(u8, p, '/') orelse
            return .{ .name = p, .is_dir = false };
        if (slash == 0) return null;
        return .{ .name = p[0..slash], .is_dir = true };
    }
    if (p.len <= prefix.len or !std.mem.startsWith(u8, p, prefix)) return null;
    if (p[prefix.len] != '/') return null;
    const rest = p[prefix.len + 1 ..];
    if (rest.len == 0) return null;
    const slash = std.mem.findScalar(u8, rest, '/') orelse
        return .{ .name = rest, .is_dir = false };
    if (slash == 0) return null;
    return .{ .name = rest[0..slash], .is_dir = true };
}

/// writeListing collects the immediate children of `path` and renders them as
/// an HTML index: one link per entry (directories with a trailing slash), plus
/// a parent link. Links are percent-encoded and the anchor text is HTML
/// escaped, so arbitrary file names cannot break the page.
fn writeListing(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, segment: wantfs.Segment, path: []const u8, w: *std.Io.Writer) !void {
    var children: std.ArrayList(Child) = .empty;
    defer {
        for (children.items) |c| alloc.free(c.name);
        children.deinit(alloc);
    }

    var it = try wantfs.Iter.init(io, alloc, ro, segment, .{});
    defer it.deinit();
    while (try it.next(io)) |ent| {
        // Only info entries name a path; extents share their file's path.
        if (ent.key.end_at != 0) continue;
        const child = childOf(path, ent.key.path) orelse continue;
        const is_dir = child.is_dir or switch (ent.value) {
            .info => |info| (info.mode & 0o170000) == 0o040000,
            .extent => false,
        };
        // The iterator reuses its path buffer, so dupe before the next read.
        const name = try alloc.dupe(u8, child.name);
        var merged = false;
        for (children.items) |*c| {
            if (std.mem.eql(u8, c.name, name)) {
                c.is_dir = c.is_dir or is_dir;
                merged = true;
                break;
            }
        }
        if (merged) alloc.free(name) else try children.append(alloc, .{ .name = name, .is_dir = is_dir });
    }

    std.mem.sort(Child, children.items, {}, struct {
        fn lt(_: void, a: Child, b: Child) bool {
            return wantfs.comparePaths(a.name, b.name) == .lt;
        }
    }.lt);

    try w.writeAll("<!DOCTYPE html>\n<html>\n<head><meta charset=\"utf-8\"><title>Index of ");
    try writeIndexPath(w, path);
    try w.writeAll("</title></head>\n<body>\n<h1>Index of ");
    try writeIndexPath(w, path);
    try w.writeAll("</h1>\n<ul>\n");
    if (path.len > 0) try w.writeAll("<li><a href=\"../\">../</a></li>\n");
    for (children.items) |c| {
        try w.writeAll("<li><a href=\"");
        try std.Uri.Component.percentEncode(w, c.name, isPathChar);
        if (c.is_dir) try w.writeByte('/');
        try w.writeAll("\">");
        try writeHtmlEscaped(w, c.name);
        if (c.is_dir) try w.writeByte('/');
        try w.writeAll("</a></li>\n");
    }
    try w.writeAll("</ul>\n</body>\n</html>\n");
}

/// writeIndexPath writes the listing's display path: "/" plus the escaped
/// `path`, plus a trailing slash for non-root paths.
fn writeIndexPath(w: *std.Io.Writer, path: []const u8) !void {
    try w.writeByte('/');
    try writeHtmlEscaped(w, path);
    if (path.len > 0) try w.writeByte('/');
}

/// respondText sends a short plain-text response with `status`.
fn respondText(request: *std.http.Server.Request, status: std.http.Status, text: []const u8) !void {
    const headers = [_]std.http.Header{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }};
    return request.respond(text, .{ .status = status, .keep_alive = false, .extra_headers = &headers });
}

/// normalizePath turns a request target's path into a wantfs path, written to
/// `buf` (which must hold wantfs.MAX_PATH_LEN bytes) and returned as a slice
/// of it: the leading '/' is dropped, "." components and doubled '/' are
/// ignored, and percent-escapes are decoded. ".." components, NUL bytes, and
/// escapes that decode to '/' are rejected, so a request can only name a path
/// inside the tree. The empty string is the root.
fn normalizePath(raw: []const u8, buf: []u8) ![]const u8 {
    if (raw.len == 0 or raw[0] != '/') return error.NotARequestTarget;

    var len: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '/');
    _ = it.next(); // the empty component before the leading '/'
    var scratch: [wantfs.MAX_PATH_LEN]u8 = undefined;
    while (it.next()) |component| {
        if (component.len == 0) continue; // a trailing or doubled '/'
        const decoded = try decodeComponent(component, &scratch);
        if (std.mem.eql(u8, decoded, ".")) continue;
        if (std.mem.eql(u8, decoded, "..")) return error.Traversal;
        if (std.mem.findScalar(u8, decoded, 0) != null) return error.InvalidEscape;
        if (std.mem.findScalar(u8, decoded, '/') != null) return error.InvalidEscape;
        if (len != 0) {
            if (len >= buf.len) return error.PathTooLong;
            buf[len] = '/';
            len += 1;
        }
        if (len + decoded.len > buf.len) return error.PathTooLong;
        @memcpy(buf[len..][0..decoded.len], decoded);
        len += decoded.len;
    }
    return buf[0..len];
}

/// decodeComponent percent-decodes one path component into `buf`. A malformed
/// escape ("%", "%2", "%zz") is an error rather than a literal byte.
fn decodeComponent(component: []const u8, buf: []u8) ![]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < component.len) {
        const c = component[i];
        if (c == '%') {
            if (i + 2 >= component.len) return error.InvalidEscape;
            const hi = std.fmt.charToDigit(component[i + 1], 16) catch return error.InvalidEscape;
            const lo = std.fmt.charToDigit(component[i + 2], 16) catch return error.InvalidEscape;
            if (len >= buf.len) return error.PathTooLong;
            buf[len] = hi * 16 + lo;
            len += 1;
            i += 3;
        } else {
            if (len >= buf.len) return error.PathTooLong;
            buf[len] = c;
            len += 1;
            i += 1;
        }
    }
    return buf[0..len];
}

/// contentTypeFor guesses a file's content type from its extension, defaulting
/// to the generic binary type. The extension is lowercased first, so ".PNG"
/// matches ".png".
fn contentTypeFor(path: []const u8) []const u8 {
    const raw_ext = std.fs.path.extension(path);
    if (raw_ext.len < 2 or raw_ext.len > 16) return "application/octet-stream";
    var ext_buf: [16]u8 = undefined;
    for (raw_ext, 0..) |c, i| ext_buf[i] = std.ascii.toLower(c);
    const ext = ext_buf[0..raw_ext.len];

    const Mime = struct { ext: []const u8, type: []const u8 };
    const types = [_]Mime{
        .{ .ext = ".html", .type = "text/html; charset=utf-8" },
        .{ .ext = ".htm", .type = "text/html; charset=utf-8" },
        .{ .ext = ".css", .type = "text/css; charset=utf-8" },
        .{ .ext = ".js", .type = "text/javascript; charset=utf-8" },
        .{ .ext = ".mjs", .type = "text/javascript; charset=utf-8" },
        .{ .ext = ".json", .type = "application/json" },
        .{ .ext = ".txt", .type = "text/plain; charset=utf-8" },
        .{ .ext = ".md", .type = "text/markdown; charset=utf-8" },
        .{ .ext = ".xml", .type = "application/xml" },
        .{ .ext = ".svg", .type = "image/svg+xml" },
        .{ .ext = ".png", .type = "image/png" },
        .{ .ext = ".jpg", .type = "image/jpeg" },
        .{ .ext = ".jpeg", .type = "image/jpeg" },
        .{ .ext = ".gif", .type = "image/gif" },
        .{ .ext = ".webp", .type = "image/webp" },
        .{ .ext = ".ico", .type = "image/x-icon" },
        .{ .ext = ".pdf", .type = "application/pdf" },
        .{ .ext = ".wasm", .type = "application/wasm" },
        .{ .ext = ".zip", .type = "application/zip" },
        .{ .ext = ".gz", .type = "application/gzip" },
    };
    for (types) |mime| {
        if (std.mem.eql(u8, ext, mime.ext)) return mime.type;
    }
    return "application/octet-stream";
}

/// isPathChar is the URI path predicate for percentEncode: the RFC 3986
/// unreserved set plus '/', which the caller writes as a separator.
fn isPathChar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~', '/' => true,
        else => false,
    };
}

/// writeHtmlEscaped writes `text` with the HTML metacharacters escaped, so a
/// file name is shown, not parsed.
fn writeHtmlEscaped(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&#39;"),
        else => try w.writeByte(c),
    };
}

test "parseListenAddress parses literals and requires a port" {
    const v4 = try parseListenAddress("127.0.0.1:8080");
    try std.testing.expectEqual(std.Io.net.IpAddress.Family.ip4, std.meta.activeTag(v4));
    try std.testing.expectEqual(@as(u16, 8080), v4.getPort());

    const all = try parseListenAddress(":9000");
    try std.testing.expectEqual(@as(u16, 9000), all.getPort());
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &all.ip4.bytes);

    const v6 = try parseListenAddress("[::1]:8080");
    try std.testing.expectEqual(std.Io.net.IpAddress.Family.ip6, std.meta.activeTag(v6));
    try std.testing.expectEqual(@as(u16, 8080), v6.getPort());

    try std.testing.expectError(error.MissingPort, parseListenAddress("127.0.0.1"));
    try std.testing.expectError(error.MissingPort, parseListenAddress("[::1]"));
    try std.testing.expectError(error.InvalidAddress, parseListenAddress(""));
    try std.testing.expectError(error.InvalidAddress, parseListenAddress("localhost:80"));
    try std.testing.expectError(error.InvalidPort, parseListenAddress("127.0.0.1:99999"));
    try std.testing.expectError(error.InvalidPort, parseListenAddress(":"));
}

test "normalizePath decodes, collapses, and rejects traversal" {
    var buf: [wantfs.MAX_PATH_LEN]u8 = undefined;
    try std.testing.expectEqualStrings("", try normalizePath("/", &buf));
    try std.testing.expectEqualStrings("hello.txt", try normalizePath("/hello.txt", &buf));
    try std.testing.expectEqualStrings("a/b c", try normalizePath("/a/b%20c", &buf));
    try std.testing.expectEqualStrings("a/b", try normalizePath("/a//./b/", &buf));

    try std.testing.expectError(error.NotARequestTarget, normalizePath("no-slash", &buf));
    try std.testing.expectError(error.Traversal, normalizePath("/../etc/passwd", &buf));
    try std.testing.expectError(error.Traversal, normalizePath("/a/%2e%2e/b", &buf));
    try std.testing.expectError(error.InvalidEscape, normalizePath("/a%2Fb", &buf));
    try std.testing.expectError(error.InvalidEscape, normalizePath("/a%zzb", &buf));
    try std.testing.expectError(error.InvalidEscape, normalizePath("/a%2", &buf));
}

test "contentTypeFor maps common extensions" {
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", contentTypeFor("notes.txt"));
    try std.testing.expectEqualStrings("text/html; charset=utf-8", contentTypeFor("index.HTML"));
    try std.testing.expectEqualStrings("image/png", contentTypeFor("a/b/logo.png"));
    try std.testing.expectEqualStrings("application/octet-stream", contentTypeFor("want"));
    try std.testing.expectEqualStrings("application/octet-stream", contentTypeFor("a."));
}

/// TestReply is one response collected by testRequest.
const TestReply = struct {
    status: std.http.Status,
    location: ?[]u8,
    content_type: ?[]u8,
    body: []u8,

    fn deinit(self: *TestReply, alloc: std.mem.Allocator) void {
        if (self.location) |v| alloc.free(v);
        if (self.content_type) |v| alloc.free(v);
        alloc.free(self.body);
        self.* = undefined;
    }
};

/// testRequest performs one HTTP round trip against the test server on `port`.
/// A redirect is returned as-is (not followed), so tests can assert on it.
fn testRequest(alloc: std.mem.Allocator, client: *std.http.Client, port: u16, method: std.http.Method, target: []const u8) !TestReply {
    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}{s}", .{ port, target });
    const uri = try std.Uri.parse(url);
    var req = try client.request(method, uri, .{ .redirect_behavior = .unhandled });
    defer req.deinit();
    if (method.requestHasBody()) {
        try req.sendBodyComplete(@constCast(""));
    } else {
        try req.sendBodiless();
    }

    var redirect_buf: [8 * 1024]u8 = undefined;
    var res = try req.receiveHead(&redirect_buf);
    // Dupe the header strings before reader() invalidates the head buffer.
    const location = if (res.head.location) |v| try alloc.dupe(u8, v) else null;
    errdefer if (location) |v| alloc.free(v);
    const content_type = if (res.head.content_type) |v| try alloc.dupe(u8, v) else null;
    errdefer if (content_type) |v| alloc.free(v);

    var transfer_buf: [8 * 1024]u8 = undefined;
    const reader = res.reader(&transfer_buf);
    const body = reader.allocRemaining(alloc, .unlimited) catch |err| return res.bodyErr() orelse err;
    return .{
        .status = res.head.status,
        .location = location,
        .content_type = content_type,
        .body = body,
    };
}

test "serve-http serves files, listings, and errors" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var w = try wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "hello.txt", 0o100644, "hello http\n");
    try w.putFile(io, "sp ace.txt", 0o100644, "spaced\n");
    // Directories come from the files' paths; no explicit "sub/" entry.
    try w.putFile(io, "sub/deep/more.txt", 0o100644, "deep\n");
    try w.putFile(io, "sub/nested.txt", 0o100644, "nested\n");
    const seg = try (try w.flush(io)).clone(alloc);
    defer seg.deinit(alloc);

    var listener = try (try parseListenAddress("127.0.0.1:0")).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var fut = try io.concurrent(serveListener, .{ io, alloc, &listener, seg, store.ro() });
    defer _ = fut.cancel(io) catch {};

    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();

    // A file is served with its bytes and a content type from its extension.
    {
        var reply = try testRequest(alloc, &client, port, .GET, "/hello.txt");
        defer reply.deinit(alloc);
        try std.testing.expectEqual(.ok, reply.status);
        try std.testing.expectEqualStrings("hello http\n", reply.body);
        try std.testing.expectEqualStrings("text/plain; charset=utf-8", reply.content_type.?);
    }

    // A percent-encoded name decodes to the file it names.
    {
        var reply = try testRequest(alloc, &client, port, .GET, "/sp%20ace.txt");
        defer reply.deinit(alloc);
        try std.testing.expectEqual(.ok, reply.status);
        try std.testing.expectEqualStrings("spaced\n", reply.body);
    }

    // HEAD carries the file's headers with no body.
    {
        var reply = try testRequest(alloc, &client, port, .HEAD, "/hello.txt");
        defer reply.deinit(alloc);
        try std.testing.expectEqual(.ok, reply.status);
        try std.testing.expectEqualStrings("", reply.body);
    }

    // A directory without its trailing slash redirects to the slashed URL.
    {
        var reply = try testRequest(alloc, &client, port, .GET, "/sub");
        defer reply.deinit(alloc);
        try std.testing.expectEqual(.moved_permanently, reply.status);
        try std.testing.expectEqualStrings("/sub/", reply.location.?);
    }

    // The listing is HTML naming the immediate children and the parent.
    {
        var reply = try testRequest(alloc, &client, port, .GET, "/sub/");
        defer reply.deinit(alloc);
        try std.testing.expectEqual(.ok, reply.status);
        try std.testing.expect(std.mem.indexOf(u8, reply.body, "nested.txt") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply.body, "deep/") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply.body, "../") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply.body, "Index of /sub/") != null);
        // "more.txt" lives in "deep/", not directly under "sub/".
        try std.testing.expect(std.mem.indexOf(u8, reply.body, "more.txt") == null);
    }

    {
        var reply = try testRequest(alloc, &client, port, .GET, "/");
        defer reply.deinit(alloc);
        try std.testing.expectEqual(.ok, reply.status);
        try std.testing.expect(std.mem.indexOf(u8, reply.body, "hello.txt") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply.body, "sub/") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply.body, "Index of /") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply.body, "Index of //") == null);
    }

    // A nested file is readable; the path is not relative to any listing.
    {
        var reply = try testRequest(alloc, &client, port, .GET, "/sub/deep/more.txt");
        defer reply.deinit(alloc);
        try std.testing.expectEqual(.ok, reply.status);
        try std.testing.expectEqualStrings("deep\n", reply.body);
    }

    // Unknown paths are 404s; traversal never leaves the tree.
    {
        var reply = try testRequest(alloc, &client, port, .GET, "/nope.txt");
        defer reply.deinit(alloc);
        try std.testing.expectEqual(.not_found, reply.status);
    }
    {
        var reply = try testRequest(alloc, &client, port, .GET, "/sub/../hello.txt");
        defer reply.deinit(alloc);
        try std.testing.expectEqual(.bad_request, reply.status);
    }

    // Only GET and HEAD are served.
    {
        var reply = try testRequest(alloc, &client, port, .POST, "/hello.txt");
        defer reply.deinit(alloc);
        try std.testing.expectEqual(.method_not_allowed, reply.status);
    }
}
