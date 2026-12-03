//! http is a minimal HTTP/1.0 client built on the socket service. A session
//! owns one socket handle: `do` formats the request, sends it over the socket,
//! and reads the response until the peer closes.

const std = @import("std");
const socket = @import("socket.zig");

/// Method is the numeric HTTP method.
pub const Method = enum(u8) {
    get = 0,
    post = 1,
    put = 2,
    delete = 3,
    head = 4,
};

/// Request is an HTTP request: a method, a path, and an optional body, all
/// borrowed from the caller.
pub const Request = struct {
    method: u8,
    path: []const u8,
    body: []const u8 = "",
};

/// Response is an HTTP response: a status and a body. `body` points into the
/// buffer handed to `Session.do`, which owns the bytes.
pub const Response = struct {
    status: u16,
    body: []const u8,
};

/// max_request is the largest formatted request (line + headers + body).
pub const max_request = 4096;

/// Session speaks HTTP/1.0 over a single socket handle. It owns the socket
/// client, so a session is self-contained once it is connected.
pub const Session = struct {
    /// trusted is the allocator for the request scratch buffer.
    trusted: std.mem.Allocator,
    socket: socket.Client,
    handle: socket.Handle,

    /// init wraps a connected socket client and the handle of its connection.
    pub fn init(trusted: std.mem.Allocator, client: socket.Client, h: socket.Handle) Session {
        return .{
            .trusted = trusted,
            .socket = client,
            .handle = h,
        };
    }

    /// deinit releases the socket client's transport.
    pub fn deinit(self: *Session, io: std.Io) void {
        self.socket.deinit(io);
    }

    /// close closes the session's connection.
    pub fn close(self: *Session, io: std.Io) !void {
        try self.socket.close(io, self.handle);
    }

    /// do sends `req` and returns the parsed response. The response bytes are
    /// read into `resp_buf` until the peer closes, and the returned `Response`
    /// points into it; `resp_buf` must outlive the response. The session speaks
    /// HTTP/1.0, so close ends the body.
    pub fn do(self: *Session, io: std.Io, req: Request, resp_buf: []u8) !Response {
        const a = self.trusted;
        const reqbuf = try a.alloc(u8, max_request);
        defer a.free(reqbuf);
        const req_bytes = try format(reqbuf, req);
        _ = try self.socket.send(io, self.handle, req_bytes);

        var total: usize = 0;
        while (total < resp_buf.len) {
            const n = try self.socket.recv(io, self.handle, resp_buf[total..]);
            if (n == 0) break;
            total += n;
        }
        return parse(resp_buf[0..total]);
    }
};

/// methodText is the wire name of a method byte.
fn methodText(method: u8) ![]const u8 {
    return switch (method) {
        @backingInt(Method.get) => "GET",
        @backingInt(Method.post) => "POST",
        @backingInt(Method.put) => "PUT",
        @backingInt(Method.delete) => "DELETE",
        @backingInt(Method.head) => "HEAD",
        else => error.BadMethod,
    };
}

/// format writes the HTTP/1.0 request for `req` into `buf`.
pub fn format(buf: []u8, req: Request) ![]const u8 {
    const method = try methodText(req.method);
    if (req.body.len == 0) {
        return std.fmt.bufPrint(buf, "{s} {s} HTTP/1.0\r\n\r\n", .{ method, req.path });
    }
    return std.fmt.bufPrint(buf, "{s} {s} HTTP/1.0\r\nContent-Length: {d}\r\n\r\n{s}", .{
        method, req.path, req.body.len, req.body,
    });
}

/// parse reads the status line and body of an HTTP/1.0 response. The body is
/// everything after the header terminator and points into `bytes`.
pub fn parse(bytes: []const u8) !Response {
    const line_end = std.mem.indexOf(u8, bytes, "\r\n") orelse return error.BadResponse;
    var fields = std.mem.tokenizeScalar(u8, bytes[0..line_end], ' ');
    _ = fields.next() orelse return error.BadResponse; // HTTP/1.x
    const code = fields.next() orelse return error.BadResponse;
    const status = std.fmt.parseInt(u16, code, 10) catch return error.BadResponse;

    const sep = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return error.BadResponse;
    return .{ .status = status, .body = bytes[sep + 4 ..] };
}
