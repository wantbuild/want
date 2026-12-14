//! Host-side tests for the service layer. The pipe blocks through the `Io`
//! passed in, so the test seeds the request lane and then serves it with
//! `std.Io.failing` (no wait is needed once data is present).

const std = @import("std");
const dev = @import("dnu/dev");
const http = @import("http.zig");
const mem = @import("mem.zig");
const compute = @import("compute.zig");
const Space = @import("dnu/mach").Space;
const svc = @import("root.zig");
const cap = @import("cap.zig");
const mach = @import("dnu/mach");
const health = @import("health.zig");
const socket = @import("socket.zig");
const blobcache = @import("blobcache.zig");
const random = @import("random.zig");
const testing = std.testing;

/// TestSpace is a capability handler over a raw `Space`: enough to test
/// mint_space/mount/unmount and a trivial `create` without an environment.
/// waitForStub stubs the blocking capability operation: the tests report an
/// immediate halt, so nothing blocks on it.
fn waitForStub(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity) cap.Error!?u64 {
    _ = ctx;
    _ = caller_id;
    _ = target;
    return 0;
}

/// irqBindStub stubs the kernel's interrupt routing in the service-layer tests;
/// they never bind an IRQ.
fn irqBindStub(ctx: ?*anyopaque, caller_id: cap.Identity, irq: u32, word: u64) cap.Error!void {
    _ = ctx;
    _ = caller_id;
    _ = irq;
    _ = word;
}

/// blockToken seals a one-page memory capability for `iden`, the shape the
/// capability service requires a `create` to carry.
fn blockToken(secret: *[32]u8, iden: cap.Identity, prefix: cap.MemPrefix) cap.Cap.Token {
    const c: cap.Cap = .{ .target = .{ .shared = .{
        .prefix = prefix,
        .read = true,
        .write = true,
        .execute = false,
    } }, .tag = .mem };
    return c.encrypt(&cap.deriveKey(secret, iden));
}

const TestSpace = struct {
    space: *Space,
    next: cap.Identity = 1,
    /// state is the last hart state `setState` installed.
    state: mach.Thread = .{},
    /// scheduled is the last identity `sched` put somewhere.
    scheduled: bool = false,
    scheduled_id: cap.Identity = 0,
    scheduled_slice: cap.ComputeSlice = .{},
    /// notified is the last address `notify` woke, and notified_waiter the
    /// count it was asked for.
    notified: u64 = 0,
    notified_waiter: u32 = 0,
    /// destroyed is whether `destroy` was asked for.
    destroyed: bool = false,
    /// frame_refcount is the value `space_refcount` reports.
    frame_refcount: u32 = 1,
    /// block is the last control block `create` was handed.
    block: cap.MemPrefix = .{ .start = 0, .log_size = Space.PAGE_LOG_BYTES },
    /// ecall_config is the last config `create` was handed, or null when the
    /// request asked to inherit.
    ecall_config: ?cap.ECallConfig = null,
    /// host_map, when set, makes `mount` alias this memfd into the host process
    /// at the requested address instead of mapping into the emulated `space`.
    /// It is how a host test drives a usermode-style server, which reaches its
    /// mounts through ordinary pointers rather than through a `Space`.
    host_map: ?std.posix.fd_t = null,

    const vtable: cap.Service(mach.Thread).VTable = .{
        .mint_space = mint_space,
        .mount = mount,
        .unmount = unmount,
        .create = create,
        .getState = getState,
        .waitFor = waitForStub,
        .setState = setState,
        .destroy = destroy,
        .space_refcount = space_refcount,
        .resolve = resolveStub,
        .schedSet = schedSet,
        .schedGet = schedGet,
        .schedUnset = schedUnset,
        .notify = notify,
        .currentSlice = currentSlice,
        .irq_bind = irqBindStub,
    };

    fn handler(self: *TestSpace) cap.Service(mach.Thread) {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn mint_space(ctx: ?*anyopaque, caller_id: cap.Identity, addr: u64, len: u64) cap.Error!cap.MemPrefix {
        _ = caller_id;
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        return cap.span(self.space, addr, len);
    }
    fn resolveStub(ctx: ?*anyopaque, _: cap.Identity, addr: u64) cap.Error!u64 {
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        return self.space.resolve(addr) catch |err| cap.initSpace(err);
    }
    fn mount(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, prefix: cap.MemPrefix, dst: cap.MemPrefix, len: u64) cap.Error!u64 {
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        if (target != caller_id) return error.NotMapped;
        if (self.host_map) |fd| {
            const bytes = prefix.bytes();
            _ = std.posix.mmap(
                @ptrFromInt(dst.start),
                @intCast(bytes),
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .SHARED, .FIXED = true },
                fd,
                0,
            ) catch return error.NotMapped;
            return bytes;
        }
        const n = @min(len, prefix.bytes());
        self.space.mount(dst.start, @as(u64, prefix.start), n) catch |err| return cap.initSpace(err);
        return n;
    }
    fn unmount(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, dst: cap.MemPrefix) cap.Error!void {
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        if (target != caller_id) return error.NotMounted;
        if (self.host_map != null) {
            const p: [*]align(std.heap.page_size_min) const u8 = @ptrFromInt(dst.start);
            std.posix.munmap(p[0..@intCast(dst.bytes())]);
            return;
        }
        self.space.unmount(dst.start, dst.bytes()) catch |err| return cap.initSpace(err);
    }
    fn create(ctx: ?*anyopaque, caller_id: cap.Identity, control_block: cap.MemPrefix, config: ?cap.ECallConfig) cap.Error!cap.Identity {
        _ = caller_id;
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        self.block = control_block;
        self.ecall_config = config;
        const next_id = self.next;
        self.next +%= 1;
        return next_id;
    }
    fn getState(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity) cap.Error!mach.Thread {
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        if (target != caller_id) return error.NotMapped;
        return self.state;
    }
    fn setState(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, state: mach.Thread) cap.Error!void {
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        if (target != caller_id) return error.NotMapped;
        self.state = state;
    }
    fn destroy(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity) cap.Error!cap.MemPrefix {
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        if (target != caller_id) return error.NotMapped;
        self.scheduled = false;
        self.space.unmapAll();
        self.destroyed = true;
        return self.block;
    }
    fn space_refcount(ctx: ?*anyopaque, caller_id: cap.Identity, frame: cap.MemPrefix) cap.Error!u32 {
        _ = caller_id;
        _ = frame;
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        return self.frame_refcount;
    }
    fn schedSet(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, slice: cap.ComputeSlice) cap.Error!void {
        _ = caller_id;
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        self.scheduled = true;
        self.scheduled_id = target;
        self.scheduled_slice = slice;
    }
    fn schedGet(ctx: ?*anyopaque, caller_id: cap.Identity, slice: cap.ComputeSlice) cap.Error!?cap.Identity {
        _ = caller_id;
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        if (!self.scheduled) return null;
        if (@as(u96, @bitCast(self.scheduled_slice)) != @as(u96, @bitCast(slice))) return null;
        return self.scheduled_id;
    }
    fn schedUnset(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, slice: cap.ComputeSlice) cap.Error!void {
        _ = caller_id;
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        if (!self.scheduled or self.scheduled_id != target or
            @as(u96, @bitCast(self.scheduled_slice)) != @as(u96, @bitCast(slice)))
            return error.NotScheduled;
        self.scheduled = false;
    }
    fn currentSlice(ctx: ?*anyopaque, caller_id: cap.Identity) cap.Error!cap.ComputeSlice {
        _ = caller_id;
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        if (!self.scheduled) return error.NotScheduled;
        return self.scheduled_slice;
    }
    fn notify(ctx: ?*anyopaque, caller_id: cap.Identity, addr: u64, num_waiter: u32) cap.Error!void {
        _ = caller_id;
        const self: *TestSpace = @ptrCast(@alignCast(ctx.?));
        self.notified = addr;
        self.notified_waiter = num_waiter;
    }
};

/// TestCompute is a compute handler with a trivial schedule: it hands out a
/// whole core per request, counting cores as it goes, and mints the
/// capabilities with a fixed key.
const TestCompute = struct {
    key: [cap.Cap.key_length]u8 = @splat(9),
    next_core: u32 = 0,
    freed: u32 = 0,

    const vtable: compute.Service.VTable = .{ .alloc = alloc, .free = free };

    fn handler(self: *TestCompute) compute.Service {
        return .{ .userdata = self, .vtable = &vtable };
    }

    fn alloc(ctx: ?*anyopaque, io: std.Io, amount: u32) compute.Error!cap.Cap.Token {
        const self: *TestCompute = @ptrCast(@alignCast(ctx.?));
        _ = io;
        _ = amount;
        const slice = cap.ComputeSlice.all(self.next_core);
        self.next_core += 1;
        const c: cap.Cap = .{ .target = .{ .time = .{ .slice = slice, .read = true, .write = true } }, .tag = .time };
        return c.encrypt(&self.key);
    }

    fn free(ctx: ?*anyopaque, io: std.Io, tok: cap.Cap.Token) compute.Error!void {
        _ = io;
        const self: *TestCompute = @ptrCast(@alignCast(ctx.?));
        const c = cap.Cap.decrypt(&self.key, tok) catch return error.FreeFailed;
        if (c.tag != .time) return error.FreeFailed;
        self.freed += 1;
    }
};

/// q_send posts one request on a service pipe.
fn q_send(io: std.Io, queue_mem: []const u8, req_id: u64, body: socket.ReqBody) !void {
    const q = try dev.Pipe.init(queue_mem, &socket.proto.client_lanes);
    const request = socket.Request{ .req_id = req_id, .body = body };
    try q.lane(0).produce(io, std.mem.asBytes(&request));
}

/// q_recv takes one response off a service pipe.
fn q_recv(io: std.Io, queue_mem: []const u8, resp: *socket.Response) !void {
    const q = try dev.Pipe.init(queue_mem, &socket.proto.server_lanes);
    _ = try q.lane(1).consume(io, std.mem.asBytes(resp));
}
const time = @import("time.zig");

/// Echo is the test HTTP service: it reflects the request as the response, so
/// a test can see exactly what the server decoded. The returned slices point
/// into the request buffer, which stays valid until the server serializes the
/// reply.
const Echo = struct {
    const vtable = http.Service.VTable{ .do = doFn };
    fn doFn(ctx: ?*anyopaque, io: std.Io, req: http.HostRequest, resp: *http.HostResponse) http.WireError {
        _ = ctx;
        _ = io;
        resp.* = .{ .status = 201, .headers = req.headers, .body = req.body };
        return .OK;
    }
};

test "http header codec round-trips" {
    const hs = [_]http.Header{
        .{ .key = "Accept", .value = "application/json" },
        .{ .key = "X-Test", .value = "1" },
    };
    var buf: [128]u8 = undefined;
    const n = http.encodeHeaders(&buf, &hs);
    try testing.expectEqual(http.serializedHeadersLen(&hs), n);
    var out: [http.max_headers]http.Header = undefined;
    const got = try http.decodeHeaders(buf[0..n], &out);
    try testing.expectEqual(@as(usize, 2), got);
    try testing.expectEqualStrings("Accept", out[0].key);
    try testing.expectEqualStrings("application/json", out[0].value);
    try testing.expectEqualStrings("X-Test", out[1].key);
    try testing.expectEqualStrings("1", out[1].value);
}

test "http device round-trips a request and response" {
    const a = testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const region = try a.alignedAlloc(u8, .fromByteUnits(4096), http.Layout.total);
    defer a.free(region);
    @memset(region, 0);

    var server = try http.Server.initInRam(http.Service.init(null, &Echo.vtable), region);
    var future = io.async(http.Server.serve, .{ &server, io });
    defer future.cancel(io) catch {};

    var client = try http.Client.init(region);
    const req_headers = [_]http.Header{
        .{ .key = "Accept", .value = "application/json" },
        .{ .key = "X-Test", .value = "1" },
    };
    const resp = try client.do(io, .{
        .method = .POST,
        .url = "https://api.example.com",
        .path = "/v1/things",
        .headers = &req_headers,
        .body = "{\"a\":1}",
    });
    try testing.expectEqual(@as(u16, 201), resp.status);
    try testing.expectEqualStrings("{\"a\":1}", resp.body);
    try testing.expectEqual(@as(usize, 2), resp.headers.len);
    try testing.expectEqualStrings("Accept", resp.headers[0].key);
    try testing.expectEqualStrings("application/json", resp.headers[0].value);
    try testing.expectEqualStrings("X-Test", resp.headers[1].key);
}

test "http device rejects a request larger than its buffer" {
    const a = testing.allocator;
    const region = try a.alignedAlloc(u8, .fromByteUnits(4096), http.Layout.total);
    defer a.free(region);
    @memset(region, 0);
    var client = try http.Client.init(region);
    const io = std.Io.Threaded.global_single_threaded.io();
    const big = try a.alloc(u8, http.Layout.req_len + 1);
    defer a.free(big);
    @memset(big, 'x');
    try testing.expectError(error.TooLarge, client.do(io, .{ .url = "https://x/", .body = big }));
}

