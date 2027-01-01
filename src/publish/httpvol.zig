const std = @import("std");
const stores = @import("stores");

/// Server serves a root cell and a content-addressed store over HTTP.
pub const Server = struct {
    /// s is the store blobs are read from.
    s: stores.RO,
    /// cell is the root cell's bytes, served at "/".
    cell: []const u8,

    pub fn init(s: stores.RO, cell: []const u8) Server {
        return .{ .s = s, .cell = cell };
    }

    /// serve binds `address` and serves the volume until the io is cancelled.
    pub fn serve(self: Server, io: std.Io, alloc: std.mem.Allocator, address: std.Io.net.IpAddress) !void {
        var listener = try address.listen(io, .{ .reuse_address = true });
        defer listener.deinit(io);
        return self.serveListener(io, alloc, &listener);
    }

    /// serveListener accepts and serves connections one at a time. Each
    /// response closes its connection, so a cancellation lands in accept.
    pub fn serveListener(self: Server, io: std.Io, alloc: std.mem.Allocator, listener: *std.Io.net.Server) !void {
        while (true) {
            const stream = try listener.accept(io);
            self.handleConnection(io, alloc, stream);
        }
    }

    /// handleConnection serves exactly one request on `stream` and closes it.
    /// Errors are swallowed: the connection is closing anyway and a client
    /// hanging up mid-response is routine.
    fn handleConnection(self: Server, io: std.Io, alloc: std.mem.Allocator, stream: std.Io.net.Stream) void {
        defer stream.close(io);
        var recv_buf: [16 * 1024]u8 = undefined;
        var send_buf: [16 * 1024]u8 = undefined;
        var reader = stream.reader(io, &recv_buf);
        var writer = stream.writer(io, &send_buf);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = server.receiveHead() catch return;
        self.handleHTTP(io, alloc, &request) catch {};
    }

    /// handleHTTP serves one request: "/" is the root cell and "/b/<cid>" is a
    /// blob read from the store. Only GET and HEAD are served.
    pub fn handleHTTP(self: Server, io: std.Io, alloc: std.mem.Allocator, request: *std.http.Server.Request) !void {
        if (request.head.method != .GET and request.head.method != .HEAD) {
            const headers = [_]std.http.Header{.{ .name = "allow", .value = "GET, HEAD" }};
            return request.respond("405 method not allowed\n", .{
                .status = .method_not_allowed,
                .keep_alive = false,
                .extra_headers = &headers,
            });
        }

        // The target is origin-form: path plus optional query, which is
        // ignored.
        const target = request.head.target;
        const raw = target[0 .. std.mem.findScalar(u8, target, '?') orelse target.len];

        if (std.mem.eql(u8, raw, "/0")) {
            return respondBytes(request, self.cell);
        }
        if (std.mem.startsWith(u8, raw, "/b/")) {
            const cid = stores.cidFromHex(raw["/b/".len..]) catch return respondText(request, .bad_request, "400 bad request\n");
            return self.respondBlob(io, alloc, request, cid);
        }
        return respondText(request, .not_found, "404 not found\n");
    }

    /// respondBlob reads one blob from the store and writes it. A blob is at
    /// most MAX_BLOB_SIZE, so one bounded buffer serves every request.
    fn respondBlob(self: Server, io: std.Io, alloc: std.mem.Allocator, request: *std.http.Server.Request, cid: stores.CID) !void {
        const buf = try alloc.alloc(u8, stores.MAX_BLOB_SIZE);
        defer alloc.free(buf);
        const n = self.s.get(io, cid, buf) catch |err| switch (err) {
            error.BlobNotFound => return respondText(request, .not_found, "404 not found\n"),
            else => return respondText(request, .internal_server_error, "500 internal server error\n"),
        };
        return respondBytes(request, buf[0..@as(usize, n)]);
    }
};

