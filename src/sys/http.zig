//! http.zig is the host-side HTTP client behind an mvm http port. A client is
//! one capability to speak HTTP to a set of allowed URL prefixes: every
//! request names the session's URL, which must start with one of the client's
//! prefixes, so a holder cannot reach a host the client was not created for.
//!
//! There is no host-side session type: a `want:http` Session is a plain spore
//! value bundling a client port with the URL `connect` was given, and every
//! request it makes travels through the client port. The client owns nothing
//! but a borrowed std.http.Client plus the prefix and header lists; the caller
//! that interns it as a capability keeps those alive for as long as the port
//! exists.
//!
//! A request body is either a String (already in the VM's store) or an
//! `wantfs.Segment` whose root file the host reads and streams, so uploading
//! an artifact never materializes its bytes in the VM. The response body is
//! always a String. These are plain Structs so the task marshaller annotates
//! them and the spore `want:http` package names the same shapes.

const std = @import("std");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const json = @import("json.zig");
const Ctx = @import("ctx.zig");

/// Method is the HTTP request method. It mirrors std.http.Method's common
/// verbs; the spore side declares it as a 3-bit Enum.
pub const Method = enum(u3) {
    GET = 0,
    POST = 1,
    PUT = 2,
    DELETE = 3,
    HEAD = 4,
};

/// Header is one request or reply header: a key and a value, both borrowed.
pub const Header = struct {
    key: []const u8,
    value: []const u8,
};

/// StringReq is the wire form of a String-body request: the session's URL
/// (which the client checks against its allowed prefixes), the method, the
/// path appended to the URL, the request headers, and the body bytes.
pub const StringReq = struct {
    url: []const u8,
    method: Method,
    path: []const u8,
    headers: []const Header,
    body: []const u8,
};

/// FSReq is the wire form of an FS-body request: like StringReq, but the body
/// is the root file of `fs`, read by the host when the request is sent.
pub const FSReq = struct {
    url: []const u8,
    method: Method,
    path: []const u8,
    headers: []const Header,
    fs: wantfs.Segment,
};

/// StringJSONReq is the wire form of a JSON request: a String body plus the
/// `out_type` descriptor the response JSON is decoded into.
pub const StringJSONReq = struct {
    url: []const u8,
    method: Method,
    path: []const u8,
    headers: []const Header,
    body: []const u8,
    out_type: myc.AnyType,
};

/// FSJSONReq is the wire form of an FS-body JSON request: like StringJSONReq,
/// but the body is the root file of `fs`, read by the host.
pub const FSJSONReq = struct {
    url: []const u8,
    method: Method,
    path: []const u8,
    headers: []const Header,
    fs: wantfs.Segment,
    out_type: myc.AnyType,
};

/// JsonResult is the doStringJSON/doFSJSON result: `ok` is a value of the
/// request's out_type (a posted AnyValue); `err` is an AnyValue explaining the
/// failure (a non-2xx body, a malformed JSON body, or a decode error).
pub const JsonResult = union(enum) {
    ok: myc.AnyValue,
    err: myc.AnyValue,
};

/// RespString is a response whose body is a String: the HTTP status, the
/// reply headers, and the body bytes. It is the payload of the port protocol's
/// RespString sum case. The slices are owned by the caller; free them with
/// `deinit` and the same allocator the request used (the job's allocator).
pub const RespString = struct {
    status: u16,
    headers: []const Header,
    body: []const u8,

    /// deinit frees every reply header's key and value, the header list, and
    /// the body.
    pub fn deinit(self: RespString, alloc: std.mem.Allocator) void {
        for (self.headers) |h| {
            alloc.free(h.key);
            alloc.free(h.value);
        }
        alloc.free(self.headers);
        alloc.free(self.body);
    }
};

/// max_redirect_buffer bounds the head buffer a redirect is parsed into.
const max_redirect_buffer = 8 * 1024;

/// Credential is one secret-backed header a client sends with every request:
/// `header: prefix ++ secrets[key]`. The spec names only the secrets-map key;
/// the caller of add_port resolves the value host-side, so the secret never
/// reaches the VM.
pub const Credential = struct {
    /// key is the secrets-map key (e.g. "GITHUB_TOKEN") whose value is sent.
    key: []const u8,
    /// header is the header name the value is sent under.
    header: []const u8,
    /// prefix is written before the value (e.g. "Bearer ").
    prefix: []const u8,
};