test "Client and Server expose the pipe config" {
    const asker = svc.AskProtocol(u64, u64, false);

    // Both ends size the same queue memory; only the lane directions mirror.
    try std.testing.expectEqual(asker.Client.pipe_config.size(), asker.Server.pipe_config.size());
    try std.testing.expectEqual(@as(usize, asker.pipe_size), asker.Client.pipe_config.size());
    for (asker.Client.pipe_config.lanes, asker.Server.pipe_config.lanes) |c, s| {
        try std.testing.expectEqual(c.size(), s.size());
        try std.testing.expectEqual(c.element, s.element);
        try std.testing.expect(c.direction != s.direction);
    }

    // Each service forwards the same view, so a caller can size a mapping
    // without knowing which end it will run.
    try std.testing.expectEqual(cap.pipe_size, cap.Client.pipe_config.size());
    try std.testing.expectEqual(cap.pipe_size, cap.Server(mach.Thread).pipe_config.size());

    // A buffer of exactly that size is what the constructor accepts.
    var queue_mem: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    _ = try dev.Pipe.init(&queue_mem, cap.Server(mach.Thread).pipe_config.lanes);
}

test "WireUnion tags an extern union with an enum" {
    const Tag = enum(u32) { count, pair, _ };
    const U = svc.WireUnion(extern union {
        count: u64,
        pair: extern struct { lo: u32, hi: u32 },
    }, Tag);

    const u = U{ .tag = .pair, .data = .{ .pair = .{ .lo = 1, .hi = 2 } } };
    try std.testing.expectEqual(Tag.pair, u.tag);
    try std.testing.expectEqual(@as(u32, 2), u.data.pair.hi);

    // The tag is the union's discriminator, not part of the union, and it
    // follows the payload so the whole message is a plain extern value that can
    // go straight to a lane.
    try std.testing.expectEqual(@sizeOf(@FieldType(U, "data")), @offsetOf(U, "tag"));
    try std.testing.expect(@typeInfo(U) == .@"struct" and @typeInfo(U).@"struct".layout == .@"extern");

    // The tag is a plain enum on the wire: one u32, and it carries whatever the
    // peer sent, including a value this build does not name. The services' tag
    // enums are non-exhaustive for exactly that reason, so the server can switch
    // on the value and reject it.
    try std.testing.expectEqual(@sizeOf(u32), @sizeOf(@FieldType(U, "tag")));
    try std.testing.expect(@typeInfo(time.Tag).@"enum".mode == .nonexhaustive);
    const unknown = U{ .tag = @fromBackingInt(@intCast(99)), .data = .{ .count = 0 } };
    try std.testing.expectEqual(@as(u32, 99), @backingInt(unknown.tag));
}

test "ecall has one variable request lane and a larger reply lane" {
    const ecall = svc.ecall;

    // A single request lane carries every arity, then the shared reply lane.
    try std.testing.expectEqual(@as(usize, 2), ecall.lane_count);
    try std.testing.expectEqual(@as(usize, 0), ecall.request_lane);
    try std.testing.expectEqual(@as(usize, 1), ecall.response_index);

    // The request lane is length-prefixed, so any arity fits it; every
    // `Request(n)` is smaller than the reply, and the server recovers `n` from
    // the element length.
    const request = ecall.client_lanes[ecall.request_lane];
    try std.testing.expectEqual(dev.Pipe.Direction.producer, request.direction);
    try std.testing.expectEqual(ecall.request_element, request.element);
    comptime var n: usize = 0;
    inline while (n <= ecall.max_args) : (n += 1) {
        try std.testing.expect(@sizeOf(ecall.Request(n)) <= @sizeOf(ecall.Request(ecall.max_args)));
    }

    // The reply lane is the odd one out, and its ring is larger because it
    // carries every arity's answers.
    const reply = ecall.client_lanes[ecall.response_index];
    try std.testing.expectEqual(dev.Pipe.Direction.consumer, reply.direction);
    try std.testing.expectEqual(@as(i32, @intCast(@sizeOf(ecall.Response))), reply.element);
    try std.testing.expect(reply.size() > request.size());

    // The two ends describe the same lanes with mirrored directions.
    try std.testing.expectEqual(ecall.pipe_size, ecall.client_config.size());
    try std.testing.expectEqual(ecall.pipe_size, ecall.server_config.size());
    for (ecall.client_lanes, ecall.server_lanes) |c, s| {
        try std.testing.expectEqual(c.size(), s.size());
        try std.testing.expectEqual(c.element, s.element);
        try std.testing.expect(c.direction != s.direction);
    }
}

test "ecall client files replies out of order" {
    const ecall = svc.ecall;
    const io = std.Io.failing;
    var queue_mem: [ecall.pipe_size]u8 align(4096) = @splat(0);
    const q = try dev.Pipe.init(&queue_mem, &ecall.client_lanes);
    var client = try ecall.Client.init(std.testing.allocator, &queue_mem);
    defer client.deinit();

    const a = try client.submit(io, 1, 11, .{100});
    const b = try client.submit(io, 4, 22, .{ 1, 2, 3, 4 });

    // The server answers the later request first, on the one shared lane.
    const rb = ecall.Response{ .req_id = b, .body = ecall.RespBody.init(&.{ 9, 8, 7, 6 }) };
    try q.lane(ecall.response_index).produce(io, std.mem.asBytes(&rb));
    const ra = ecall.Response{ .req_id = a, .body = ecall.RespBody.init(&.{ 5, 4 }) };
    try q.lane(ecall.response_index).produce(io, std.mem.asBytes(&ra));

    const body_a = try client.await(io, a);
    try std.testing.expectEqualSlices(u64, &.{ 5, 4 }, body_a.slice());
    const body_b = try client.await(io, b);
    try std.testing.expectEqualSlices(u64, &.{ 9, 8, 7, 6 }, body_b.slice());
    try std.testing.expectEqual(@as(usize, 0), client.outstanding());
    try std.testing.expectError(error.UnknownRequest, client.await(io, 999));
}

test "ecall server dispatches each arity to the service" {
    const ecall = svc.ecall;
    const io = std.Io.failing;

    // The service table has one method per arity, and each is handed only the
    // arguments its lane carried.
    const Impl = struct {
        fn ecall0(userdata: ?*anyopaque, io_: std.Io, req_id: u64, op: u64) ?ecall.RespBody {
            _ = userdata;
            _ = io_;
            _ = req_id;
            return ecall.RespBody.init(&.{op});
        }
        fn ecall1(userdata: ?*anyopaque, io_: std.Io, req_id: u64, op: u64, a0: u64) ?ecall.RespBody {
            _ = userdata;
            _ = io_;
            _ = req_id;
            return ecall.RespBody.init(&.{op + a0});
        }
        fn ecall2(userdata: ?*anyopaque, io_: std.Io, req_id: u64, op: u64, a0: u64, a1: u64) ?ecall.RespBody {
            _ = userdata;
            _ = io_;
            _ = req_id;
            return ecall.RespBody.init(&.{ a0, a1, op });
        }
        fn ecall3(userdata: ?*anyopaque, io_: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64) ?ecall.RespBody {
            _ = userdata;
            _ = io_;
            _ = req_id;
            return ecall.RespBody.init(&.{a0 + a1 + a2 + op});
        }
        fn ecall4(userdata: ?*anyopaque, io_: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64) ?ecall.RespBody {
            _ = userdata;
            _ = io_;
            _ = req_id;
            _ = op;
            return ecall.RespBody.init(&.{ a0, a1, a2, a3 });
        }
        fn ecall5(userdata: ?*anyopaque, io_: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64) ?ecall.RespBody {
            _ = userdata;
            _ = io_;
            _ = req_id;
            _ = op;
            return ecall.RespBody.init(&.{ a0, a1, a2, a3, a4 });
        }
        fn ecall6(userdata: ?*anyopaque, io_: std.Io, req_id: u64, op: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) ?ecall.RespBody {
            _ = userdata;
            _ = io_;
            _ = req_id;
            _ = op;
            return ecall.RespBody.init(&.{ a0, a1, a2, a3, a4, a5 });
        }
        const vtable = ecall.Service.VTable{
            .ecall0 = ecall0,
            .ecall1 = ecall1,
            .ecall2 = ecall2,
            .ecall3 = ecall3,
            .ecall4 = ecall4,
            .ecall5 = ecall5,
            .ecall6 = ecall6,
        };
    };

    var queue_mem: [ecall.pipe_size]u8 align(4096) = @splat(0);
    var client = try ecall.Client.init(std.testing.allocator, &queue_mem);
    defer client.deinit();
    var server = try ecall.Server.init(&queue_mem, ecall.Service.init(null, &Impl.vtable));

    const id0 = try client.submit(io, 0, 7, .{});
    const id2 = try client.submit(io, 2, 1, .{ 3, 4 });
    const id4 = try client.submit(io, 4, 0, .{ 5, 6, 7, 8 });

    // serveReady drains whichever lane has a request, so one thread serves all
    // three arities.
    try std.testing.expect(try server.serveReady(io));
    try std.testing.expect(try server.serveReady(io));
    try std.testing.expect(try server.serveReady(io));
    try std.testing.expect(!try server.serveReady(io));

    const r0 = try client.await(io, id0);
    try std.testing.expectEqualSlices(u64, &.{7}, r0.slice());
    const r2 = try client.await(io, id2);
    try std.testing.expectEqualSlices(u64, &.{ 3, 4, 1 }, r2.slice());
    const r4 = try client.await(io, id4);
    try std.testing.expectEqualSlices(u64, &.{ 5, 6, 7, 8 }, r4.slice());
    try std.testing.expectEqual(@as(usize, 0), client.outstanding());
}

test "Asker client matches replies out of order" {
    const asker = svc.AskProtocol(u64, u64, false);
    var queue_mem: [asker.Client.pipe_config.size()]u8 align(4096) = @splat(0);
    const q = try dev.Pipe.init(&queue_mem, &asker.client_lanes);
    var client = try asker.Client.init(std.testing.allocator, &queue_mem);
    defer client.deinit();
    const io = std.Io.failing;

    // Two requests are in flight at once.
    const first = try client.submit(io, 11);
    const second = try client.submit(io, 22);

    // The server answers them in the opposite order.
    const r2 = asker.Response{ .req_id = second, .body = 22 };
    try q.lane(1).produce(io, std.mem.asBytes(&r2));
    const r1 = asker.Response{ .req_id = first, .body = 11 };
    try q.lane(1).produce(io, std.mem.asBytes(&r1));

    // Awaiting the first drains the second's reply and files it, then returns
    // the first's own reply.
    try std.testing.expectEqual(@as(u64, 11), try client.await(io, first));
    // The second reply is already filed, so this does not touch the lane.
    try std.testing.expectEqual(@as(u64, 22), try client.await(io, second));

    // An id that is not outstanding is an error.
    try std.testing.expectError(error.UnknownRequest, client.await(io, 999));
}

/// CapThread serves one capability server's pipe on its own thread, so a test
/// can use a `cap.Client` that blocks for its answers.
const CapThread = struct {
    stop: std.atomic.Value(bool) = .init(false),
    /// pipe is the server's view of the queue memory. It lives in the thread
    /// struct, not in `start`'s frame, because the thread outlives the call.
    pipe: dev.Pipe = undefined,
    thread: std.Thread = undefined,

    fn run(cs: *cap.Server(mach.Thread), pipe: *const dev.Pipe, stop: *std.atomic.Value(bool), io: std.Io) void {
        while (!stop.load(.acquire)) {
            if (pipe.lane(cap.ask_base).peek() != null) cs.serveOne(io) catch {};
            std.atomic.spinLoopHint();
        }
    }

    fn start(self: *CapThread, cs: *cap.Server(mach.Thread), queue_mem: []const u8, io: std.Io) !void {
        self.pipe = try cap.serverPipe(queue_mem);
        self.thread = try std.Thread.spawn(.{}, run, .{ cs, &self.pipe, &self.stop, io });
    }

    fn join(self: *CapThread) void {
        self.stop.store(true, .release);
        self.thread.join();
    }
};