/// A Volume client is a cell that can change, read with `loadAlloc`, and a
/// content-addressed store, read with `get` (and exposed as a `stores.RO` by
/// `ro`).
pub const Client = struct {
    hc: *std.http.Client,
    url: []const u8,

    pub fn init(hc: *std.http.Client, url: []const u8) Client {
        return .{ .hc = hc, .url = url };
    }

    /// loadAlloc loads the root cell at "<url>/0", owned by `a`.
    pub fn loadAlloc(self: *Client, _: std.Io, a: std.mem.Allocator) ![]u8 {
        var url_buf: [512]u8 = undefined;
        const uri = try std.Uri.parse(try self.cellUrl(&url_buf));
        var req = try self.hc.request(.GET, uri, .{});
        defer req.deinit();
        try req.sendBodiless();

        var redirect_buf: [8 * 1024]u8 = undefined;
        var res = try req.receiveHead(&redirect_buf);
        if (res.head.status != .ok) return error.HttpStatus;

        var transfer_buf: [16 * 1024]u8 = undefined;
        const reader = res.reader(&transfer_buf);
        return reader.allocRemaining(a, .unlimited) catch |err| switch (err) {
            error.ReadFailed => return res.bodyErr() orelse error.ReadFailed,
            else => |e| return e,
        };
    }

    /// get retrieves the blob addressed by `cid` into `buf`, returning its
    /// length. A blob larger than `buf` is error.ShortBuffer; an absent blob
    /// is error.BlobNotFound, matching the stores.RO contract.
    pub fn get(self: *Client, _: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        var url_buf: [512]u8 = undefined;
        const uri = try std.Uri.parse(try self.blobUrl(cid, &url_buf));
        var req = try self.hc.request(.GET, uri, .{});
        defer req.deinit();
        try req.sendBodiless();

        var redirect_buf: [8 * 1024]u8 = undefined;
        var res = try req.receiveHead(&redirect_buf);
        switch (res.head.status) {
            .ok => {},
            .not_found => return error.BlobNotFound,
            else => return error.HttpStatus,
        }

        var transfer_buf: [16 * 1024]u8 = undefined;
        const reader = res.reader(&transfer_buf);
        const body = reader.allocRemaining(self.hc.allocator, .limited(buf.len)) catch |err| switch (err) {
            error.StreamTooLong => return error.ShortBuffer,
            error.ReadFailed => return res.bodyErr() orelse error.ReadFailed,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer self.hc.allocator.free(body);
        @memcpy(buf[0..body.len], body);
        return @intCast(body.len);
    }

    /// exists fills `dst` so dst.isSet(i) is true iff cids[i] names a blob the
    /// server has. `dst` must have at least cids.len bits.
    pub fn exists(self: *Client, io: std.Io, cids: []const stores.CID, dst: *stores.BitSet) anyerror!void {
        for (cids, 0..) |cid, i| {
            dst.setValue(i, try self.has(io, cid));
        }
    }

    /// has issues a HEAD for one blob and reports whether the server answered
    /// OK.
    fn has(self: *Client, _: std.Io, cid: stores.CID) anyerror!bool {
        var url_buf: [512]u8 = undefined;
        const uri = try std.Uri.parse(try self.blobUrl(cid, &url_buf));
        var req = try self.hc.request(.HEAD, uri, .{});
        defer req.deinit();
        try req.sendBodiless();

        var redirect_buf: [8 * 1024]u8 = undefined;
        const res = try req.receiveHead(&redirect_buf);
        return res.head.status == .ok;
    }

    /// ro returns an RO view of the remote store, so myc sync can pull blobs
    /// on demand. `self` must outlive the returned view.
    pub fn ro(self: *Client) stores.RO {
        return .{
            .ptr = self,
            .getFn = roGet,
            .hashFn = stores.hash,
            .existsFn = roExists,
        };
    }

    /// cellUrl renders "<url>/0" into caller-owned scratch. The returned slice
    /// borrows `buf`, so it is only valid until `buf` is reused.
    fn cellUrl(self: *Client, buf: []u8) ![]const u8 {
        // A trailing slash on the base URL would otherwise double up.
        const base = std.mem.trimEnd(u8, self.url, "/");
        return std.fmt.bufPrint(buf, "{s}/0", .{base});
    }

    /// blobUrl renders "<url>/b/<hex-cid>" into caller-owned scratch. The
    /// returned slice borrows `buf`, so it is only valid until `buf` is reused.
    fn blobUrl(self: *Client, cid: stores.CID, buf: []u8) ![]const u8 {
        var hex: [64]u8 = undefined;
        _ = stores.cidToHex(cid, &hex);

        // A trailing slash on the base URL would otherwise yield "//b/".
        const base = std.mem.trimEnd(u8, self.url, "/");
        return std.fmt.bufPrint(buf, "{s}/b/{s}", .{ base, hex });
    }
};

fn roGet(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
    const self: *Client = @ptrCast(@alignCast(ptr));
    return self.get(io, cid, buf);
}

fn roExists(ptr: *anyopaque, io: std.Io, cids: []const stores.CID, dst: *stores.BitSet) anyerror!void {
    const self: *Client = @ptrCast(@alignCast(ptr));
    return self.exists(io, cids, dst);
}

fn respondText(request: *std.http.Server.Request, status: std.http.Status, body: []const u8) !void {
    try request.respond(body, .{ .status = status, .keep_alive = false });
}

fn respondBytes(request: *std.http.Server.Request, bytes: []const u8) !void {
    const headers = [_]std.http.Header{.{ .name = "content-type", .value = "application/octet-stream" }};
    try request.respond(bytes, .{ .keep_alive = false, .extra_headers = &headers });
}