/// ClientSpec is the host-side form of the `want:http` ClientSpec a `--http`
/// client spec file evaluates to: the URL prefixes the client may reach, the
/// headers sent with every request, and the secret-backed credentials the
/// caller resolves into headers. It marshals to the same annotated Struct the
/// spore package declares, so the spec loader compiles a spec file directly
/// into one of these.
pub const ClientSpec = struct {
    /// allowed_prefixes are the URL prefixes a request's session URL must
    /// start with; the request is refused otherwise.
    allowed_prefixes: []const []const u8,
    /// headers are sent with every request, before the request's own headers.
    headers: []const Header = &.{},
    /// credentials name secrets resolved into headers when the client is
    /// built (see want.sink).
    credentials: []const Credential = &.{},
};

/// HTTPClient is a capability to make HTTP requests to a set of allowed URL
/// prefixes. `client`, `prefixes`, and `headers` are borrowed: the caller owns
/// them and keeps them alive (and unmoved) for as long as the client is
/// reachable from a port.
pub const HTTPClient = struct {
    client: *std.http.Client,
    prefixes: []const []const u8,
    headers: []const Header,

    /// allows reports whether `url` starts with one of the client's allowed
    /// prefixes. It is the whole access check: there is no other way to reach
    /// a host, so a URL outside every prefix is refused.
    pub fn allows(self: HTTPClient, url: []const u8) bool {
        for (self.prefixes) |prefix| {
            if (std.mem.startsWith(u8, url, prefix)) return true;
        }
        return false;
    }

    /// doStringString performs a String-body request. The returned slices are
    /// owned by the caller (free with RespString.deinit and the allocator the
    /// job passes in). `jc` supplies the allocator the response is allocated
    /// from.
    pub fn doStringString(self: *HTTPClient, jc: *Ctx, req: StringReq) !RespString {
        return self.send(jc, req.url, req.method, req.path, req.headers, req.body);
    }

    /// doFSString performs an FS-body request: the root file of `req.fs` is
    /// read from the job store and sent as the body. The response is a String,
    /// like doStringString.
    pub fn doFSString(self: *HTTPClient, jc: *Ctx, req: FSReq) !RespString {
        const alloc = jc.allocator;
        const data = try wantfs.readFileAlloc(jc.io, alloc, jc.store.ro(), req.fs, "");
        defer alloc.free(data);
        return self.send(jc, req.url, req.method, req.path, req.headers, data);
    }

    /// doStringJSON performs a String-body request and decodes a 2xx JSON
    /// response into `req.out_type`, returning the value as AnyValue. A
    /// non-2xx status, a malformed JSON body, or a decode failure returns the
    /// err case (an AnyValue; the non-2xx case carries the response body).
    pub fn doStringJSON(self: *HTTPClient, jc: *Ctx, req: StringJSONReq) !JsonResult {
        var resp = try self.send(jc, req.url, req.method, req.path, req.headers, req.body);
        defer resp.deinit(jc.allocator);
        return decodeJson(jc, resp, req.out_type);
    }

    /// doFSJSON performs an FS-body request and decodes a 2xx JSON response
    /// into `req.out_type`, like doStringJSON but reading the request body from
    /// `req.fs`'s root file.
    pub fn doFSJSON(self: *HTTPClient, jc: *Ctx, req: FSJSONReq) !JsonResult {
        const alloc = jc.allocator;
        const data = try wantfs.readFileAlloc(jc.io, alloc, jc.store.ro(), req.fs, "");
        defer alloc.free(data);
        var resp = try self.send(jc, req.url, req.method, req.path, req.headers, data);
        defer resp.deinit(alloc);
        return decodeJson(jc, resp, req.out_type);
    }

    /// send is the shared request path: it checks the session URL against the
    /// allowed prefixes, prepends it to the path, sends the body, and returns
    /// the response. `body` is borrowed only for the call.
    fn send(self: *HTTPClient, jc: *Ctx, base_url: []const u8, method: Method, path: []const u8, headers: []const Header, body: []const u8) !RespString {
        if (!self.allows(base_url)) return error.UrlNotAllowed;

        const alloc = jc.allocator;
        const url = try std.fmt.allocPrint(alloc, "{s}{s}", .{ base_url, path });
        defer alloc.free(url);
        const uri = try std.Uri.parse(url);

        // The client's default headers come first, then the request's own.
        const n_headers = self.headers.len + headers.len;
        var extra: []std.http.Header = &.{};
        if (n_headers != 0) {
            extra = try alloc.alloc(std.http.Header, n_headers);
            for (self.headers, 0..) |h, i| extra[i] = .{ .name = h.key, .value = h.value };
            for (headers, 0..) |h, i| extra[self.headers.len + i] = .{ .name = h.key, .value = h.value };
        }
        defer if (extra.len != 0) alloc.free(extra);

        // Request an identity body: the response reader below does not
        // decompress, so a negotiated content-coding would be unreadable.
        var request = try self.client.request(toStdMethod(method), uri, .{
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
            .extra_headers = extra,
        });
        defer request.deinit();

        if (body.len != 0 and !toStdMethod(method).requestHasBody()) return error.MethodDoesNotAllowBody;
        if (body.len == 0) {
            try request.sendBodiless();
        } else {
            request.transfer_encoding = .{ .content_length = body.len };
            var body_writer = try request.sendBodyUnflushed(&.{});
            try body_writer.writer.writeAll(body);
            try body_writer.end();
            try request.connection.?.flush();
        }

        var redirect_buf: [max_redirect_buffer]u8 = undefined;
        var response = try request.receiveHead(&redirect_buf);
        const status: u16 = @intCast(@backingInt(response.head.status));

        var out_headers = std.array_list.Managed(Header).init(alloc);
        errdefer {
            for (out_headers.items) |h| {
                alloc.free(h.key);
                alloc.free(h.value);
            }
            out_headers.deinit();
        }
        var it = response.head.iterateHeaders();
        while (it.next()) |h| {
            const key = try alloc.dupe(u8, h.name);
            errdefer alloc.free(key);
            const value = try alloc.dupe(u8, h.value);
            try out_headers.append(.{ .key = key, .value = value });
        }

        var sink = std.Io.Writer.Allocating.init(alloc);
        errdefer sink.deinit();
        const reader = response.reader(&.{});
        _ = reader.streamRemaining(&sink.writer) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => |e| return e,
        };
        const header_slice = try out_headers.toOwnedSlice();
        errdefer {
            for (header_slice) |h| {
                alloc.free(h.key);
                alloc.free(h.value);
            }
            alloc.free(header_slice);
        }
        const resp_body = try sink.toOwnedSlice();
        return .{ .status = status, .headers = header_slice, .body = resp_body };
    }
};