test "socket server works through capabilities, not addresses" {
    const a = testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var secret: [32]u8 = @splat(3);
    // The caller mints as itself; the socket service is the identity tokens are
    // transferred to.
    const caller_id: cap.Identity = 1;
    const socket_id: cap.Identity = 7;

    // A connected pair of sockets stands in for a real connection: the service
    // gets one end, the test drives the other.
    var fds: [2]std.posix.fd_t = undefined;
    const rc = std.os.linux.socketpair(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM, 0, &fds);
    if (std.posix.errno(rc) != .SUCCESS) return error.SocketPairFailed;
    defer _ = std.os.linux.close(fds[1]);
    const stream = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    const peer = std.Io.net.Stream{ .socket = .{ .handle = fds[1], .address = undefined } };

    // The caller's buffer: real pages backed by a memfd, so the usermode-style
    // server's mount can alias them into its own half of the host address space.
    var caller_space = Space.init(a);
    defer caller_space.deinit();
    const size = 2 * Space.PAGE_BYTES;
    const caller_fd = try std.posix.memfd_create("socket-test", 0);
    defer _ = std.os.linux.close(caller_fd);
    if (std.posix.errno(std.os.linux.ftruncate(caller_fd, @intCast(size))) != .SUCCESS)
        return error.FtruncateFailed;
    const buf = try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, caller_fd, 0);
    defer std.posix.munmap(buf);
    @memset(buf, 0);
    const caller_at: u64 = @intFromPtr(buf.ptr);
    try caller_space.mapPagesAt(caller_at, std.mem.bytesAsSlice(Space.Page, buf));

    // Two capability servers share the secret: one owns the caller's space and
    // mints for it, the other aliases the caller's memfd into the socket
    // service's half of the host address space.
    var caller_queue: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    var caller_h = TestSpace{ .space = &caller_space };
    var caller_server = try cap.Server(mach.Thread).init(&secret, caller_id, &caller_queue, caller_h.handler());
    var caller_thread: CapThread = .{};
    try caller_thread.start(&caller_server, &caller_queue, io);
    defer caller_thread.join();
    var caller_pipe = try dev.Pipe.init(&caller_queue, &cap.client_lanes);
    var caller_ask = try cap.proto.Client.initOn(a, caller_pipe, cap.ask_base);
    defer caller_ask.deinit();
    var caller_caps = cap.Client.init(caller_ask.service(), caller_pipe.lane(cap.notify_lane));

    var socket_space = Space.init(a);
    defer socket_space.deinit();
    var socket_queue: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    var socket_h = TestSpace{ .space = &socket_space, .host_map = caller_fd };
    var socket_cap_server = try cap.Server(mach.Thread).init(&secret, socket_id, &socket_queue, socket_h.handler());
    var socket_thread: CapThread = .{};
    try socket_thread.start(&socket_cap_server, &socket_queue, io);
    defer socket_thread.join();
    var socket_pipe = try dev.Pipe.init(&socket_queue, &cap.client_lanes);
    var socket_ask = try cap.proto.Client.initOn(a, socket_pipe, cap.ask_base);
    defer socket_ask.deinit();
    var socket_caps = cap.Client.init(socket_ask.service(), socket_pipe.lane(cap.notify_lane));

    var queue: [socket.proto.pipe_size]u8 align(4096) = @splat(0);
    var network = socket.Network.init(a);
    defer network.deinit(io);
    var server = try socket.Server.init(a, network.service(), &socket_caps, .{}, &queue);
    defer server.deinit(io);
    try network.conns.put(1, stream);
    network.next_handle = 2;

    // The caller mints a capability over its buffer and transfers it to the
    // service; only the token goes over the wire.
    const mine = try caller_caps.mint_space(io, caller_at, 2 * Space.PAGE_BYTES);
    const tok = try caller_caps.transfer(io, mine, socket_id);

    // identify tells a client which identity to transfer to.
    try q_send(io, &queue, 1, .{ .tag = .identify, .data = .{ .identify = {} } });
    try server.serveOne(io);
    var resp: socket.Response = undefined;
    _ = try q_recv(io, &queue, &resp);
    try testing.expectEqual(socket_id, resp.body.identify);

    // send: the service reads "hello" out of the pages the capability names.
    @memcpy(buf[0..5], "hello");
    try q_send(io, &queue, 2, .{ .tag = .send, .data = .{ .send = .{
        .handle = 1,
        .cap = tok,
        .off = 0,
        .len = 5,
        .cap_len = 2 * Space.PAGE_BYTES,
    } } });
    try server.serveOne(io);
    _ = try q_recv(io, &queue, &resp);
    try testing.expectEqual(socket.WireError.OK, resp.body.net.status);
    try testing.expectEqual(@as(u64, 5), resp.body.net.len);
    var got: [5]u8 = undefined;
    var rbuf: [16]u8 = undefined;
    var reader = peer.reader(io, &rbuf);
    try reader.interface.readSliceAll(&got);
    try testing.expectEqualStrings("hello", &got);

    // The second request on the same capability is a cache hit: the mount is
    // reused rather than paid for again.
    const mounts = server.mount_cache.mounts;
    try q_send(io, &queue, 3, .{ .tag = .send, .data = .{ .send = .{
        .handle = 1,
        .cap = tok,
        .off = 0,
        .len = 5,
        .cap_len = 2 * Space.PAGE_BYTES,
    } } });
    try server.serveOne(io);
    _ = try q_recv(io, &queue, &resp);
    try testing.expectEqual(@as(usize, mounts), server.mount_cache.mounts);
    try reader.interface.readSliceAll(&got);

    // recv: the peer writes "world" and the service copies it into the
    // capability's pages, which are the caller's pages.
    var wbuf: [16]u8 = undefined;
    var w = peer.writer(io, &wbuf);
    try w.interface.writeAll("world");
    try w.interface.flush();
    try q_send(io, &queue, 4, .{ .tag = .recv, .data = .{ .recv = .{
        .handle = 1,
        .cap = tok,
        .off = 0,
        .len = 5,
        .cap_len = 2 * Space.PAGE_BYTES,
    } } });
    try server.serveOne(io);
    _ = try q_recv(io, &queue, &resp);
    try testing.expectEqual(@as(u64, 5), resp.body.net.len);
    var out: [5]u8 = undefined;
    @memcpy(&out, buf[0..5]);
    try testing.expectEqualStrings("world", &out);

    // A window that runs past the capability is refused, and nothing is read.
    try q_send(io, &queue, 5, .{ .tag = .send, .data = .{ .send = .{
        .handle = 1,
        .cap = tok,
        .off = 2 * Space.PAGE_BYTES - 2,
        .len = 5,
        .cap_len = 2 * Space.PAGE_BYTES,
    } } });
    try server.serveOne(io);
    _ = try q_recv(io, &queue, &resp);
    try testing.expectEqual(socket.WireError.OutOfBounds, resp.body.net.status);

    // A token this service cannot open is refused by the capability server, and
    // the service reports that rather than guessing.
    var forged = tok;
    forged[0] ^= 1;
    try q_send(io, &queue, 6, .{ .tag = .send, .data = .{ .send = .{
        .handle = 1,
        .cap = forged,
        .off = 0,
        .len = 5,
        .cap_len = Space.PAGE_BYTES,
    } } });
    try server.serveOne(io);
    _ = try q_recv(io, &queue, &resp);
    try testing.expectEqual(socket.WireError.CapRejected, resp.body.net.status);

    // A claimed buffer larger than the service will mount is refused before any
    // mounting happens.
    try q_send(io, &queue, 7, .{ .tag = .send, .data = .{ .send = .{
        .handle = 1,
        .cap = tok,
        .off = 0,
        .len = 5,
        .cap_len = 64 * Space.PAGE_BYTES,
    } } });
    try server.serveOne(io);
    _ = try q_recv(io, &queue, &resp);
    try testing.expectEqual(socket.WireError.TooLarge, resp.body.net.status);

    // Nothing was mounted for either rejected request.
    try testing.expectEqual(@as(usize, 1), server.mount_cache.mounts);
    try testing.expectEqual(@as(usize, 1), server.mount_cache.cached());

    // An unknown handle is reported as such.
    try q_send(io, &queue, 8, .{ .tag = .send, .data = .{ .send = .{
        .handle = 99,
        .cap = tok,
        .off = 0,
        .len = 5,
        .cap_len = 2 * Space.PAGE_BYTES,
    } } });
    try server.serveOne(io);
    _ = try q_recv(io, &queue, &resp);
    try testing.expectEqual(socket.WireError.NoHandle, resp.body.net.status);
}

/// BlobStore is a minimal in-memory `blobcache.Service`: it hashes each blob
/// with BLAKE3 and keeps it under its CID.
const BlobStore = struct {
    a: std.mem.Allocator,
    blobs: std.AutoHashMap(blobcache.CID, []u8),

    fn init(a: std.mem.Allocator) BlobStore {
        return .{ .a = a, .blobs = std.AutoHashMap(blobcache.CID, []u8).init(a) };
    }

    fn deinit(self: *BlobStore) void {
        var it = self.blobs.valueIterator();
        while (it.next()) |blob| self.a.free(blob.*);
        self.blobs.deinit();
    }

    fn service(self: *BlobStore) blobcache.Service {
        return .init(self, &vtable);
    }

    const vtable = blobcache.Service.VTable{ .post = post, .get = get, .exists = exists };

    fn post(userdata: ?*anyopaque, io: std.Io, algo: blobcache.Algo, data: []const u8) anyerror!blobcache.CID {
        _ = io;
        if (algo != .BLAKE3_256) return error.BadAlgo;
        const self: *BlobStore = @ptrCast(@alignCast(userdata.?));
        var cid: blobcache.CID = undefined;
        std.crypto.hash.Blake3.hash(data, &cid, .{});
        const gop = try self.blobs.getOrPut(cid);
        if (!gop.found_existing) {
            gop.value_ptr.* = self.a.dupe(u8, data) catch |err| {
                _ = self.blobs.remove(cid);
                return err;
            };
        }
        return cid;
    }

    fn get(userdata: ?*anyopaque, io: std.Io, cid: blobcache.CID, dst: []u8) anyerror!usize {
        _ = io;
        const self: *BlobStore = @ptrCast(@alignCast(userdata.?));
        const blob = self.blobs.get(cid) orelse return error.BlobNotFound;
        if (blob.len > dst.len) return error.ShortBuffer;
        @memcpy(dst[0..blob.len], blob);
        return blob.len;
    }

    fn exists(userdata: ?*anyopaque, io: std.Io, cids: []const blobcache.CID) anyerror!blobcache.Bitmap {
        _ = io;
        const self: *BlobStore = @ptrCast(@alignCast(userdata.?));
        var bitmap: blobcache.Bitmap = @splat(0);
        for (cids, 0..) |cid, i| {
            if (self.blobs.contains(cid)) bitmap[i / 8] |= @as(u8, 1) << @intCast(i % 8);
        }
        return bitmap;
    }
};

/// blobSend posts one request on a blobcache pipe.
fn blobSend(io: std.Io, queue_mem: []const u8, req_id: u64, body: blobcache.ReqBody) !void {
    const q = try dev.Pipe.init(queue_mem, &blobcache.proto.client_lanes);
    const request = blobcache.Request{ .req_id = req_id, .body = body };
    try q.lane(0).produce(io, std.mem.asBytes(&request));
}

/// blobRecv takes one response off a blobcache pipe.
fn blobRecv(io: std.Io, queue_mem: []const u8, resp: *blobcache.Response) !void {
    const q = try dev.Pipe.init(queue_mem, &blobcache.proto.server_lanes);
    _ = try q.lane(1).consume(io, std.mem.asBytes(resp));
}

