//! http.zig is the usermode VM executor's HTTP device: it serves a dnu
//! `http.Server` over a region of shared guest RAM, backed by the
//! `sys.http.HTTPClient` capability the mount's port resolves to.
//!
//! The device protocol lives in `stdlib/os/dnu/svc/http.zig`, which both the host
//! and the guest compile: the host owns the `Server` end and the guest owns the
//! `Client` end. This file is only the adapter that turns a decoded request into
//! a `sys.http` call and keeps the response alive long enough for the server to
//! serialize it.
//!
//! Credentials never cross into the guest: `sys.http.HTTPClient` was built with
//! its secret-backed headers already resolved (see `exec/want/want.zig`), and
//! every request is checked against the client's allowed URL prefixes.

const std = @import("std");
const sys = @import("sys");
const svc = @import("dnu/svc");
const http = svc.http;

/// HttpService adapts a dnu HTTP request to a `sys.http.HTTPClient` call. It
/// owns the previous response until the next request (the server serializes
/// the response immediately after `do` returns), so its slices stay valid.
pub const HttpService = struct {
    jc: *sys.Ctx,
    client: *sys.http.HTTPClient,
    /// last is the response currently backing `resp`'s slices.
    last: ?sys.http.RespString = null,
    /// req_headers is scratch for the decoded request's headers.
    req_headers: [http.max_headers]sys.http.Header = undefined,
    /// resp_headers is the converted reply headers in the device's wire shape,
    /// which outlive the `sys.http.RespString`'s own header slice.
    resp_headers: [http.max_headers]http.Header = undefined,

    /// init binds the job context and the granted client.
    pub fn init(jc: *sys.Ctx, client: *sys.http.HTTPClient) HttpService {
        return .{ .jc = jc, .client = client };
    }

    /// deinit frees the response still held from the last request.
    pub fn deinit(self: *HttpService) void {
        if (self.last) |*r| r.deinit(self.jc.allocator);
        self.* = undefined;
    }

    /// service erases this adapter for the device server.
    pub fn service(self: *HttpService) http.Service {
        return http.Service.init(self, &vtable);
    }

    const vtable = http.Service.VTable{ .do = doFn };

    fn doFn(ctx: ?*anyopaque, io: std.Io, req: http.HostRequest, resp: *http.HostResponse) http.WireError {
        _ = io;
        const self: *HttpService = @ptrCast(@alignCast(ctx.?));
        const alloc = self.jc.allocator;

        // Drop the previous response: the server has already copied it.
        if (self.last) |*prev| prev.deinit(alloc);
        self.last = null;

        if (req.headers.len > self.req_headers.len) return .BadRequest;
        for (req.headers, 0..) |h, i| {
            self.req_headers[i] = .{ .key = h.key, .value = h.value };
        }

        var r = self.client.doStringString(self.jc, .{
            .url = req.url,
            .method = toStdMethod(req.method),
            .path = req.path,
            .headers = self.req_headers[0..req.headers.len],
            .body = req.body,
        }) catch return .Failed;

        if (r.headers.len > self.resp_headers.len) {
            r.deinit(alloc);
            return .TooLarge;
        }
        for (r.headers, 0..) |h, i| {
            self.resp_headers[i] = .{ .key = h.key, .value = h.value };
        }
        self.last = r;
        resp.* = .{
            .status = r.status,
            .headers = self.resp_headers[0..r.headers.len],
            .body = r.body,
        };
        return .OK;
    }
};

/// toStdMethod maps the device method onto `sys.http.Method`.
fn toStdMethod(method: http.Method) sys.http.Method {
    return switch (method) {
        .GET => .GET,
        .POST => .POST,
        .PUT => .PUT,
        .DELETE => .DELETE,
        .HEAD => .HEAD,
    };
}

/// serveHttp drains one HTTP mount until the group is cancelled.
pub fn serveHttp(io: std.Io, server: *http.Server) std.Io.Cancelable!void {
    return server.serve(io);
}

test "the http device serves a request through a sys.http client" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    const mock = @import("../io/http_mock.zig");
    const exec_root = @import("../root.zig");
    const myccanon = @import("myccanon");
    const zigcelium = @import("zigcelium");

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var server = try mock.MockServer.init(alloc, io, "127.0.0.1", "pong");
    defer server.deinit();
    try server.start();

    var std_http = std.http.Client{ .allocator = alloc, .io = io };
    defer std_http.deinit();
    var client = sys.http.HTTPClient{ .client = &std_http, .prefixes = &.{server.base_host}, .headers = &.{} };

    // A parent job supplies the Ctx the adapter allocates through.
    const parent_task = sys.Task{
        .op_name = try myccanon.SmallString.init("mvm.identity"),
        .input = try zigcelium.makeAnyValue(u8, io, system.store.rw().wo(), @as(u8, 0)),
    };
    var jc = (try system.spawn(system.store.rw().ro(), parent_task))[1].ctx();

    var service = HttpService.init(&jc, &client);
    defer service.deinit();

    const region = try alloc.alignedAlloc(u8, .fromByteUnits(4096), http.Layout.total);
    defer alloc.free(region);
    @memset(region, 0);

    var dev_server = try http.Server.initInRam(alloc, service.service(), region);
    defer dev_server.deinit();

    // Zig defaults async_limit to cpu_count - 1, which is zero on a
    // single-CPU host: io.async would never run and the test would deadlock.
    var threaded = std.Io.Threaded.init(alloc, .{ .async_limit = .unlimited });
    defer threaded.deinit();
    const thread_io = threaded.io();
    var future = thread_io.async(http.Server.serve, .{ &dev_server, thread_io });
    defer future.cancel(thread_io) catch {};

    var dev_client = try http.Client.init(region);
    const resp = try dev_client.do(thread_io, .{
        .method = .GET,
        .url = server.base_host,
        .path = "/hello",
    });
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("pong", resp.body);
}