/// decodeJson turns a response into a JsonResult: a non-2xx status yields the
/// body as err; a 2xx body is parsed and decoded into `out_type` as ok.
fn decodeJson(jc: *Ctx, resp: RespString, out_type: myc.AnyType) !JsonResult {
    if (resp.status < 200 or resp.status >= 300) {
        return .{ .err = try postString(jc, resp.body) };
    }
    var parsed = std.json.parseFromSlice(std.json.Value, jc.allocator, resp.body, .{}) catch {
        return .{ .err = try postString(jc, "malformed JSON response") };
    };
    defer parsed.deinit();
    // The decoder's scratch is per-request.
    var arena = std.heap.ArenaAllocator.init(jc.allocator);
    defer arena.deinit();
    const value = json.toAnyValue(jc.io, arena.allocator(), jc.store.ro(), jc.store.wo(), out_type, parsed.value) catch |err| {
        return .{ .err = try postString(jc, @errorName(err)) };
    };
    return .{ .ok = value };
}

/// postString posts `s` as a String AnyValue (a List of bytes), so it can be
/// returned in void-of-type data such as the doStringJSON err case.
fn postString(jc: *Ctx, s: []const u8) !myc.AnyValue {
    const list = try myc.List(u8).init(jc.io, jc.store.wo(), s);
    return try myc.AnyValue.init(myc.String, jc.io, jc.store.wo(), list);
}

/// toStdMethod maps the client's enum onto std.http.Method.
fn toStdMethod(method: Method) std.http.Method {
    return switch (method) {
        .GET => .GET,
        .POST => .POST,
        .PUT => .PUT,
        .DELETE => .DELETE,
        .HEAD => .HEAD,
    };
}