test "blobcache stores and fetches blobs through capabilities" {
    const a = testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var secret: [32]u8 = @splat(3);
    const caller_id: cap.Identity = 1;
    const blob_id: cap.Identity = 7;

    // The caller's four pages (a capability names a power-of-two run): the
    // post source, the get destination, and an array of CIDs. The pages live in
    // a memfd so the server's usermode-style mount can alias them into its own
    // half of the host address space.
    var caller_space = Space.init(a);
    defer caller_space.deinit();
    const size = 4 * Space.PAGE_BYTES;
    const caller_fd = try std.posix.memfd_create("blobcache-test", 0);
    defer _ = std.os.linux.close(caller_fd);
    if (std.posix.errno(std.os.linux.ftruncate(caller_fd, @intCast(size))) != .SUCCESS)
        return error.FtruncateFailed;
    const buf = try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, caller_fd, 0);
    defer std.posix.munmap(buf);
    @memset(buf, 0);
    const caller_at: u64 = @intFromPtr(buf.ptr);
    try caller_space.mapPagesAt(caller_at, std.mem.bytesAsSlice(Space.Page, buf));

    // The service's own space: unused, because `blob_h` aliases the memfd
    // instead of mapping into an emulated space.
    var blob_space = Space.init(a);
    defer blob_space.deinit();

    // Two capability servers share the secret: one mints over the caller's
    // space, the other mounts into the service's.
    var caller_queue: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    var caller_h = TestSpace{ .space = &caller_space };
    var caller_server = try cap.Server(mach.Thread).init(&secret, caller_id, &caller_queue, caller_h.handler());
    var caller_thread: CapThread = .{};
    try caller_thread.start(&caller_server, &caller_queue, io);
    defer caller_thread.join();
    var caller_pipe = try dev.Pipe.init(&caller_queue, &cap.client_lanes);
    var caller_ask = try cap.proto.Client.initOn(a, caller_pipe, cap.ask_base);
    defer caller_ask.deinit();
    var caller_caps = cap.Client.init(caller_ask.service(), caller_pipe.lane(cap.notify_lane));

    var blob_queue: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    var blob_h = TestSpace{ .space = &blob_space, .host_map = caller_fd };
    var blob_cap_server = try cap.Server(mach.Thread).init(&secret, blob_id, &blob_queue, blob_h.handler());
    var blob_thread: CapThread = .{};
    try blob_thread.start(&blob_cap_server, &blob_queue, io);
    defer blob_thread.join();
    var blob_pipe = try dev.Pipe.init(&blob_queue, &cap.client_lanes);
    var blob_ask = try cap.proto.Client.initOn(a, blob_pipe, cap.ask_base);
    defer blob_ask.deinit();
    var blob_caps = cap.Client.init(blob_ask.service(), blob_pipe.lane(cap.notify_lane));

    // The store and the blobcache server over it.
    var store = BlobStore.init(a);
    defer store.deinit();
    var queue: [blobcache.pipe_size]u8 align(4096) = @splat(0);
    var server = try blobcache.Server.init(a, store.service(), &blob_caps, .{}, &queue);
    defer server.deinit(io);

    // One capability over all four pages, sealed for the blob service.
    const mine = try caller_caps.mint_space(io, caller_at, 4 * Space.PAGE_BYTES);
    const tok = try caller_caps.transfer(io, mine, blob_id);
    var resp: blobcache.Response = undefined;

    // identify tells a client which identity to transfer to.
    try blobSend(io, &queue, 1, .{ .tag = .identify, .data = .{ .identify = {} } });
    try server.serveOne(io);
    try blobRecv(io, &queue, &resp);
    try testing.expectEqual(blob_id, resp.body.identify);

    // post: the service reads "hello world" out of the capability's pages.
    const hello = "hello world";
    @memcpy(buf[0..hello.len], hello);
    try blobSend(io, &queue, 2, .{ .tag = .post, .data = .{ .post = .{
        .buf = tok,
        .offset = 0,
        .len = hello.len,
        .algo = .BLAKE3_256,
    } } });
    try server.serveOne(io);
    try blobRecv(io, &queue, &resp);
    try testing.expectEqual(blobcache.WireError.OK, resp.body.post.err);
    var want: blobcache.CID = undefined;
    std.crypto.hash.Blake3.hash(hello, &want, .{});
    try testing.expectEqualSlices(u8, &want, &resp.body.post.payload);
    const cid = resp.body.post.payload;

    // The mount is reused by the next request.
    const mounts = server.mount_cache.mounts;

    // get: the blob is copied into the destination page.
    try blobSend(io, &queue, 3, .{ .tag = .get, .data = .{ .get = .{
        .cid = cid,
        .dst = tok,
        .offset = Space.PAGE_BYTES,
        .len = hello.len,
    } } });
    try server.serveOne(io);
    try blobRecv(io, &queue, &resp);
    try testing.expectEqual(blobcache.WireError.OK, resp.body.get.err);
    try testing.expectEqual(@as(u32, hello.len), resp.body.get.payload);
    try testing.expectEqualStrings(hello, buf[Space.PAGE_BYTES..][0..hello.len]);
    try testing.expectEqual(mounts, server.mount_cache.mounts);

    // exists: the array names the present CID, an absent one, and the present
    // one again.
    const cids = [3]blobcache.CID{ cid, @splat(0), cid };
    const cids_bytes = std.mem.toBytes(cids);
    @memcpy(buf[2 * Space.PAGE_BYTES ..][0..cids_bytes.len], &cids_bytes);
    try blobSend(io, &queue, 4, .{ .tag = .exists, .data = .{ .exists = .{
        .cids = tok,
        .offset = 2 * Space.PAGE_BYTES,
        .len = cids.len,
    } } });
    try server.serveOne(io);
    try blobRecv(io, &queue, &resp);
    try testing.expectEqual(blobcache.WireError.OK, resp.body.exists.err);
    var want_bitmap: blobcache.Bitmap = @splat(0);
    want_bitmap[0] = 0b0000_0101;
    try testing.expectEqualSlices(u8, &want_bitmap, &resp.body.exists.payload);
    try testing.expectEqual(mounts, server.mount_cache.mounts);

    // get for a CID the store does not have is reported as missing.
    var missing = cid;
    missing[0] ^= 0xff;
    try blobSend(io, &queue, 5, .{ .tag = .get, .data = .{ .get = .{
        .cid = missing,
        .dst = tok,
        .offset = Space.PAGE_BYTES,
        .len = hello.len,
    } } });
    try server.serveOne(io);
    try blobRecv(io, &queue, &resp);
    try testing.expectEqual(blobcache.WireError.NotFound, resp.body.get.err);

    // A window past the capability is refused.
    try blobSend(io, &queue, 6, .{ .tag = .post, .data = .{ .post = .{
        .buf = tok,
        .offset = 4 * Space.PAGE_BYTES,
        .len = 1,
        .algo = .BLAKE3_256,
    } } });
    try server.serveOne(io);
    try blobRecv(io, &queue, &resp);
    try testing.expectEqual(blobcache.WireError.OutOfBounds, resp.body.post.err);

    // A token this service cannot open is refused.
    var forged = tok;
    forged[0] ^= 1;
    try blobSend(io, &queue, 7, .{ .tag = .post, .data = .{ .post = .{
        .buf = forged,
        .offset = 0,
        .len = hello.len,
        .algo = .BLAKE3_256,
    } } });
    try server.serveOne(io);
    try blobRecv(io, &queue, &resp);
    try testing.expectEqual(blobcache.WireError.CapRejected, resp.body.post.err);

    // A full bitmap of CIDs is allowed: exactly `max_exists` is the boundary.
    var many: [blobcache.max_exists]blobcache.CID = @splat(@splat(0));
    many[0] = cid;
    const many_bytes = std.mem.toBytes(many);
    @memcpy(buf[0..many_bytes.len], &many_bytes);
    try blobSend(io, &queue, 8, .{ .tag = .exists, .data = .{ .exists = .{
        .cids = tok,
        .offset = 0,
        .len = many.len,
    } } });
    try server.serveOne(io);
    try blobRecv(io, &queue, &resp);
    try testing.expectEqual(blobcache.WireError.OK, resp.body.exists.err);
    try testing.expectEqual(@as(u8, 1), resp.body.exists.payload[0]);

    // One more than the bitmap can name is refused before mounting.
    try blobSend(io, &queue, 9, .{ .tag = .exists, .data = .{ .exists = .{
        .cids = tok,
        .offset = 0,
        .len = blobcache.max_exists + 1,
    } } });
    try server.serveOne(io);
    try blobRecv(io, &queue, &resp);
    try testing.expectEqual(blobcache.WireError.TooLarge, resp.body.exists.err);

    // Nothing new was mounted for the rejected requests.
    try testing.expectEqual(mounts, server.mount_cache.mounts);
}

test "cache keeps the least recently used mounts and drops the rest" {
    const a = testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var secret: [32]u8 = @splat(3);

    // Three pages of the caller, so three capabilities can be minted.
    var caller_space = Space.init(a);
    defer caller_space.deinit();
    const buf = try a.alignedAlloc(u8, .of(Space.Page), 3 * Space.PAGE_BYTES);
    defer a.free(buf);
    @memset(buf, 0);
    const caller_at: u64 = 0x1_0000_0000;
    try caller_space.mapPagesAt(caller_at, std.mem.bytesAsSlice(Space.Page, buf));

    // The mounter's space, and a capability server over it.
    var space = Space.init(a);
    defer space.deinit();
    var queue: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    var h = TestSpace{ .space = &space };
    var server = try cap.Server(mach.Thread).init(&secret, 7, &queue, h.handler());
    var thread: CapThread = .{};
    try thread.start(&server, &queue, io);
    defer thread.join();
    var ask_pipe = try dev.Pipe.init(&queue, &cap.client_lanes);
    var ask = try cap.proto.Client.initOn(a, ask_pipe, cap.ask_base);
    defer ask.deinit();
    var client = cap.Client.init(ask.service(), ask_pipe.lane(cap.notify_lane));

    // Three capabilities, each naming one page of the caller's buffer and
    // sealed for the mounter (identity 7). The test plays the granter here: it
    // knows the secret, and minting one page at a time is just a span.
    var toks: [3]cap.Cap.Token = undefined;
    for (&toks, 0..) |*tok, i| {
        const plain = cap.Cap{ .target = .{ .shared = .{
            .prefix = .{ .start = @intCast(@intFromPtr(buf.ptr) + i * Space.PAGE_BYTES), .log_size = 12 },
            .read = true,
            .write = true,
            .execute = false,
        } }, .tag = .mem };
        tok.* = plain.encrypt(&cap.deriveKey(server.secret, 7));
    }

    var c = try svc.cache.Cache.init(a, &client, 0x8000_0000_0000, .{ .entries = 2 });
    defer c.deinit(io);

    // Two entries fit.
    const first = try c.get(io, toks[0]);
    _ = try c.get(io, toks[1]);
    try testing.expectEqual(@as(usize, 2), c.cached());
    try testing.expectEqual(@as(usize, 2), c.mounts);

    // A hit costs nothing, and it moves the entry to the front.
    const again = try c.get(io, toks[0]);
    try testing.expectEqual(first.at, again.at);
    try testing.expectEqual(@as(usize, 2), c.mounts);

    // A third capability evicts the second, which was the least recently used.
    _ = try c.get(io, toks[2]);
    try testing.expectEqual(@as(usize, 3), c.mounts);
    try testing.expectEqual(@as(usize, 2), c.cached());
    try testing.expectError(error.PageNotMapped, space.loadPage(0x8000_0000_0000 + Space.PAGE_BYTES));
    // The first is still mounted where it was.
    try testing.expect(space.isMapped(first.at));

    // release drops one on demand.
    c.release(io, toks[0]);
    try testing.expectEqual(@as(usize, 1), c.cached());
}

test "Server serializes the pipe but runs handlers unlocked" {
    const asker = svc.AskProtocol(u64, u64, false);
    const io = std.Io.Threaded.global_single_threaded.io();

    var queue_mem: [asker.Client.pipe_config.size()]u8 align(4096) = @splat(0);
    var client = try asker.Client.init(std.testing.allocator, &queue_mem);
    defer client.deinit();
    // The server shares the same queue memory from its own end of the lanes.
    var server: asker.Server = .init(try dev.Pipe.init(&queue_mem, &asker.server_lanes));

    // The handler for request 1 waits until request 2 has been answered. The
    // test only passes if two threads serve concurrently and a thread parked
    // waiting for a request does not hold the reply lane.
    const State = struct {
        second_done: std.atomic.Value(bool) = .init(false),

        fn handle(ctx: *anyopaque, req_id: u64, req: u64) ?u64 {
            _ = req_id;
            const st: *@This() = @ptrCast(@alignCast(ctx));
            if (req == 2) {
                st.second_done.store(true, .release);
                return 200;
            }
            while (!st.second_done.load(.acquire)) std.atomic.spinLoopHint();
            return 100;
        }
    };
    var state: State = .{};

    const first = try client.submit(io, 1);
    const second = try client.submit(io, 2);

    const Worker = struct {
        fn run(s: *asker.Server, tio: std.Io, ctx: *anyopaque, handler: asker.Handler) void {
            s.serveOne(tio, ctx, handler) catch {};
        }
    };
    const args = .{ &server, io, @as(*anyopaque, @ptrCast(&state)), @as(asker.Handler, State.handle) };
    const a = try std.Thread.spawn(.{}, Worker.run, args);
    const b = try std.Thread.spawn(.{}, Worker.run, args);

    try std.testing.expectEqual(@as(u64, 100), try client.await(io, first));
    try std.testing.expectEqual(@as(u64, 200), try client.await(io, second));

    a.join();
    b.join();
}

test "Service erases Client and FixedClient behind one interface" {
    const asker = svc.AskProtocol(u64, u64, false);
    const io = std.Io.failing;

    // One transport is a dynamically sized client, the other a bounded fixed
    // client; callers only ever see the service.
    var dyn_mem: [asker.Client.pipe_config.size()]u8 align(4096) = @splat(0);
    const dyn_q = try dev.Pipe.init(&dyn_mem, &asker.client_lanes);
    var dyn = try asker.Client.init(std.testing.allocator, &dyn_mem);
    const dyn_service = dyn.service();
    defer dyn_service.deinit(io);

    var fix_mem: [asker.Client.pipe_config.size()]u8 align(4096) = @splat(0);
    const fix_q = try dev.Pipe.init(&fix_mem, &asker.client_lanes);
    var fix = try asker.FixedClient(1).init(&fix_mem);
    const fix_service = fix.service();
    defer fix_service.deinit(io);

    // Both clients issue request id 1, and each reply is pre-posted on its own
    // lane because `Service.ask` is the blocking exchange.
    const dyn_reply = asker.Response{ .req_id = 1, .body = 7 };
    try dyn_q.lane(1).produce(io, std.mem.asBytes(&dyn_reply));
    try std.testing.expectEqual(@as(u64, 7), try dyn_service.ask(io, 5));

    const fix_reply = asker.Response{ .req_id = 1, .body = 9 };
    try fix_q.lane(1).produce(io, std.mem.asBytes(&fix_reply));
    try std.testing.expectEqual(@as(u64, 9), try fix_service.ask(io, 5));
}

