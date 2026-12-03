//! AskProtocol is the generic request/response protocol spoken over a
//! `dev.Pipe`: a request goes out on lane 0, a response comes back on lane 1.
const std = @import("std");
const dev = @import("dnu/dev");
const health = @import("health.zig");

/// AskProtocol implements a request/response protocol: the client posts a `Request`
/// on lane 0 and blocks for the matching `Response` on lane 1, and the server
/// drains lane 0, runs a handler, and posts the reply on lane 1.
///
/// `enable_health` appends the heartbeat lanes to the same pipe, so one device
/// carries both the request/response exchange and a liveness check. The appended
/// lanes go after the protocol's own, so lane 0 and lane 1 keep their meaning and
/// the heartbeat starts at `health_lane_offset`.
pub fn AskProtocol(Req: type, Resp: type, comptime enable_health: bool) type {
    return struct {
        /// Request is a posted request: the id the reply carries and the body,
        /// which owns its own tag (see `WireUnion`).
        pub const Request = extern struct {
            req_id: u64,
            body: Req,
        };
        pub const Response = extern struct {
            req_id: u64,
            body: Resp,
        };

        /// lane_log_size is the base-2 log of a lane's buffer: 4 KiB each, which
        /// holds any request or response this protocol carries.
        pub const lane_log_size = 12;

        /// health_enabled says whether this pipe carries the heartbeat lanes.
        pub const health_enabled = enable_health;

        /// base_lanes are the protocol's own two lanes, from each end's point of
        /// view: requests out on lane 0 and responses back on lane 1.
        pub const base_client_lanes: [2]dev.Pipe.LaneSpec = .{
            .{ .direction = .producer, .log_size = lane_log_size, .element = @intCast(@sizeOf(Request)) },
            .{ .direction = .consumer, .log_size = lane_log_size, .element = @intCast(@sizeOf(Response)) },
        };
        pub const base_server_lanes: [2]dev.Pipe.LaneSpec = .{
            .{ .direction = .consumer, .log_size = lane_log_size, .element = @intCast(@sizeOf(Request)) },
            .{ .direction = .producer, .log_size = lane_log_size, .element = @intCast(@sizeOf(Response)) },
        };

        /// lane_count is how many lanes the pipe has: the protocol's two, plus
        /// the heartbeat's four when health is enabled.
        pub const lane_count = if (enable_health) 6 else 2;

        /// client_lanes and server_lanes describe the same lanes from opposite
        /// ends. The heartbeat's lanes are appended, so the protocol's lanes keep
        /// their indices and the heartbeat starts at `health_lane_offset`.
        pub const client_lanes: [lane_count]dev.Pipe.LaneSpec = if (enable_health)
            base_client_lanes ++ health.lanes.client
        else
            base_client_lanes;
        pub const server_lanes: [lane_count]dev.Pipe.LaneSpec = if (enable_health)
            base_server_lanes ++ health.lanes.server
        else
            base_server_lanes;

        /// health_lane_offset is where the appended heartbeat lanes start in the
        /// lane list: the protocol's own lane count. The heartbeat's regions are
        /// packed into the same pipe as the protocol's, so a heartbeat node views
        /// them from this index rather than from a separate buffer.
        pub const health_lane_offset = base_client_lanes.len;
        /// client_config and server_config describe the queue memory each end
        /// needs. The two have the same footprint; only the lane directions are
        /// mirrored.
        pub const client_config = dev.Pipe.Config{ .lanes = &client_lanes };
        pub const server_config = dev.Pipe.Config{ .lanes = &server_lanes };

        /// pipe_size is the queue memory one pipe needs; both ends have the same
        /// footprint because they describe the same lanes.
        pub const pipe_size = client_config.size();

        /// Error is what a client call can report: the pipe's cancelation,
        /// size, and construction errors, an `await` for an id that is not
        /// outstanding, and the in-flight table's allocation failure.
        pub const Error = dev.Pipe.IoError || dev.Pipe.InitError || error{ UnknownRequest, OutOfMemory };

        /// FixedClient bounds the number of outstanding requests and makes the
        /// client shareable: the in-flight table is built in a fixed buffer it
        /// owns, and a submitter parks on a wait queue while every slot is
        /// taken.
        pub fn FixedClient(comptime in_flight: usize) type {
            return struct {
                const Self = @This();

                /// pipe_config describes the queue memory this client's pipe
                /// needs.
                pub const pipe_config = client_config;

                /// pipe is the client's view of the queue memory. It is kept even
                /// while the in-flight table is unbound, so `wakeWord` can
                /// answer before the first request.
                pipe: dev.Pipe = undefined,
                /// base is the index of the request lane in the pipe; the reply
                /// lane is the next one.
                base: usize = 0,
                /// table_mem backs the in-flight table, which is bound on first
                /// use. Its allocator points into this field, so binding it in
                /// `init` would capture a temporary's address and force `init`
                /// to take `self` by pointer; binding it from `clientNow` runs
                /// once `self` is where the caller put it.
                table_mem: [tableBytes(in_flight)]u8 align(@alignOf(u64)) = undefined,
                alloc: std.heap.FixedBufferAllocator = undefined,
                client: ?Client = null,
                /// lock serializes the client: lane 0 is single-producer and
                /// lane 1 single-consumer, and both `submit` and `await` touch
                /// the in-flight table.
                lock: std.Io.Mutex = .init,
                /// room is the wait queue of submitters parked because all
                /// `in_flight` slots are taken. `await` signals it when a slot
                /// frees.
                room: std.Io.Condition = .init,

                /// tableBytes is the buffer the in-flight table needs for
                /// `n` entries.
                ///
                /// `std.hash_map` sizes a table to the next power of two above
                /// `n * 100 / default_max_load_percentage` (at least eight
                /// buckets), and on the first insert allocates it as a single
                /// block: a three-word header, one metadata byte per bucket,
                /// then the keys and values. Sizing the buffer for exactly that
                /// capacity lets `ensureTotalCapacity` succeed once, at init,
                /// and guarantees that no later insert can grow, rehash, or
                /// move the table; the `in_flight` bound in `submit` is what
                /// keeps the table within it.
                fn tableBytes(comptime n: usize) usize {
                    // `hash_map` never makes a table smaller than eight buckets,
                    // so a single in-flight request still costs that much.
                    const wanted: usize = n * 100 / std.hash_map.default_max_load_percentage + 1;
                    const buckets: usize = @max(8, std.math.ceilPowerOfTwo(usize, wanted) catch unreachable);
                    // The block is a three-word header, one metadata byte per
                    // bucket, then the keys and values, rounded up to the
                    // largest of their alignments.
                    return 3 * @sizeOf(usize) +
                        buckets * (1 + @sizeOf(u64) + @sizeOf(?Resp)) +
                        @alignOf(?Resp);
                }

                /// init returns a client for the queue memory at `queue_mem`,
                /// which must be exactly `pipe_size` bytes.
                pub fn init(queue_mem: []const u8) Error!Self {
                    return initOn(try dev.Pipe.init(queue_mem, &client_lanes), 0);
                }

                /// initOn returns a client for a pipe the caller made, viewing
                /// this protocol's request and reply lanes at `base`.
                pub fn initOn(pipe: dev.Pipe, base: usize) Error!Self {
                    return .{ .pipe = pipe, .base = base };
                }

                /// clientNow binds the fixed allocator to `table_mem` on first
                /// use and returns the client built over it.
                fn clientNow(self: *Self) Error!*Client {
                    if (self.client == null) {
                        self.alloc = .init(&self.table_mem);
                        self.client = try Client.initCapacityOn(self.alloc.allocator(), self.pipe, self.base, in_flight);
                    }
                    return if (self.client) |*c| c else unreachable;
                }

                /// service returns the type-erased interface for this client.
                pub fn service(self: *Self) Service {
                    return .init(Self, self, .{
                        .submit = submit,
                        .await = await,
                        .forget = forget,
                        .wakeWord = wakeWord,
                        .tryAwait = tryAwait,
                        .deinit = deinitThrough,
                    });
                }

                fn deinitThrough(self: *Self, io: std.Io) void {
                    _ = io;
                    self.deinit();
                }

                /// deinit releases the in-flight table; its memory is owned by
                /// `self` and simply goes away.
                pub fn deinit(self: *Self) void {
                    if (self.client) |*c| c.deinit();
                }

                /// submit posts `req` tagged with `tag` and returns its id,
                /// parking while every slot is taken.
                pub fn submit(self: *Self, io: std.Io, req: Req) Error!u64 {
                    self.lock.lockUncancelable(io);
                    defer self.lock.unlock(io);
                    const client = try self.clientNow();
                    while (client.in_flight.count() >= in_flight) try self.room.wait(io, &self.lock);
                    return client.submit(io, req) catch |err| {
                        // The failed submit may have freed its slot; wake a
                        // parked submitter instead of letting it sleep on.
                        self.room.signal(io);
                        return err;
                    };
                }

                /// await blocks for the reply to `id` and frees its slot.
                pub fn await(self: *Self, io: std.Io, id: u64) Error!Resp {
                    self.lock.lockUncancelable(io);
                    defer self.lock.unlock(io);
                    const resp = try (try self.clientNow()).await(io, id);
                    // The entry is gone, so a slot is free: let one parked
                    // submitter through.
                    self.room.signal(io);
                    return resp;
                }

                /// tryAwait returns the reply to `id` if it has already
                /// arrived, and null otherwise, without blocking.
                pub fn tryAwait(self: *Self, id: u64) ?Resp {
                    if (self.client) |*c| return c.tryAwait(id);
                    return null;
                }

                /// send posts `req` and blocks for its reply.
                pub fn send(self: *Self, io: std.Io, req: Req) Error!Resp {
                    return self.await(io, try self.submit(io, req));
                }

                /// forget drops `id` from the in-flight table without waiting.
                /// Use it only for a request whose reply will never come.
                pub fn forget(self: *Self, id: u64) void {
                    if (self.client) |*c| c.forget(id);
                }

                /// wakeWord is the reply lane's head cursor.
                pub fn wakeWord(self: *Self) *const u64 {
                    return self.pipe.lane(self.base + 1).head;
                }

                /// outstanding is the number of requests submitted and not yet
                /// awaited.
                pub fn outstanding(self: Self) usize {
                    return if (self.client) |c| c.in_flight.count() else 0;
                }

                /// heartbeat returns the heartbeat node over the appended lanes,
                /// or null when health is disabled. It binds the in-flight table
                /// first, as a request would.
                pub fn heartbeat(self: *Self) Error!?*health.Node {
                    return (try self.clientNow()).heartbeat();
                }
            };
        }

        /// Client is the untrusted side: it owns the guest ends of both lanes
        /// and matches replies to requests by id, so the server may answer
        /// requests in any order.
        pub const Client = struct {
            /// pipe_config describes the queue memory this client's pipe needs.
            pub const pipe_config = client_config;

            req_counter: u64 = 0,
            trusted: std.mem.Allocator,
            pipe: dev.Pipe,
            /// base is the index of the request lane in the pipe; the reply lane
            /// is the next one. It is non-zero when the pipe carries lanes the
            /// protocol does not own ahead of its own.
            base: usize = 0,
            /// in_flight maps every posted request to its reply. A key with a
            /// null value is still outstanding; a key with a value holds a
            /// reply that arrived out of order, waiting for its `await`.
            in_flight: std.AutoHashMap(u64, ?Resp),
            /// health, when enabled, is the heartbeat node over the appended
            /// lanes, on the client side of them. Every request or reply skips
            /// its next heartbeat, so a client that is already talking to the
            /// server does not also ping it. It starts without a timer; give it
            /// one through `heartbeat()` if the deadline should be published to
            /// a device.
            health: ?health.Node = null,

            /// init builds a client over the queue memory at `queue_mem`, which
            /// must be exactly `pipe_size` bytes.
            pub fn init(trusted: std.mem.Allocator, queue_mem: []const u8) Error!Client {
                return initOn(trusted, try dev.Pipe.init(queue_mem, &client_lanes), 0);
            }

            /// initOn builds a client over a pipe the caller made, viewing this
            /// protocol's request and reply lanes at `base`. Use it when the
            /// pipe carries other lanes before this protocol's.
            pub fn initOn(trusted: std.mem.Allocator, pipe: dev.Pipe, base: usize) Error!Client {
                var self = Client{
                    .trusted = trusted,
                    .pipe = pipe,
                    .base = base,
                    .in_flight = std.AutoHashMap(u64, ?Resp).init(trusted),
                };
                if (enable_health) self.health = health.Node.initIn(.client, pipe, base + health_lane_offset, null);
                return self;
            }

            /// heartbeat returns the heartbeat client over the appended lanes, or
            /// null when health is disabled. Send a heartbeat through it and the
            /// next contact skips it; a heartbeat already in flight is skipped as
            /// soon as this client makes contact.
            pub fn heartbeat(self: *Client) ?*health.Node {
                if (self.health) |*hb| return hb;
                return null;
            }

            /// skipHealth abandons the heartbeat in flight and drains the pong
            /// lane, so a heartbeat is only ever sent when the client has been
            /// quiet and the answers to skipped heartbeats do not pile up. It is
            /// called after every contact.
            fn skipHealth(self: *Client, io: std.Io) void {
                const hb = if (self.health) |*h| h else return;
                hb.skipNext();
                // With nothing in flight, waitPong does not wait: it drains the
                // lane of pongs left by heartbeats skipped earlier.
                hb.waitPong(io) catch {};
            }

            /// service returns the type-erased interface for this client.
            pub fn service(self: *Client) Service {
                return .init(Client, self, .{
                    .submit = submit,
                    .await = await,
                    .forget = forget,
                    .wakeWord = wakeWord,
                    .tryAwait = tryAwait,
                    .deinit = deinitThrough,
                });
            }

            fn deinitThrough(self: *Client, io: std.Io) void {
                _ = io;
                self.deinit();
            }

            /// initCapacity is `init` with the in-flight table sized up front
            /// for `capacity` outstanding requests. Every insert then fits in
            /// the existing allocation, so the table never grows (and its
            /// entries never move) while requests are in flight.
            pub fn initCapacity(trusted: std.mem.Allocator, queue_mem: []const u8, capacity: usize) Error!Client {
                var self = try Client.init(trusted, queue_mem);
                errdefer self.deinit();
                try self.in_flight.ensureTotalCapacity(@intCast(capacity));
                return self;
            }

            /// initCapacityOn is `initOn` with the in-flight table sized up front.
            pub fn initCapacityOn(trusted: std.mem.Allocator, pipe: dev.Pipe, base: usize, capacity: usize) Error!Client {
                var self = try Client.initOn(trusted, pipe, base);
                errdefer self.deinit();
                try self.in_flight.ensureTotalCapacity(@intCast(capacity));
                return self;
            }

            /// deinit releases the in-flight table. Outstanding requests are
            /// abandoned; their replies, if they arrive, are dropped.
            pub fn deinit(self: *Client) void {
                self.in_flight.deinit();
            }

            /// submit posts `req` tagged with `tag` without waiting and returns
            /// the request id to pass to `await`.
            pub fn submit(self: *Client, io: std.Io, req: Req) Error!u64 {
                const id = self.next_id();
                try self.in_flight.put(id, null);
                errdefer _ = self.in_flight.remove(id);
                const request = Request{ .req_id = id, .body = req };
                try self.pipe.lane(self.base).produce(io, std.mem.asBytes(&request));
                // Contact: the server is evidently there, so the heartbeat is
                // noise until the client falls quiet again.
                self.skipHealth(io);
                return id;
            }

            /// await blocks until the reply to `id` arrives, filing replies for
            /// other requests as they come. Because unmatched replies are kept
            /// in `in_flight`, requests need not be answered in order.
            pub fn await(self: *Client, io: std.Io, id: u64) Error!Resp {
                while (true) {
                    if (self.in_flight.getPtr(id)) |entry| {
                        if (entry.*) |body| {
                            _ = self.in_flight.remove(id);
                            return body;
                        }
                    } else return error.UnknownRequest;
                    try self.receive(io);
                }
            }

            /// tryAwait returns the reply to `id` if it has already arrived,
            /// and null otherwise, without blocking. It files any other replies
            /// it drains on the way.
            pub fn tryAwait(self: *Client, id: u64) ?Resp {
                if (self.in_flight.getPtr(id)) |entry| {
                    if (entry.*) |body| {
                        _ = self.in_flight.remove(id);
                        return body;
                    }
                } else return null;
                var response: Response = undefined;
                while (self.pipe.lane(self.base + 1).tryConsume(std.mem.asBytes(&response)) != null) {
                    if (self.in_flight.getPtr(response.req_id)) |entry| entry.* = response.body;
                    if (self.in_flight.getPtr(id)) |entry| {
                        if (entry.*) |body| {
                            _ = self.in_flight.remove(id);
                            return body;
                        }
                    }
                }
                return null;
            }

            /// send posts `req` and blocks for its reply: `submit` then
            /// `await`. Use `submit`/`await` directly to keep several requests
            /// in flight at once.
            pub fn send(self: *Client, io: std.Io, req: Req) Error!Resp {
                return self.await(io, try self.submit(io, req));
            }

            /// forget drops `id` from the in-flight table without waiting. Use
            /// it only for a request whose reply will never come: a reply that
            /// arrives anyway is dropped by `receive`.
            pub fn forget(self: *Client, id: u64) void {
                _ = self.in_flight.remove(id);
            }

            /// wakeWord is the reply lane's head cursor: the word that changes
            /// when a reply arrives. A caller that must wait for a reply and for
            /// something else at once watches this word with the other.
            pub fn wakeWord(self: *Client) *const u64 {
                return self.pipe.lane(self.base + 1).head;
            }

            /// receive consumes one reply and files it under its request id.
            fn receive(self: *Client, io: std.Io) dev.Pipe.IoError!void {
                var response: Response = undefined;
                _ = try self.pipe.lane(self.base + 1).consume(io, std.mem.asBytes(&response));
                // Contact: a reply arrived, so a heartbeat is noise.
                self.skipHealth(io);
                if (self.in_flight.getPtr(response.req_id)) |entry| entry.* = response.body;
            }

            fn next_id(self: *Client) u64 {
                self.req_counter += 1;
                return self.req_counter;
            }
        };

        /// Service is the API the protocol provides to its callers: the
        /// request/response exchange without the transport. A service client
        /// holds one of these, so it does not care whether the pipe is driven
        /// by a dynamically sized `Client` or a bounded `FixedClient`.
        ///
        /// The transport is described by its parts rather than by one blocking
        /// call, so a caller can post a request and then wait for its reply and
        /// for a word of its own at the same time (`wakeWord` names the word
        /// that changes when a reply arrives), and can drop a request whose
        /// answer it no longer wants (`forget`).
        pub const Service = struct {
            /// VTable is the interface a client of type `T` implements.
            pub fn VTable(comptime T: type) type {
                return struct {
                    submit: *const fn (ctx: *T, io: std.Io, req: Req) Error!u64,
                    await: *const fn (ctx: *T, io: std.Io, id: u64) Error!Resp,
                    tryAwait: *const fn (ctx: *T, id: u64) ?Resp,
                    forget: *const fn (ctx: *T, id: u64) void,
                    wakeWord: *const fn (ctx: *T) *const u64,
                    deinit: *const fn (ctx: *T, io: std.Io) void,
                };
            }

            /// vtable is the erased form: the same calls with the client as an
            /// untyped pointer, so every client type shares one `Service`.
            vtable: VTable(anyopaque),
            userdata: *anyopaque,

            /// init erases a concrete client's vtable. Calls go to `ctx`, which
            /// must outlive the service and keep its address.
            pub fn init(comptime T: type, ctx: *T, vtable: VTable(T)) Service {
                return .{
                    .userdata = ctx,
                    .vtable = .{
                        .submit = @ptrCast(vtable.submit),
                        .await = @ptrCast(vtable.await),
                        .tryAwait = @ptrCast(vtable.tryAwait),
                        .forget = @ptrCast(vtable.forget),
                        .wakeWord = @ptrCast(vtable.wakeWord),
                        .deinit = @ptrCast(vtable.deinit),
                    },
                };
            }

            /// ask posts `req` and blocks for its reply.
            pub fn ask(self: Service, io: std.Io, req: Req) Error!Resp {
                return self.vtable.await(self.userdata, io, try self.vtable.submit(self.userdata, io, req));
            }

            /// submit posts `req` and returns its id without waiting for the
            /// reply.
            pub fn submit(self: Service, io: std.Io, req: Req) Error!u64 {
                return self.vtable.submit(self.userdata, io, req);
            }

            /// await blocks for the reply to `id`.
            pub fn await(self: Service, io: std.Io, id: u64) Error!Resp {
                return self.vtable.await(self.userdata, io, id);
            }

            /// tryAwait returns the reply to `id` if it has already arrived,
            /// and null otherwise.
            pub fn tryAwait(self: Service, id: u64) ?Resp {
                return self.vtable.tryAwait(self.userdata, id);
            }

            /// forget drops `id` without waiting for its reply.
            pub fn forget(self: Service, id: u64) void {
                self.vtable.forget(self.userdata, id);
            }

            /// wakeWord is the word that changes when a reply arrives.
            pub fn wakeWord(self: Service) *const u64 {
                return self.vtable.wakeWord(self.userdata);
            }

            /// deinit releases the client behind the service.
            pub fn deinit(self: Service, io: std.Io) void {
                self.vtable.deinit(self.userdata, io);
            }
        };

        /// Handler runs on the trusted side. `ctx` is whatever the server gave
        /// `Server.init`, `req_id` is the request being answered, and `req` is
        /// the body, tag included.
        ///
        /// A handler returns null when the answer is not ready yet: it then
        /// posts the reply itself with `Server.reply`, either from another
        /// thread or when its own clock says so.
        pub const Handler = *const fn (ctx: *anyopaque, req_id: u64, req: Req) ?Resp;

        /// Server is the trusted side: it owns the guest ends of both lanes
        /// from its (opposite) point of view, and serializes access to them so
        /// several threads may serve requests at once.
        pub const Server = struct {
            /// pipe_config describes the queue memory this server's pipe needs.
            pub const pipe_config = server_config;

            pipe: dev.Pipe,
            /// base is the index of the request lane in the pipe; the reply lane
            /// is the next one. It is non-zero when the pipe carries lanes the
            /// protocol does not own ahead of its own.
            base: usize = 0,
            /// rx serializes the request lane's single consumer, so only one
            /// thread is ever waiting on (or taking) a request.
            rx: std.Io.Mutex = .init,
            /// tx serializes the reply lane's single producer.
            ///
            /// It is deliberately not the same lock as `rx`: a thread parked in
            /// `consume` would otherwise hold the lock while waiting, and a
            /// thread that had already finished its handler could never post its
            /// reply.
            tx: std.Io.Mutex = .init,
            /// health, when enabled, answers the heartbeat lanes appended to the
            /// pipe, on the server side of them. The Asker's convention is that
            /// the client checks and the server answers, so this node serves.
            health: ?health.Node = null,

            pub fn init(pipe: dev.Pipe) Server {
                return initOn(pipe, 0);
            }

            /// initOn is `init` for a pipe whose request and reply lanes sit at
            /// `base` rather than at the start.
            pub fn initOn(pipe: dev.Pipe, base: usize) Server {
                var self = Server{ .pipe = pipe, .base = base };
                if (enable_health) {
                    // The heartbeat's regions are packed into the same pipe as
                    // the protocol's, so the node views them from their lane
                    // index rather than from a separate buffer.
                    self.health = health.Node.initIn(.server, pipe, base + health_lane_offset, null);
                }
                return self;
            }

            /// heartbeat returns the heartbeat server over the appended lanes, or
            /// null when health is disabled. A server that only serves requests
            /// still answers heartbeats between them; a caller that needs prompt
            /// answers runs `serveHealthOne` on its own thread.
            pub fn heartbeat(self: *Server) ?*health.Node {
                if (self.health) |*hb| return hb;
                return null;
            }

            /// serveHealthOne answers one heartbeat, blocking until a ping
            /// arrives. `serveOne` answers heartbeats only between requests, so a
            /// dedicated thread calls this to answer while the server is idle.
            pub fn serveHealthOne(self: *Server, io: std.Io) dev.Pipe.IoError!void {
                const hb = self.heartbeat() orelse return;
                try hb.serveOne(io);
            }

            /// serveOne takes one request, runs `handler` on it without holding
            /// a lock, and posts the result. `ctx` is handed to the handler, so
            /// the server itself needs no context and stays copyable.
            ///
            /// A heartbeat that is already waiting is answered first, so a client
            /// that pings while requests are being served is answered promptly.
            pub fn serveOne(self: *Server, io: std.Io, ctx: *anyopaque, handler: Handler) dev.Pipe.IoError!void {
                if (self.heartbeat()) |hb| _ = hb.tryServeOne(io);
                var request: Request = undefined;
                {
                    try self.rx.lock(io);
                    defer self.rx.unlock(io);
                    _ = try self.pipe.lane(self.base).consume(io, std.mem.asBytes(&request));
                }

                // The callback runs unlocked: it may block or take as long as
                // it likes without stopping other threads from serving.
                const body = handler(ctx, request.req_id, request.body) orelse return;
                try self.reply(io, request.req_id, body);
            }

            /// tryServeOne is `serveOne` without blocking: it serves one
            /// request if one is already posted and returns false otherwise.
            /// It is what a server whose peer is in another address space (a
            /// QEMU guest) uses, since the pipe's `wait`/`wake` are
            /// intra-process and cannot signal across the boundary.
            pub fn tryServeOne(self: *Server, io: std.Io, ctx: *anyopaque, handler: Handler) dev.Pipe.IoError!bool {
                if (self.heartbeat()) |hb| _ = hb.tryServeOne(io);
                var request: Request = undefined;
                {
                    try self.rx.lock(io);
                    defer self.rx.unlock(io);
                    const lane = self.pipe.lane(self.base);
                    if (lane.peek() == null) return false;
                    _ = lane.tryConsume(std.mem.asBytes(&request)) orelse return false;
                }
                const body = handler(ctx, request.req_id, request.body) orelse return true;
                try self.reply(io, request.req_id, body);
                return true;
            }

            /// reply posts a response for `req_id`. A handler that answered
            /// later calls it once it knows the answer.
            ///
            /// Posting is not a cancelation point: a response that was computed
            /// is always sent.
            pub fn reply(self: *Server, io: std.Io, req_id: u64, body: Resp) dev.Pipe.IoError!void {
                self.tx.lockUncancelable(io);
                defer self.tx.unlock(io);
                const response = Response{ .req_id = req_id, .body = body };
                try self.pipe.lane(self.base + 1).produce(io, std.mem.asBytes(&response));
            }
        };
    };
}