test "FixedClient keeps its in-flight table in a fixed buffer" {
    const asker = svc.AskProtocol(u64, u64, false);
    var queue_mem: [asker.Client.pipe_config.size()]u8 align(4096) = @splat(0);
    const q = try dev.Pipe.init(&queue_mem, &asker.client_lanes);
    const io = std.Io.failing;

    // Every slot is used, so the table must fit in the client's own memory:
    // nothing here allocates, and nothing can grow the table.
    var client = try asker.FixedClient(2).init(&queue_mem);
    defer client.deinit();

    const a = try client.submit(io, 1);
    const b = try client.submit(io, 2);
    try std.testing.expectEqual(@as(usize, 2), client.outstanding());

    // Answer in reverse: replies are filed out of order and each `await`
    // removes its entry, reusing the slot.
    const rb = asker.Response{ .req_id = b, .body = 2 };
    try q.lane(1).produce(io, std.mem.asBytes(&rb));
    const ra = asker.Response{ .req_id = a, .body = 1 };
    try q.lane(1).produce(io, std.mem.asBytes(&ra));
    try std.testing.expectEqual(@as(u64, 1), try client.await(io, a));
    try std.testing.expectEqual(@as(u64, 2), try client.await(io, b));
    try std.testing.expectEqual(@as(usize, 0), client.outstanding());

    // The slots are reusable, so the same fixed buffer serves later rounds.
    for (0..4) |i| {
        const id = try client.submit(io, 10 + i);
        const r = asker.Response{ .req_id = id, .body = 10 + i };
        try q.lane(1).produce(io, std.mem.asBytes(&r));
        try std.testing.expectEqual(@as(u64, 10 + i), try client.await(io, id));
    }
}

test "FixedClient parks a submitter until a slot frees" {
    const asker = svc.AskProtocol(u64, u64, false);
    var queue_mem: [asker.Client.pipe_config.size()]u8 align(4096) = @splat(0);
    const q = try dev.Pipe.init(&queue_mem, &asker.client_lanes);
    const io = std.Io.Threaded.global_single_threaded.io();

    var client = try asker.FixedClient(1).init(&queue_mem);
    defer client.deinit();

    // The main thread takes the only slot.
    const first = try client.submit(io, 10);

    const Worker = struct {
        fn run(c: *asker.FixedClient(1), tio: std.Io, entered: *std.atomic.Value(bool), done: *std.atomic.Value(bool)) void {
            entered.store(true, .release);
            _ = c.send(tio, 20) catch {};
            done.store(true, .release);
        }
    };
    var entered = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    const worker = try std.Thread.spawn(.{}, Worker.run, .{ &client, io, &entered, &done });
    while (!entered.load(.acquire)) std.atomic.spinLoopHint();

    // The worker cannot complete `send` while the main thread holds the only
    // slot: it is parked on the wait queue.
    try std.testing.expect(!done.load(.acquire));

    // Free the slot; the worker wakes, posts its request, and blocks for its
    // own reply.
    const r1 = asker.Response{ .req_id = first, .body = 10 };
    try q.lane(1).produce(io, std.mem.asBytes(&r1));
    try std.testing.expectEqual(@as(u64, 10), try client.await(io, first));

    // Its request is id 2; answer it and let it finish.
    const r2 = asker.Response{ .req_id = 2, .body = 20 };
    try q.lane(1).produce(io, std.mem.asBytes(&r2));
    worker.join();
    try std.testing.expect(done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), client.outstanding());
}

test "time server answers the clock and fires sleeps as it advances" {
    const io = std.Io.Threaded.global_single_threaded.io();

    // Both ends address the same queue memory, as two processes or a guest and
    // its environment would.
    var queue_mem: [time.Server.pipe_config.size()]u8 align(4096) = @splat(0);
    var counter = time.Clock.init(0);
    var server = try time.Server.init(&queue_mem, counter.service());
    var transport = try time.proto.Client.init(std.testing.allocator, &queue_mem);
    defer transport.deinit();
    var clock = time.Client.init(transport.service());

    // The clock starts at zero, and `now` and `resolution` answer from it.
    const now_id = try transport.submit(io, .{ .tag = .now, .data = .{ .now = .{} } });
    try server.serveOne(io);
    try std.testing.expectEqual(@as(u64, 0), try clock.await(io, now_id));

    const resolution_id = try transport.submit(io, .{ .tag = .resolution, .data = .{ .resolution = .{} } });
    try server.serveOne(io);
    try std.testing.expectEqual(time.resolution_nanos, try clock.await(io, resolution_id));

    // A sleep in the future is parked, not answered: the server holds the
    // request until its clock reaches the deadline.
    const sleep_id = try clock.submitSleepFor(io, 1000);
    try server.serveOne(io);
    try std.testing.expectEqual(@as(usize, 1), server.parked());
    try std.testing.expectEqual(@as(?u64, 1000), server.earliest());

    // Stopping short of the deadline answers nothing.
    try server.advance(io, 999);
    try std.testing.expectEqual(@as(usize, 1), server.parked());

    // Reaching it answers with the time it woke at.
    try server.advance(io, 1000);
    try std.testing.expectEqual(@as(u64, 1000), try clock.await(io, sleep_id));
    try std.testing.expectEqual(@as(usize, 0), server.parked());

    // A deadline that has already passed is answered at once.
    const late_id = try clock.submitSleepUntil(io, 500);
    try server.serveOne(io);
    try std.testing.expectEqual(@as(u64, 1000), try clock.await(io, late_id));
    try std.testing.expectEqual(@as(usize, 0), server.parked());

    // Cancelling a parked sleep drops it: nothing is answered when the clock
    // passes its deadline.
    const dropped = try clock.submitSleepUntil(io, 2000);
    try server.serveOne(io);
    const cancel_id = try transport.submit(io, .{ .tag = .cancel, .data = .{ .cancel = .{ .req_id = dropped } } });
    try server.serveOne(io);
    _ = try clock.await(io, cancel_id);
    clock.forget(dropped);
    try std.testing.expectEqual(@as(usize, 0), server.parked());

    // Passing the deadline answers nothing: the reply lane does not move.
    const replies = clock.wakeWord().*;
    try server.advance(io, 5000);
    try std.testing.expectEqual(replies, clock.wakeWord().*);

    // Cancelling a sleep that already fired says so, so the caller collects the
    // answer instead of dropping it.
    const fired = try clock.submitSleepUntil(io, 6000);
    try server.serveOne(io);
    try server.advance(io, 6000);
    const again = try transport.submit(io, .{ .tag = .cancel, .data = .{ .cancel = .{ .req_id = fired } } });
    try server.serveOne(io);
    try std.testing.expectError(error.TimeFailed, clock.await(io, again));
    try std.testing.expectEqual(@as(u64, 6000), try clock.await(io, fired));
}

test "cap token is authenticated and deterministic, not ECB" {
    var key: [cap.Cap.key_length]u8 = @splat(3);
    const c = cap.Cap{
        .target = .{ .shared = .{ .prefix = .{ .start = 7, .log_size = 12 }, .read = true, .write = false, .execute = false } },
        .tag = .mem,
    };

    const tok = c.encrypt(&key);

    // The second half is the SIV tag, not a copy of the ciphertext: ECB over a
    // duplicated plaintext would give two equal blocks.
    const ct: [16]u8 = tok[0..16].*;
    const tag: [16]u8 = tok[16..32].*;
    try std.testing.expect(!std.mem.eql(u8, &ct, &tag));

    // The token round-trips, and SIV is deterministic.
    const opened = try cap.Cap.decrypt(&key, tok);
    try std.testing.expectEqual(c.target.shared.prefix, opened.target.shared.prefix);
    try std.testing.expectEqual(c.tag, opened.tag);
    try std.testing.expectEqual(tok, c.encrypt(&key));

    // Different keys are different permutations, so a token does not cross
    // identities.
    var other: [cap.Cap.key_length]u8 = @splat(4);
    try std.testing.expect(!std.mem.eql(u8, &tok, &c.encrypt(&other)));

    // Every single-bit flip must be rejected: the SIV tag is what makes the
    // token authenticated.
    for (0..32) |i| {
        for (0..8) |b| {
            var bad = tok;
            bad[i] ^= @as(u8, 1) << @intCast(b);
            try std.testing.expectError(error.AuthenticationFailed, cap.Cap.decrypt(&key, bad));
        }
    }
}

test "cap server reports a frame refcount and gates it on permission" {
    const a = std.testing.allocator;
    var space = Space.init(a);
    defer space.deinit();

    var buf: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    var secret: [32]u8 = @splat(17);
    var h = TestSpace{ .space = &space, .frame_refcount = 3 };
    var server = try cap.Server(mach.Thread).init(&secret, 5, &buf, h.handler());
    const q = try cap.serverPipe(&buf);
    const io = std.Io.failing;
    var resp: cap.Response = undefined;

    // A frame capability that carries the refcount permission.
    const frame = cap.Cap{ .target = .{ .shared = .{
        .prefix = .{ .start = 0x4000, .log_size = 12 },
        .read = true,
        .write = false,
        .execute = false,
        .refcount = true,
    } }, .tag = .mem };
    const frame_tok = frame.encrypt(&cap.deriveKey(server.secret, 5));
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 1,
        .body = .{ .tag = .space_refcount, .data = .{ .space_refcount = .{ .frame = frame_tok } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.space_refcount.err);
    try testing.expectEqual(@as(u32, 3), resp.body.space_refcount.payload);

    // Without the permission bit the same frame is refused.
    var no_perm: cap.Cap = frame;
    no_perm.target.shared.refcount = false;
    const no_perm_tok = no_perm.encrypt(&cap.deriveKey(server.secret, 5));
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 2,
        .body = .{ .tag = .space_refcount, .data = .{ .space_refcount = .{ .frame = no_perm_tok } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.PermissionDenied, resp.body.space_refcount.err);

    // A capability that does not name memory is rejected outright.
    const iden = cap.Cap{ .target = .{ .iden = .{
        .id = 5,
        .exec = false,
        .mount = false,
        .unmount = false,
        .get_state = false,
        .set_state = false,
        .destroy = false,
    } }, .tag = .iden };
    const iden_tok = iden.encrypt(&cap.deriveKey(server.secret, 5));
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 3,
        .body = .{ .tag = .space_refcount, .data = .{ .space_refcount = .{ .frame = iden_tok } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.CapDecryptFailed, resp.body.space_refcount.err);
}

test "cap server mints hardware spans and mounts them as one mount" {
    const a = std.testing.allocator;
    var space = Space.init(a);
    defer space.deinit();

    var buf: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    var secret: [32]u8 = @splat(7);
    var h = TestSpace{ .space = &space };
    var server = try cap.Server(mach.Thread).init(&secret, 5, &buf, h.handler());
    const q = try cap.serverPipe(&buf);
    const io = std.Io.failing;

    // whoami returns the identity the server associates with this client.
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 1,
        .body = .{ .tag = .whoami, .data = .{ .whoami = {} } },
    }));
    try server.serveOne(io);
    var resp: cap.Response = undefined;
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(@as(cap.Identity, 5), resp.body.whoami.id);
    // The same reply carries a capability for that identity, which is how a
    // caller mounts into its own space.
    const local = resp.body.whoami.cap;

    // The client's memory is real host memory mapped into its space. mint_space takes
    // the address the client can name and puts the *hardware* pages in the
    // token.
    const host_buf = try a.alignedAlloc(u8, .of(Space.Page), 2 * Space.PAGE_BYTES);
    defer a.free(host_buf);
    @memset(host_buf, 0);
    const client_at: u64 = 0x1_0000_0000;
    try space.mapPagesAt(client_at, std.mem.bytesAsSlice(Space.Page, host_buf));

    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 2,
        .body = .{
            .tag = .mint_space,
            .data = .{ .mint_space = .{ .addr = client_at + 0x40, .len = Space.PAGE_BYTES + 0x40 } },
        },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.mint_space.err);
    const tok = resp.body.mint_space.payload;

    // The token names the two hardware pages, not the client address.
    const opened = try cap.Cap.decrypt(&cap.deriveKey(server.secret, 5), tok);
    try testing.expectEqual(cap.Cap.Type.mem, opened.tag);
    try testing.expectEqual(
        @as(cap.MemPrefix, .{
            .start = @intCast(@intFromPtr(host_buf.ptr)),
            .log_size = 13, // two 4 KiB pages
        }),
        opened.target.shared.prefix,
    );

    // MintSpaceing a range that is not mapped is rejected rather than minting
    // something arbitrary.
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 5,
        .body = .{
            .tag = .mint_space,
            .data = .{ .mint_space = .{ .addr = 0x9_0000_0000, .len = Space.PAGE_BYTES } },
        },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.NotMapped, resp.body.mint_space.err);

    // MintSpaceing a range whose pages are not next to each other in hardware is
    // rejected: one span cannot name them.
    const apart = try a.alignedAlloc(u8, .of(Space.Page), Space.PAGE_BYTES);
    defer a.free(apart);
    @memset(apart, 0);
    try space.mapPagesAt(client_at + 2 * Space.PAGE_BYTES, std.mem.bytesAsSlice(Space.Page, apart));
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 6,
        .body = .{
            .tag = .mint_space,
            .data = .{ .mint_space = .{ .addr = client_at, .len = 3 * Space.PAGE_BYTES } },
        },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.NotContiguous, resp.body.mint_space.err);

    // Mounting maps the same hardware pages here, so the memory is shared, and
    // the reply says how far the mount reaches.
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 3,
        .body = .{
            .tag = .mount,
            .data = .{ .mount = .{
                .iden = local,
                .dst = .{ .start = @intCast(0x2_0000_0000), .log_size = 13 },
                .contents = tok,
                .len = std.math.maxInt(u64),
            } },
        },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.mount.err);
    try testing.expectEqual(@as(u64, 2 * Space.PAGE_BYTES), resp.body.mount.payload);
    try space.storeB(0x2_0000_0000, 0x5a);
    try testing.expectEqual(@as(u8, 0x5a), host_buf[0]);
    try space.storeB(0x2_0000_1000 + 7, 0xa5);
    try testing.expectEqual(@as(u8, 0xa5), host_buf[Space.PAGE_BYTES + 7]);

    // A tampered token fails authentication.
    var bad = tok;
    bad[0] ^= 1;
    try testing.expectError(error.AuthenticationFailed, cap.Cap.decrypt(&cap.deriveKey(server.secret, 5), bad));

    // A mount does not replace anything: mounting over a page that is already
    // mapped is refused, and the page stays as it was.
    const shared_page = try a.alignedAlloc(u8, .fromByteUnits(Space.PAGE_BYTES), Space.PAGE_BYTES);
    defer a.free(shared_page);
    @memset(shared_page, 0);
    try space.mapPageAt(0x3_0000_0000, @ptrCast(shared_page.ptr));
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 4,
        .body = .{
            .tag = .mount,
            .data = .{ .mount = .{
                .iden = local,
                .dst = .{ .start = @intCast(0x3_0000_0000), .log_size = 13 },
                .contents = tok,
                .len = std.math.maxInt(u64),
            } },
        },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.AlreadyMapped, resp.body.mount.err);
    try testing.expectEqual(@as(u64, @intFromPtr(shared_page.ptr)), @as(u64, @intFromPtr(try space.loadPage(0x3_0000_0000))));

    // One address identifies the whole mount, so unmounting is one request and
    // it drops every page the mount covered.
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 7,
        .body = .{ .tag = .unmount, .data = .{ .unmount = .{ .iden = local, .dst = .{ .start = @intCast(0x2_0000_0000), .log_size = 13 } } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try std.testing.expectEqual(cap.WireError.OK, resp.body.unmount.err);
    try testing.expectError(error.PageNotMapped, space.loadPage(0x2_0000_0000));
    try testing.expectError(error.PageNotMapped, space.loadPage(0x2_0000_1000));

    // Unmounting it again reports that there is nothing there.
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 8,
        .body = .{ .tag = .unmount, .data = .{ .unmount = .{ .iden = local, .dst = .{ .start = @intCast(0x2_0000_0000), .log_size = 13 } } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.NotMounted, resp.body.unmount.err);
}

test "cap server create names a new identity with every identity permission" {
    const a = std.testing.allocator;
    var space = Space.init(a);
    defer space.deinit();

    var buf: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    var secret: [32]u8 = @splat(11);

    // The handler is the environment's side of the service: it hands out the
    // identities that `create` names.
    var h = TestSpace{ .space = &space };
    var server = try cap.Server(mach.Thread).init(&secret, 5, &buf, h.handler());
    const q = try cap.serverPipe(&buf);
    const io = std.Io.failing;

    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 1,
        .body = .{ .tag = .create, .data = .{ .create = .{
            .control_block = blockToken(&secret, 5, .{ .start = 0x3_0000_0000, .log_size = Space.PAGE_LOG_BYTES }),
            .ecall = .{},
        } } },
    }));
    try server.serveOne(io);
    var resp: cap.Response = undefined;
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.create.err);

    const made = resp.body.create.payload;
    try testing.expectEqual(@as(cap.Identity, 1), made.id);
    // A zero `addr` is the inherit case, so the service sees no override.
    try testing.expect(h.ecall_config == null);

    // The token is sealed for the server's own identity, so the server that
    // made it is the one that can name it in a later `mount`; it grants all
    // three identity permissions.
    const opened = try cap.Cap.decrypt(&cap.deriveKey(server.secret, 5), made.cap);
    try testing.expectEqual(cap.Cap.Type.iden, opened.tag);
    try testing.expectEqual(made.id, opened.target.iden.id);
    try testing.expect(opened.target.iden.exec);
    try testing.expect(opened.target.iden.mount);
    try testing.expect(opened.target.iden.unmount);

    // A non-zero `addr` overrides: the service sees the whole config, and the
    // wire needed no tag to carry it.
    const config = cap.ECallConfig{ .addr = 0xdead_0000, .req_queue_len = 8, .resp_queue_len = 4 };
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 2,
        .body = .{ .tag = .create, .data = .{ .create = .{
            .control_block = blockToken(&secret, 5, .{ .start = 0x4_0000_0000, .log_size = Space.PAGE_LOG_BYTES }),
            .ecall = config,
        } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.create.err);
    try testing.expectEqual(@as(cap.Identity, 2), resp.body.create.payload.id);
    try testing.expectEqual(config, h.ecall_config.?);
}

test "cap server mounts memory into a newly created identity" {
    const a = std.testing.allocator;

    // The memory to move: real host pages, mapped into the minter's space.
    const host_buf = try a.alignedAlloc(u8, .of(Space.Page), 2 * Space.PAGE_BYTES);
    defer a.free(host_buf);
    @memset(host_buf, 0);
    host_buf[0] = 0x5a;
    host_buf[Space.PAGE_BYTES] = 0xa5;

    var src = Space.init(a);
    defer src.deinit();
    const src_at: u64 = 0x1_0000_0000;
    try src.mapPagesAt(src_at, std.mem.bytesAsSlice(Space.Page, host_buf));

    // The new identity's space: it starts empty, and the general mount fills it.
    var child = Space.init(a);
    defer child.deinit();

    // The handler mints from `src`; its general `mount` puts the contents into
    // `child` when the capability names the identity `create` made. One server
    // does it all: no second server, no transfer.
    const Mounter = struct {
        src: *Space,
        child: *Space,
        child_id: cap.Identity = 0,
        block: cap.MemPrefix = .{ .start = 0, .log_size = Space.PAGE_LOG_BYTES },
        next: cap.Identity = 100,
        state: mach.Thread = .{},
        scheduled: bool = false,
        scheduled_slice: cap.ComputeSlice = .{},
        notified: u64 = 0,
        notified_waiter: u32 = 0,
        destroyed: bool = false,
        /// frame_refcount is the value `space_refcount` reports.
        frame_refcount: u32 = 1,

        const vtable: cap.Service(mach.Thread).VTable = .{
            .mint_space = mint_space,
            .mount = mount,
            .unmount = unmount,
            .create = create,
            .getState = getState,
            .waitFor = waitForStub,
            .setState = setState,
            .destroy = destroy,
            .space_refcount = space_refcount,
            .resolve = mounterResolve,
            .schedSet = schedSet,
            .schedGet = schedGet,
            .schedUnset = schedUnset,
            .notify = notify,
            .currentSlice = currentSlice,
            .irq_bind = irqBindStub,
        };

        fn handler(self: *@This()) cap.Service(mach.Thread) {
            return .{ .ctx = self, .vtable = &vtable };
        }
        fn mounterResolve(ctx: ?*anyopaque, _: cap.Identity, addr: u64) cap.Error!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.src.resolve(addr) catch |err| cap.initSpace(err);
        }
        fn mint_space(ctx: ?*anyopaque, caller_id: cap.Identity, addr: u64, len: u64) cap.Error!cap.MemPrefix {
            _ = caller_id;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return cap.span(self.src, addr, len);
        }
        fn mount(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, prefix: cap.MemPrefix, dst: cap.MemPrefix, len: u64) cap.Error!u64 {
            _ = caller_id;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (target != self.child_id) return error.NotMapped;
            const n = @min(len, prefix.bytes());
            self.child.mount(dst.start, @as(u64, prefix.start), n) catch |err| return cap.initSpace(err);
            return n;
        }
        fn unmount(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, dst: cap.MemPrefix) cap.Error!void {
            _ = caller_id;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (target != self.child_id) return error.NotMounted;
            self.child.unmount(dst.start, dst.bytes()) catch |err| return cap.initSpace(err);
        }
        fn create(ctx: ?*anyopaque, caller_id: cap.Identity, control_block: cap.MemPrefix, config: ?cap.ECallConfig) cap.Error!cap.Identity {
            _ = caller_id;
            _ = config;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.block = control_block;
            self.child_id = self.next;
            self.next +%= 1;
            return self.child_id;
        }
        fn getState(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity) cap.Error!mach.Thread {
            _ = caller_id;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (target != self.child_id) return error.NotMapped;
            return self.state;
        }
        fn setState(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, state: mach.Thread) cap.Error!void {
            _ = caller_id;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (target != self.child_id) return error.NotMapped;
            self.state = state;
        }
        fn destroy(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity) cap.Error!cap.MemPrefix {
            _ = caller_id;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (target != self.child_id) return error.NotMapped;
            self.scheduled = false;
            self.child.unmapAll();
            self.destroyed = true;
            return self.block;
        }
        fn space_refcount(ctx: ?*anyopaque, caller_id: cap.Identity, frame: cap.MemPrefix) cap.Error!u32 {
            _ = caller_id;
            _ = frame;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.frame_refcount;
        }
        fn schedSet(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, slice: cap.ComputeSlice) cap.Error!void {
            _ = caller_id;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (target != self.child_id) return error.NotMapped;
            self.scheduled = true;
            self.scheduled_slice = slice;
        }
        fn schedGet(ctx: ?*anyopaque, caller_id: cap.Identity, slice: cap.ComputeSlice) cap.Error!?cap.Identity {
            _ = caller_id;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (!self.scheduled) return null;
            if (@as(u96, @bitCast(self.scheduled_slice)) != @as(u96, @bitCast(slice))) return null;
            return self.child_id;
        }
        fn schedUnset(ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, slice: cap.ComputeSlice) cap.Error!void {
            _ = caller_id;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (target != self.child_id or !self.scheduled or
                @as(u96, @bitCast(self.scheduled_slice)) != @as(u96, @bitCast(slice)))
                return error.NotScheduled;
            self.scheduled = false;
        }
        fn currentSlice(ctx: ?*anyopaque, caller_id: cap.Identity) cap.Error!cap.ComputeSlice {
            _ = caller_id;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (!self.scheduled) return error.NotScheduled;
            return self.scheduled_slice;
        }
        fn notify(ctx: ?*anyopaque, caller_id: cap.Identity, addr: u64, num_waiter: u32) cap.Error!void {
            _ = caller_id;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.notified = addr;
            self.notified_waiter = num_waiter;
        }
    };
    var impl = Mounter{ .src = &src, .child = &child };
    var secret: [32]u8 = @splat(3);
    const io = std.Io.failing;
    var resp: cap.Response = undefined;

    // One server. Its identity is 5; `create` names 100, and the general
    // `mount` moves memory from 5's space into 100's.
    var buf: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    var server = try cap.Server(mach.Thread).init(&secret, 5, &buf, impl.handler());
    const q = try cap.serverPipe(&buf);

    // 1. Create the new identity, and get a capability that names it.
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 1,
        .body = .{ .tag = .create, .data = .{ .create = .{
            .control_block = blockToken(&secret, 5, .{ .start = 0x5_0000_0000, .log_size = Space.PAGE_LOG_BYTES }),
            .ecall = .{},
        } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.create.err);
    const iden = resp.body.create.payload;
    try testing.expectEqual(@as(cap.Identity, 100), iden.id);

    // 2. MintSpace the source span.
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 2,
        .body = .{ .tag = .mint_space, .data = .{ .mint_space = .{ .addr = src_at, .len = 2 * Space.PAGE_BYTES } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.mint_space.err);
    const contents = resp.body.mint_space.payload;

    // 3. The general mount: the identity capability names the destination
    // space, and the destination prefix says where in it.
    const child_at: u64 = 0x2_0000_0000;
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 3,
        .body = .{ .tag = .mount, .data = .{ .mount = .{
            .iden = iden.cap,
            .dst = .{ .start = @intCast(child_at), .log_size = 13 },
            .contents = contents,
            .len = std.math.maxInt(u64),
        } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.mount.err);
    try testing.expectEqual(@as(u64, 2 * Space.PAGE_BYTES), resp.body.mount.payload);

    // The new identity's space names the same hardware pages.
    try testing.expectEqual(@as(u8, 0x5a), try child.loadB(child_at));
    try testing.expectEqual(@as(u8, 0xa5), try child.loadB(child_at + Space.PAGE_BYTES));
    try testing.expectEqual(try src.loadPage(src_at), try child.loadPage(child_at));

    // 4. The general unmount drops it again, through the same identity cap.
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 4,
        .body = .{ .tag = .unmount, .data = .{ .unmount = .{
            .iden = iden.cap,
            .dst = .{ .start = @intCast(child_at), .log_size = 13 },
        } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.unmount.err);
    try testing.expectError(error.PageNotMapped, child.loadPage(child_at));

    // 5. setState installs the new identity's hart state, named by the same
    // identity capability.
    var thread: mach.Thread = .{};
    thread.regs[0] = 0x1234;
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 5,
        .body = .{ .tag = .setState, .data = .{ .setState = .{ .iden = iden.cap, .state = thread } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.setState.err);
    try testing.expectEqual(@as(u64, 0x1234), impl.state.regs[0]);
}

test "cap server reads and destroys an identity only with permission" {
    const a = std.testing.allocator;
    var space = Space.init(a);
    defer space.deinit();

    var buf: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    var secret: [32]u8 = @splat(11);
    var h = TestSpace{ .space = &space };
    var server = try cap.Server(mach.Thread).init(&secret, 5, &buf, h.handler());
    const q = try cap.serverPipe(&buf);
    const io = std.Io.failing;
    var resp: cap.Response = undefined;

    // whoami's capability grants every identity permission.
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 1,
        .body = .{ .tag = .whoami, .data = .{ .whoami = {} } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    const local = resp.body.whoami.cap;

    // setState installs a hart state, and getState reads it back.
    var thread: mach.Thread = .{};
    thread.regs[0] = 0x1234;
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 2,
        .body = .{ .tag = .setState, .data = .{ .setState = .{ .iden = local, .state = thread } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.setState.err);

    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 3,
        .body = .{ .tag = .getState, .data = .{ .getState = .{ .iden = local } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.getState.err);
    try testing.expectEqual(@as(u64, 0x1234), resp.body.getState.payload.regs[0]);

    // The identity is scheduled and holds a mapping, so destroy has something
    // to tear down.
    const slice: cap.ComputeSlice = cap.ComputeSlice.all(0);
    const slice_cap: cap.Cap = .{ .target = .{ .time = .{ .slice = slice, .read = true, .write = true } }, .tag = .time };
    const slice_tok = slice_cap.encrypt(&cap.deriveKey(server.secret, 5));
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 7,
        .body = .{ .tag = .sched_set, .data = .{ .sched_set = .{ .slice = slice_tok, .iden = local } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.sched_set.err);
    try testing.expect(h.scheduled);

    const page = try a.alignedAlloc(u8, .fromByteUnits(Space.PAGE_BYTES), Space.PAGE_BYTES);
    defer a.free(page);
    @memset(page, 0);
    const mapped_at: u64 = 0x1_0000_0000;
    try space.mapPageAt(mapped_at, @ptrCast(page.ptr));
    try testing.expect(space.isMapped(mapped_at));

    // A capability without the permission bit is refused, even though it
    // authenticates.
    const opened = try cap.Cap.decrypt(&cap.deriveKey(server.secret, 5), local);
    var no_get: cap.Cap = opened;
    no_get.target.iden.get_state = false;
    const no_get_tok = no_get.encrypt(&cap.deriveKey(server.secret, 5));
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 4,
        .body = .{ .tag = .getState, .data = .{ .getState = .{ .iden = no_get_tok } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.PermissionDenied, resp.body.getState.err);

    // Destroy is gated too; the ungated capability never reaches the handler.
    var no_destroy: cap.Cap = opened;
    no_destroy.target.iden.destroy = false;
    const no_destroy_tok = no_destroy.encrypt(&cap.deriveKey(server.secret, 5));
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 5,
        .body = .{ .tag = .destroy, .data = .{ .destroy = .{ .iden = no_destroy_tok } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.PermissionDenied, resp.body.destroy.err);
    try testing.expect(!h.destroyed);

    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 6,
        .body = .{ .tag = .destroy, .data = .{ .destroy = .{ .iden = local } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.destroy.err);
    try testing.expect(h.destroyed);
    // The reply names the control block page so the caller can reclaim it.
    const returned = try cap.Cap.decrypt(&cap.deriveKey(server.secret, 5), resp.body.destroy.payload);
    try testing.expectEqual(cap.Cap.Type.mem, returned.tag);
    try testing.expectEqual(h.block, returned.target.shared.prefix);
    // Destroy unscheduled the identity and dropped its whole address space.
    try testing.expect(!h.scheduled);
    try testing.expect(!space.isMapped(mapped_at));
}

test "cap server schedules and unschedules an identity at a timeslice" {
    const a = std.testing.allocator;
    var space = Space.init(a);
    defer space.deinit();

    var buf: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    var secret: [32]u8 = @splat(13);
    var h = TestSpace{ .space = &space };
    var server = try cap.Server(mach.Thread).init(&secret, 5, &buf, h.handler());
    const q = try cap.serverPipe(&buf);
    const io = std.Io.failing;
    var resp: cap.Response = undefined;

    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 1,
        .body = .{ .tag = .whoami, .data = .{ .whoami = {} } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    const local = resp.body.whoami.cap;

    // A capability naming a timeslice, sealed for the server.
    const slice: cap.ComputeSlice = .{ .core = 2, .slice = .{ .phase = 3, .len = 10 } };
    const slice_cap: cap.Cap = .{ .target = .{ .time = .{ .slice = slice, .read = true, .write = true } }, .tag = .time };
    const slice_tok = slice_cap.encrypt(&cap.deriveKey(server.secret, 5));

    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 2,
        .body = .{ .tag = .sched_set, .data = .{ .sched_set = .{ .slice = slice_tok, .iden = local } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.sched_set.err);

    // Unschedule hands back a fresh capability to the same timeslice.
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 3,
        .body = .{ .tag = .sched_unset, .data = .{ .sched_unset = .{ .iden = local, .slice = slice_tok } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.OK, resp.body.sched_unset.err);
    const got = try cap.Cap.decrypt(&cap.deriveKey(server.secret, 5), resp.body.sched_unset.payload);
    try testing.expectEqual(cap.Cap.Type.time, got.tag);
    try testing.expectEqual(@as(u96, @bitCast(slice)), @as(u96, @bitCast(got.target.time.slice)));

    // It is no longer scheduled there.
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 4,
        .body = .{ .tag = .sched_unset, .data = .{ .sched_unset = .{ .iden = local, .slice = slice_tok } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(cap.WireError.NotScheduled, resp.body.sched_unset.err);
}

test "cap server drains a one-way notify off its own lane" {
    const a = std.testing.allocator;
    var space = Space.init(a);
    defer space.deinit();

    // The notify lane comes first; the request and reply lanes follow it.
    try testing.expectEqual(@as(usize, 0), cap.notify_lane);
    try testing.expectEqual(@as(usize, 1), cap.ask_base);

    var buf: [cap.Server(mach.Thread).pipe_config.size()]u8 align(4096) = @splat(0);
    var secret: [32]u8 = @splat(13);
    var h = TestSpace{ .space = &space };
    var server = try cap.Server(mach.Thread).init(&secret, 5, &buf, h.handler());
    const q = try cap.serverPipe(&buf);
    const io = std.Io.failing;

    // The notification is a small struct on its own lane, not a request.
    const note: cap.Notify = .{ .addr = 0xdead_beef, .num_waiter = 3 };
    try q.lane(cap.notify_lane).produce(io, std.mem.asBytes(&note));

    // A request behind it gives `serveOne` something to block on after it has
    // drained the notification.
    try q.lane(cap.ask_base).produce(io, std.mem.asBytes(&cap.Request{
        .req_id = 1,
        .body = .{ .tag = .whoami, .data = .{ .whoami = {} } },
    }));
    try server.serveOne(io);

    var resp: cap.Response = undefined;
    _ = try q.lane(cap.ask_base + 1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(@as(cap.Identity, 5), resp.body.whoami.id);
    try testing.expectEqual(@as(u64, 0xdead_beef), h.notified);
    try testing.expectEqual(@as(u32, 3), h.notified_waiter);
}

test "compute server hands out a time-slice capability per core" {
    var buf: [compute.Server.pipe_config.size()]u8 align(4096) = @splat(0);
    var h = TestCompute{};
    var server = try compute.Server.init(&buf, h.handler());
    const q = try compute.serverPipe(&buf);
    const io = std.Io.failing;
    var resp: compute.Response = undefined;

    // A request for compute comes back as a capability naming a core's slice.
    try q.lane(0).produce(io, std.mem.asBytes(&compute.Request{
        .req_id = 1,
        .body = .{ .tag = .alloc, .data = .{ .alloc = .{ .compute = 4 } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(@as(u64, 0), resp.body.alloc.err);
    const first = try cap.Cap.decrypt(&h.key, resp.body.alloc.payload);
    try testing.expectEqual(cap.Cap.Type.time, first.tag);
    try testing.expectEqual(@as(u32, 0), first.target.time.slice.core);

    // A second call is answered from another core.
    try q.lane(0).produce(io, std.mem.asBytes(&compute.Request{
        .req_id = 2,
        .body = .{ .tag = .alloc, .data = .{ .alloc = .{ .compute = 4 } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(1).consume(io, std.mem.asBytes(&resp));
    const second = try cap.Cap.decrypt(&h.key, resp.body.alloc.payload);
    try testing.expectEqual(@as(u32, 1), second.target.time.slice.core);

    // Free returns the capability to the handler.
    try q.lane(0).produce(io, std.mem.asBytes(&compute.Request{
        .req_id = 3,
        .body = .{ .tag = .free, .data = .{ .free = .{ .tok = resp.body.alloc.payload } } },
    }));
    try server.serveOne(io);
    _ = try q.lane(1).consume(io, std.mem.asBytes(&resp));
    try testing.expectEqual(@as(u64, 0), resp.body.alloc.err);
    try testing.expectEqual(@as(u32, 1), h.freed);
}

test "bytestream sink writes and source reads in order" {
    const bytestream = @import("bytestream.zig");
    const io = std.Io.Threaded.global_single_threaded.io();

    // Two views of one lane: the writer's and the reader's.
    var queue: [bytestream.pipe_config.size()]u8 align(4096) = @splat(0);
    const sink_pipe = try dev.Pipe.init(&queue, &bytestream.sink_lanes);
    const source_pipe = try dev.Pipe.init(&queue, &bytestream.source_lanes);
    var sink = bytestream.Sink.init(.{ .pipe = sink_pipe, .lane_offset = 0 });
    var source = bytestream.Source.init(.{ .pipe = source_pipe, .lane_offset = 0 });

    // A buffered write stays in the sink until it is flushed, and then lands
    // as one chunk; a direct write longer than one chunk is split.
    var writer = sink.writer(io);
    try writer.writeAll("hello ");
    try writer.writeAll("world");
    try std.testing.expectEqual(@as(?usize, null), source_pipe.lane(0).peek());
    try writer.flush();
    try std.testing.expectEqual(@as(?usize, 11), source_pipe.lane(0).peek());
    var long: [bytestream.max_chunk + 8]u8 = @splat('x');
    try sink.write(io, &long);

    // The reader reconstructs the bytes in order, a chunk at a time.
    var storage: [11 + bytestream.max_chunk + 8]u8 = undefined;
    var out = std.Io.Writer.fixed(&storage);
    var reader = source.reader(io);
    const total = 11 + long.len;
    while (out.end < total) _ = try reader.stream(&out, .unlimited);
    try std.testing.expectEqualStrings("hello world", storage[0..11]);
    try std.testing.expectEqualStrings(&long, storage[11..total]);
}

test "bytestream reader buffers a short read and drains it next" {
    const bytestream = @import("bytestream.zig");
    const io = std.Io.Threaded.global_single_threaded.io();

    var queue: [bytestream.pipe_config.size()]u8 align(4096) = @splat(0);
    const sink_pipe = try dev.Pipe.init(&queue, &bytestream.sink_lanes);
    const source_pipe = try dev.Pipe.init(&queue, &bytestream.source_lanes);
    var sink = bytestream.Sink.init(.{ .pipe = sink_pipe, .lane_offset = 0 });
    var source = bytestream.Source.init(.{ .pipe = source_pipe, .lane_offset = 0 });

    try sink.write(io, "abcdef");
    var reader = source.reader(io);

    // A three-byte read consumes the six-byte chunk but hands back only three
    // bytes; the rest stays buffered for the next read.
    var first: [3]u8 = undefined;
    {
        var w = std.Io.Writer.fixed(&first);
        _ = try reader.stream(&w, .limited(3));
    }
    try std.testing.expectEqualStrings("abc", &first);

    var second: [3]u8 = undefined;
    {
        var w = std.Io.Writer.fixed(&second);
        _ = try reader.stream(&w, .limited(3));
    }
    try std.testing.expectEqualStrings("def", &second);
}

test "health client pings and the server pongs" {
    const io = std.Io.failing;

    // Both ends view the same queue memory, so the pings and pongs meet.
    var queue: [health.pipe_size]u8 align(4096) = @splat(0);
    var timer: dev.Timer = .{ .woke_at_nanos = 0, .until_nanos = 0 };
    var client = try health.Node.init(.client, &queue, &timer);
    var server = try health.Node.init(.server, &queue, null);

    // Both ends describe the same lanes, from opposite sides.
    try testing.expectEqual(health.pipe_size, health.client_config.size());
    try testing.expectEqual(health.pipe_size, health.server_config.size());

    // A heartbeat goes out without waiting, and the timer carries its deadline
    // so the environment can see one is outstanding.
    try client.sendPing(io);
    try testing.expect(client.pending());
    try testing.expect(timer.until_nanos != 0);
    try testing.expectEqual(timer.until_nanos, client.deadline());
    // A second heartbeat would make the pong's challenge ambiguous.
    try testing.expectError(error.HeartbeatInFlight, client.sendPing(io));

    // The server echoes the challenge, and the client takes the pong.
    try server.serveOne(io);
    try testing.expectEqual(@as(u64, 1), server.answered);
    try client.waitPong(io);
    try testing.expect(!client.pending());
    try testing.expectEqual(@as(u64, 0), timer.until_nanos);
}

test "health drops a stale pong and skips a heartbeat" {
    const io = std.Io.failing;

    var queue: [health.pipe_size]u8 align(4096) = @splat(0);
    var timer: dev.Timer = .{ .woke_at_nanos = 0, .until_nanos = 0 };
    var client = try health.Node.init(.client, &queue, &timer);
    var server = try health.Node.init(.server, &queue, null);

    // The first heartbeat is answered, but the client never waits for it: it
    // skips the acknowledgement, leaving the pong in the lane.
    try client.sendPing(io);
    try server.serveOne(io);
    client.skipNext();
    try testing.expect(!client.pending());
    try testing.expectEqual(@as(u64, 0), timer.until_nanos);

    // The second heartbeat is answered behind the first's stale pong. Waiting
    // for the second drops the first's pong instead of taking it.
    try client.sendPing(io);
    try server.serveOne(io);
    try testing.expectEqual(@as(u64, 2), server.answered);
    try client.waitPong(io);
    try testing.expect(!client.pending());
    try testing.expectEqual(@as(?usize, null), client.pipe.lane(1).peek());

    // With nothing in flight there is nothing to skip, and waiting for a pong
    // is an error rather than a wait.
    client.skipNext();
    try testing.expectError(error.NoPing, client.waitPong(io));
}

test "health times out when the peer does not answer" {
    const io = std.Io.Threaded.global_single_threaded.io();

    var queue: [health.pipe_size]u8 align(4096) = @splat(0);
    var timer: dev.Timer = .{ .woke_at_nanos = 0, .until_nanos = 0 };
    var client = try health.Node.init(.client, &queue, &timer);

    // A zero timeout means the client will not wait at all: the heartbeat is
    // abandoned and the deadline is cleared.
    client.ack_nanos = 0;
    try client.sendPing(io);
    try testing.expectError(error.Timeout, client.waitPong(io));
    try testing.expect(!client.pending());
    try testing.expectEqual(@as(u64, 0), timer.until_nanos);

    // A real deadline: nothing answers, so the wait ends when the clock passes
    // the deadline. One millisecond keeps the test quick.
    client.ack_nanos = health.default_ack_nanos;
    try client.sendPing(io);
    try testing.expectError(error.Timeout, client.waitPong(io));
    try testing.expect(!client.pending());
    try testing.expectEqual(@as(u64, 0), timer.until_nanos);

    // The abandoned heartbeat is no longer in flight, so a new one can be sent.
    try client.sendPing(io);
    try testing.expect(client.pending());
}

test "mirror flips the lane directions and keeps the layout" {
    const mirrored = try health.client_config.mirror(testing.allocator);
    defer testing.allocator.free(mirrored.lanes);

    // The footprint is unchanged: the same buffers, seen from the other end.
    try testing.expectEqual(health.client_config.size(), mirrored.size());
    for (health.lanes.client, mirrored.lanes) |c, s| {
        try testing.expectEqual(c.size(), s.size());
        try testing.expectEqual(c.element, s.element);
        try testing.expect(c.direction != s.direction);
    }

    // health's hand-written server lanes are exactly the mirror, so the two ends
    // agree without anyone allocating at runtime.
    for (health.lanes.server, mirrored.lanes) |s, m| {
        try testing.expectEqual(s.direction, m.direction);
        try testing.expectEqual(s.log_size, m.log_size);
        try testing.expectEqual(s.element, m.element);
    }
}

test "the Asker appends the heartbeat lanes when health is enabled" {
    const plain = svc.AskProtocol(u64, u64, false);
    const beating = svc.AskProtocol(u64, u64, true);

    // Without health the pipe is the two protocol lanes, exactly as before.
    try testing.expectEqual(@as(usize, 2), plain.lane_count);
    try testing.expectEqual(@as(usize, plain.pipe_size), plain.client_config.size());
    try testing.expectEqual(plain.pipe_size, plain.Server.pipe_config.size());

    // With health the heartbeat lanes are appended to the protocol's, so the
    // protocol's lanes keep their indices and the heartbeat's start at
    // `health_lane_offset`.
    try testing.expectEqual(@as(usize, 6), beating.lane_count);
    try testing.expectEqual(@as(usize, 2), beating.health_lane_offset);
    try testing.expectEqual(beating.client_config.size(), beating.pipe_size);
    try testing.expectEqual(beating.pipe_size, beating.Server.pipe_config.size());
    try testing.expectEqual(dev.Pipe.size(&beating.client_lanes), beating.pipe_size);
    for (plain.client_lanes, beating.client_lanes[0..2]) |a, b| {
        try testing.expectEqual(a.direction, b.direction);
        try testing.expectEqual(a.log_size, b.log_size);
        try testing.expectEqual(a.element, b.element);
    }
    for (health.lanes.client, beating.client_lanes[2..6]) |a, b| {
        try testing.expectEqual(a.direction, b.direction);
        try testing.expectEqual(a.log_size, b.log_size);
        try testing.expectEqual(a.element, b.element);
    }
    for (health.lanes.server, beating.server_lanes[2..6]) |a, b| {
        try testing.expectEqual(a.direction, b.direction);
        try testing.expectEqual(a.log_size, b.log_size);
        try testing.expectEqual(a.element, b.element);
    }

    // The whole buffer is a valid six-lane pipe, and the heartbeat node views
    // its lanes from the appended index rather than from a separate buffer.
    var queue: [beating.pipe_size]u8 align(4096) = @splat(0);
    const pipe = try dev.Pipe.init(&queue, &beating.client_lanes);
    const hb = health.Node.initIn(.client, pipe, beating.health_lane_offset, null);
    try testing.expectEqual(@as(usize, 2), hb.lane_base);
}

test "the Asker skips the heartbeat when the client makes contact" {
    const proto = svc.AskProtocol(u64, u64, true);
    const io = std.Io.failing;
    var queue: [proto.pipe_size]u8 align(4096) = @splat(0);

    var client = try proto.Client.init(testing.allocator, &queue);
    defer client.deinit();
    var server = proto.Server.init(try dev.Pipe.init(&queue, &proto.server_lanes));

    // The heartbeat is reachable from the client and the server, each viewing
    // the appended region as its own pipe.
    const hb = client.heartbeat().?;
    try testing.expect(server.heartbeat() != null);
    try testing.expectEqual(@as(usize, 0), server.heartbeat().?.answered);

    // A heartbeat in flight is abandoned the moment the client sends a request:
    // there is no point checking on a server that just answered.
    hb.sendPing(io) catch unreachable;
    try testing.expect(hb.pending());
    const id = try client.submit(io, 7);
    try testing.expect(!hb.pending());
    try testing.expectEqual(@as(u64, 0), hb.deadline());

    // The server answers the heartbeat and the request in one serveOne.
    const Ctx = struct {
        fn handle(_: *anyopaque, req_id: u64, req: u64) ?u64 {
            _ = req_id;
            return req + 1;
        }
    };
    try server.serveOne(io, @ptrCast(@constCast(&Ctx)), Ctx.handle);
    try testing.expectEqual(@as(u64, 1), server.heartbeat().?.answered);

    // The answer to the abandoned heartbeat is waiting in the client's pong
    // lane. The reply's arrival is contact, so awaiting it drains that answer:
    // a long-lived client does not accumulate stale pongs.
    try testing.expect(hb.pongLane().peek() != null);
    try testing.expectEqual(@as(u64, 8), try client.await(io, id));
    try testing.expectEqual(@as(?usize, null), hb.pongLane().peek());
}

test "the Asker server answers a heartbeat on its own" {
    const proto = svc.AskProtocol(u64, u64, true);
    const io = std.Io.failing;
    var queue: [proto.pipe_size]u8 align(4096) = @splat(0);

    var client = try proto.Client.init(testing.allocator, &queue);
    defer client.deinit();
    var server = proto.Server.init(try dev.Pipe.init(&queue, &proto.server_lanes));

    // A dedicated heartbeat thread calls serveHealthOne directly, so a ping is
    // answered without a request arriving first.
    try client.heartbeat().?.sendPing(io);
    try server.serveHealthOne(io);
    try testing.expectEqual(@as(u64, 1), server.heartbeat().?.answered);
    try client.heartbeat().?.waitPong(io);
    try testing.expect(!client.heartbeat().?.pending());
}

test "random: distinct sources seed the pool and draws differ" {
    const io = std.Io.failing;
    var server: svc.Random256Server = .{};

    // One source's claim clamps its bucket below the threshold, so a single
    // source cannot seed the pool however many times it gives.
    try server.give(io, 1, @splat(0x5a), svc.Random256Server.seeded_bits);
    try testing.expectEqual(@as(u16, 255), server.total);

    // A second source in another bucket crosses it.
    try server.give(io, 2, @splat(0x6b), svc.Random256Server.seeded_bits);
    try testing.expect(server.total >= svc.Random256Server.seeded_bits);
    const first = try server.take(io, 1);
    const second = try server.take(io, 1);
    try testing.expect(!std.mem.eql(u8, &first, &second));
}

test "random: each lane buffers a page and maps the two directions" {
    const io = std.Io.failing;
    var queue: [random.pipe_size]u8 align(dev.Pipe.PAGE_BYTES) = @splat(0);
    const client_pipe = try dev.Pipe.init(&queue, &random.client_lanes);
    const server_pipe = try dev.Pipe.init(&queue, &random.server_lanes);

    var client = svc.Random256Client.init(.{ .pipe = client_pipe, .lane_offset = 0 });

    // The take lane (lane 0) is server to client.
    const posted: svc.Entropy256 = @splat(0x42);
    try server_pipe.lane(0).produce(io, &posted);
    try testing.expectEqual(@as(svc.Entropy256, @splat(0x42)), try client.take(io));

    // The give lane (lane 1) is client to server.
    try client.give(io, @splat(0x99));
    var got: svc.Entropy256 = undefined;
    _ = try server_pipe.lane(1).consume(io, &got);
    try testing.expectEqual(@as(svc.Entropy256, @splat(0x99)), got);

    // A page buffers `page / element` elements before the ring is full.
    const capacity = dev.Pipe.PAGE_BYTES / @sizeOf(svc.Entropy256);
    const e: svc.Entropy256 = @splat(7);
    var buffered: usize = 0;
    while (client_pipe.lane(1).tryProduce(&e)) : (buffered += 1) {}
    try testing.expectEqual(capacity, buffered);
}

test "random: a device draw is credited once under its reserved identity" {
    const io = std.Io.failing;
    var buf: [256]u8 = undefined;
    var seed: svc.Entropy256 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast(i + 1);
    const dtb = randomTestDtb(&buf, seed);

    var server: svc.Random256Server = .{};
    try server.fromDevice(io, svc.Random256Server.seeded_bits, .{ .rng_seed = dev.random.RngSeed.init(dtb) });
    try testing.expectEqual(@as(u16, 255), server.total);
    // The same device reading again does not buy a second bucket.
    try server.fromDevice(io, svc.Random256Server.seeded_bits, .{ .rng_seed = dev.random.RngSeed.init(dtb) });
    try testing.expectEqual(@as(u16, 255), server.total);
}

/// randomTestDtb writes a minimal DTB holding `/chosen/rng-seed = seed` into
/// `buf` and returns the slice written.
fn randomTestDtb(buf: []u8, seed: svc.Entropy256) []u8 {
    const off_struct: u32 = 40;
    const struct_len: u32 = 4 + 4 + 4 + 8 + 4 + 4 + 4 + 32 + 4 + 4 + 4;
    const off_strings: u32 = off_struct + struct_len;
    const strings = "rng-seed\x00";
    const total: u32 = off_strings + strings.len;

    const put = struct {
        fn word(b: []u8, off: u32, v: u32) void {
            std.mem.writeInt(u32, b[off..][0..4], v, .big);
        }
    };
    put.word(buf, 0, 0xd00d_feed);
    put.word(buf, 4, total);
    put.word(buf, 8, off_struct);
    put.word(buf, 12, off_strings);
    put.word(buf, 16, 0);
    put.word(buf, 20, 17);
    put.word(buf, 24, 16);
    put.word(buf, 28, 0);
    put.word(buf, 32, strings.len);
    put.word(buf, 36, struct_len);

    var o: u32 = off_struct;
    put.word(buf, o, 1);
    o += 4;
    buf[o] = 0;
    o += 4;
    put.word(buf, o, 1);
    o += 4;
    @memcpy(buf[o..][0..7], "chosen\x00");
    o += 8;
    put.word(buf, o, 3);
    o += 4;
    put.word(buf, o, 32);
    o += 4;
    put.word(buf, o, 0);
    o += 4;
    @memcpy(buf[o..][0..32], &seed);
    o += 32;
    put.word(buf, o, 2);
    o += 4;
    put.word(buf, o, 2);
    o += 4;
    put.word(buf, o, 9);
    o += 4;

    @memcpy(buf[off_strings..][0..strings.len], strings);
    return buf[0..total];
}

test {
    _ = @import("virtiofs.zig");
}
