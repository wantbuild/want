//! watch is the many-address watch service: a two-lane streaming protocol for
//! registering more watched words than fit in the faayn `await` syscall, plus a
//! control pair the caller uses to lend the kernel memory for watch state.
//!
//! Data lanes:
//!   * lane 0 carries a `Register` client-to-server: a one-shot `watch`, a
//!     level-triggered `subscribe`, or an `unsubscribe`.
//!   * lane 1 carries a `WatchAny` back when the server sees it change.
//! Neither direction waits for the other: a lane buffers a page of messages and
//! the server reports a fired watch through `fire` rather than waiting for the
//! client to re-arm.
//!
//! Control lanes:
//!   * lane 2 carries a `Control` request client-to-server (`give`/`take`).
//!   * lane 3 carries the `Reply` server-to-client.
//! They are a separate pair so a synchronous `give`/`take` reply can never be
//! mistaken for a fired watch.
//!
//! This is the escape hatch for a program that needs more watches than a single
//! syscall accepts: it registers each watch with `watch`, then parks on `await`
//! instead of re-arming a syscall-sized batch. The kernel never allocates watch
//! state on its own; the caller lends it memory with `give` and reclaims it
//! with `take`. `notify` is the matching wake primitive.

const std = @import("std");
const dev = @import("dnu/dev");
const faayn = @import("faayn");
const cap = @import("cap.zig");

/// WatchAny is the width-erased watch that travels on the fire lane and inside
/// a register.
pub const WatchAny = faayn.WatchAny;

/// RegisterKind says how a `Register` treats the watch.
pub const RegisterKind = enum(u8) {
    /// watch is one-shot: the server fires it once and drops it.
    watch,
    /// subscribe is level-triggered: the server keeps firing it while the
    /// value differs from the belief, until `unsubscribe`.
    subscribe,
    /// unsubscribe removes a level-triggered watch.
    unsubscribe,
    /// A tag the peer invented: the server rejects it.
    _,
};

/// Register is one message on the watch lane: a kind and the watch it acts on.
pub const Register = extern struct {
    kind: RegisterKind = .watch,
    w: WatchAny = std.mem.zeroes(WatchAny),
};

/// element_bytes is the size of one fire-lane element: one watch.
pub const element_bytes: usize = @sizeOf(WatchAny);
/// register_bytes is the size of one watch-lane element: a tagged register.
pub const register_bytes: usize = @sizeOf(Register);

/// ControlTag says which control operation a `Control` asks for.
pub const ControlTag = enum(u8) {
    /// give lends the kernel a memory capability for watch state.
    give,
    /// take reclaims `pages` and returns the memory that was freed.
    take,
    /// reset clears the whole watch store, so a later `take` always succeeds.
    reset,
    /// A tag the peer invented: the server rejects it rather than trapping.
    _,
};

/// Control is one request on the control lane: a `give` names the memory
/// capability to lend, a `take` names how many pages to reclaim.
pub const Control = extern struct {
    tag: ControlTag = .give,
    /// mem is the capability `give` hands over.
    mem: cap.Cap.Token = @splat(0),
    /// pages is how many pages `take` asks back.
    pages: u32 = 0,
};

/// ReplyTag says which control operation a `Reply` answers.
pub const ReplyTag = enum(u8) {
    /// gave answers `give`; `count` is the total watch capacity.
    gave,
    /// took answers `take`; `mem` names the reclaimed memory.
    took,
    /// reset answers `reset`.
    reset,
    /// A tag the peer invented: the client rejects it.
    _,
};

/// Reply is one response on the control-reply lane.
pub const Reply = extern struct {
    tag: ReplyTag = .gave,
    /// count is the total number of watches the kernel can now hold.
    count: u64 = 0,
    /// mem is the capability for the memory `take` freed.
    mem: cap.Cap.Token = @splat(0),
    /// err is the wire status; OK when the operation succeeded.
    err: cap.WireError = .OK,
};

/// lane_log_size is the base-2 log of each lane's buffer: one page.
const lane_log_size: u6 = 12;

/// The data lanes come first, then the control pair.
const watch_lane: usize = 0;
const fire_lane: usize = 1;
const control_lane: usize = 2;
const control_reply_lane: usize = 3;

const control_bytes: usize = @sizeOf(Control);
const reply_bytes: usize = @sizeOf(Reply);

/// client_lanes is the client's view: it produces registrations and control
/// requests, and consumes fired watches and control replies.
pub const client_lanes: [4]dev.Pipe.LaneSpec = .{
    .{ .direction = .producer, .log_size = lane_log_size, .element = @intCast(register_bytes) },
    .{ .direction = .consumer, .log_size = lane_log_size, .element = @intCast(element_bytes) },
    .{ .direction = .producer, .log_size = lane_log_size, .element = @intCast(control_bytes) },
    .{ .direction = .consumer, .log_size = lane_log_size, .element = @intCast(reply_bytes) },
};

/// server_lanes is the same four lanes from the server's end.
pub const server_lanes: [4]dev.Pipe.LaneSpec = .{
    .{ .direction = .consumer, .log_size = lane_log_size, .element = @intCast(register_bytes) },
    .{ .direction = .producer, .log_size = lane_log_size, .element = @intCast(element_bytes) },
    .{ .direction = .consumer, .log_size = lane_log_size, .element = @intCast(control_bytes) },
    .{ .direction = .producer, .log_size = lane_log_size, .element = @intCast(reply_bytes) },
};

/// client_config and server_config describe the queue memory each end needs.
/// Both ends have the same footprint; only the lane directions are mirrored.
pub const client_config = dev.Pipe.Config{ .lanes = &client_lanes };
pub const server_config = dev.Pipe.Config{ .lanes = &server_lanes };

/// pipe_size is the byte footprint the four lanes need.
pub const pipe_size = client_config.size();

/// Service is the watch API over a pipe view: register a watch with `watch`,
/// park for the next fired one with `await`, lend and reclaim watch memory with
/// `give`/`take`, and wake waiters with `notify`.
pub const Service = struct {
    pipe: dev.PipeView,

    /// give lends the kernel `mem_tok` as watch state and returns the total
    /// number of watches the kernel can now hold.
    pub fn give(self: Service, io: std.Io, mem_tok: cap.Cap.Token) !u64 {
        const req: Control = .{ .tag = .give, .mem = mem_tok };
        try self.pipe.pipe.lane(self.pipe.lane_offset + control_lane).produce(io, std.mem.asBytes(&req));
        const rep = try self.readReply(io, .gave);
        return rep.count;
    }

    /// take reclaims `pages` from the kernel and returns a capability naming
    /// the memory that was freed. The kernel may refuse if it cannot free the
    /// pages while watch state is live; `reset` first to make it succeed.
    pub fn take(self: Service, io: std.Io, pages: u32) !cap.Cap.Token {
        const req: Control = .{ .tag = .take, .pages = pages };
        try self.pipe.pipe.lane(self.pipe.lane_offset + control_lane).produce(io, std.mem.asBytes(&req));
        const rep = try self.readReply(io, .took);
        return rep.mem;
    }

    /// reset clears the whole watch store, dropping every one-shot and
    /// level-triggered watch, so a later `take` always succeeds.
    pub fn reset(self: Service, io: std.Io) !void {
        const req: Control = .{ .tag = .reset };
        try self.pipe.pipe.lane(self.pipe.lane_offset + control_lane).produce(io, std.mem.asBytes(&req));
        _ = try self.readReply(io, .reset);
    }

    /// watch registers `w` as a one-shot watch, blocking while the watch lane
    /// is full. The server fires it once and drops it.
    pub fn watch(self: Service, io: std.Io, w: WatchAny) dev.Pipe.IoError!void {
        return self.publish(io, .{ .kind = .watch, .w = w });
    }

    /// subscribe registers `w` as a level-triggered watch: the server keeps
    /// firing it while the value differs from the belief until `unsubscribe`.
    pub fn subscribe(self: Service, io: std.Io, w: WatchAny) dev.Pipe.IoError!void {
        return self.publish(io, .{ .kind = .subscribe, .w = w });
    }

    /// unsubscribe removes the level-triggered watch matching `w`.
    pub fn unsubscribe(self: Service, io: std.Io, w: WatchAny) dev.Pipe.IoError!void {
        return self.publish(io, .{ .kind = .unsubscribe, .w = w });
    }

    /// notify tells the kernel that the address `addr` changed, waking its
    /// waiters. It does not use the watch pipe: the matching wake primitive is
    /// the faayn notify syscall.
    pub fn notify(self: Service, io: std.Io, addr: *anyopaque) dev.Pipe.IoError!void {
        _ = self;
        _ = io;
        faayn.notify(@intFromPtr(addr), std.math.maxInt(u32));
    }

    /// fireWake is the fire lane's head cursor, the word that changes when a
    /// watch fires, so an `Io` can park on it directly instead of consuming.
    pub fn fireWake(self: Service) *const u64 {
        return self.pipe.pipe.lane(self.pipe.lane_offset + fire_lane).head;
    }

    /// await blocks for the next watch the server reports as changed.
    pub fn await(self: Service, io: std.Io) dev.Pipe.IoError!WatchAny {
        var w: WatchAny = undefined;
        _ = try self.pipe.pipe.lane(self.pipe.lane_offset + fire_lane).consume(io, std.mem.asBytes(&w));
        return w;
    }

    /// tryWatch is `watch` without blocking: it returns false when the watch
    /// lane is full.
    pub fn tryWatch(self: Service, w: WatchAny) bool {
        return self.tryPublish(.{ .kind = .watch, .w = w });
    }

    /// trySubscribe is `subscribe` without blocking.
    pub fn trySubscribe(self: Service, w: WatchAny) bool {
        return self.tryPublish(.{ .kind = .subscribe, .w = w });
    }

    /// tryUnsubscribe is `unsubscribe` without blocking.
    pub fn tryUnsubscribe(self: Service, w: WatchAny) bool {
        return self.tryPublish(.{ .kind = .unsubscribe, .w = w });
    }

    /// publish puts one register on the watch lane, blocking while it is full.
    fn publish(self: Service, io: std.Io, reg: Register) dev.Pipe.IoError!void {
        try self.pipe.pipe.lane(self.pipe.lane_offset + watch_lane).produce(io, std.mem.asBytes(&reg));
    }

    /// tryPublish is `publish` without blocking.
    fn tryPublish(self: Service, reg: Register) bool {
        return self.pipe.pipe.lane(self.pipe.lane_offset + watch_lane).tryProduce(std.mem.asBytes(&reg));
    }

    /// tryAwait returns an already-fired watch without blocking, or null when
    /// none is waiting.
    pub fn tryAwait(self: Service) ?WatchAny {
        var w: WatchAny = undefined;
        if (self.pipe.pipe.lane(self.pipe.lane_offset + fire_lane).tryConsume(std.mem.asBytes(&w)) == null) return null;
        return w;
    }

    /// readReply consumes one control reply, checks its tag against `want`, and
    /// turns its wire error into the client's error set.
    fn readReply(self: Service, io: std.Io, want: ReplyTag) !Reply {
        var rep: Reply = undefined;
        _ = try self.pipe.pipe.lane(self.pipe.lane_offset + control_reply_lane).consume(io, std.mem.asBytes(&rep));
        if (rep.tag != want) return error.CapDecryptFailed;
        try rep.err.asError();
        return rep;
    }
};

/// Client is the guest side of the watch service: it owns the pipe view and
/// hands out the `Service` API over it.
pub const Client = struct {
    pipe: dev.PipeView,

    pub fn init(pipe: dev.PipeView) Client {
        return .{ .pipe = pipe };
    }

    /// service returns the watch API over this client's pipe.
    pub fn service(self: Client) Service {
        return .{ .pipe = self.pipe };
    }

    pub fn give(self: Client, io: std.Io, mem_tok: cap.Cap.Token) !u64 {
        return self.service().give(io, mem_tok);
    }

    pub fn take(self: Client, io: std.Io, pages: u32) !cap.Cap.Token {
        return self.service().take(io, pages);
    }

    pub fn reset(self: Client, io: std.Io) !void {
        return self.service().reset(io);
    }

    pub fn watch(self: Client, io: std.Io, w: WatchAny) dev.Pipe.IoError!void {
        return self.service().watch(io, w);
    }

    pub fn subscribe(self: Client, io: std.Io, w: WatchAny) dev.Pipe.IoError!void {
        return self.service().subscribe(io, w);
    }

    pub fn unsubscribe(self: Client, io: std.Io, w: WatchAny) dev.Pipe.IoError!void {
        return self.service().unsubscribe(io, w);
    }

    pub fn notify(self: Client, io: std.Io, addr: *anyopaque) dev.Pipe.IoError!void {
        return self.service().notify(io, addr);
    }

    pub fn await(self: Client, io: std.Io) dev.Pipe.IoError!WatchAny {
        return self.service().await(io);
    }

    pub fn tryWatch(self: Client, w: WatchAny) bool {
        return self.service().tryWatch(w);
    }

    pub fn trySubscribe(self: Client, w: WatchAny) bool {
        return self.service().trySubscribe(w);
    }

    pub fn tryUnsubscribe(self: Client, w: WatchAny) bool {
        return self.service().tryUnsubscribe(w);
    }

    pub fn tryAwait(self: Client) ?WatchAny {
        return self.service().tryAwait();
    }

    pub fn fireWake(self: Client) *const u64 {
        return self.service().fireWake();
    }
};

/// Handler is the trusted side's view of the watch service: the server passes
/// it each registration and each give/take request. The server has already
/// opened the capability the request named, so `give`/`take` speak plaintext
/// memory prefixes.
pub const Handler = struct {
    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// watch registers a one-shot watch for `caller_id`: the handler
        /// reports it once and drops it.
        watch: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, w: WatchAny) anyerror!void,
        /// subscribe registers a level-triggered watch for `caller_id`: the
        /// handler keeps reporting it until `unsubscribe`.
        subscribe: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, w: WatchAny) anyerror!void,
        /// unsubscribe removes the level-triggered watch matching `w`.
        unsubscribe: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, w: WatchAny) anyerror!void,
        /// give adds `mem` to `caller_id`'s watch store and returns the total
        /// number of watches it can now hold.
        give: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, mem: cap.MemPrefix) anyerror!u64,
        /// take reclaims `pages` from `caller_id`'s watch store, returning the
        /// memory that was freed. It fails when live watch state cannot be
        /// cleared to free the pages.
        take: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, pages: u32) anyerror!cap.MemPrefix,
        /// reset clears `caller_id`'s whole watch store.
        reset: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity) anyerror!void,
    };

    pub fn init(ctx: ?*anyopaque, vtable: *const VTable) Handler {
        return .{ .ctx = ctx, .vtable = vtable };
    }

    pub fn watch(self: Handler, caller_id: cap.Identity, w: WatchAny) anyerror!void {
        return self.vtable.watch(self.ctx, caller_id, w);
    }

    pub fn subscribe(self: Handler, caller_id: cap.Identity, w: WatchAny) anyerror!void {
        return self.vtable.subscribe(self.ctx, caller_id, w);
    }

    pub fn unsubscribe(self: Handler, caller_id: cap.Identity, w: WatchAny) anyerror!void {
        return self.vtable.unsubscribe(self.ctx, caller_id, w);
    }

    pub fn give(self: Handler, caller_id: cap.Identity, mem: cap.MemPrefix) anyerror!u64 {
        return self.vtable.give(self.ctx, caller_id, mem);
    }

    pub fn take(self: Handler, caller_id: cap.Identity, pages: u32) anyerror!cap.MemPrefix {
        return self.vtable.take(self.ctx, caller_id, pages);
    }

    pub fn reset(self: Handler, caller_id: cap.Identity) anyerror!void {
        return self.vtable.reset(self.ctx, caller_id);
    }
};

/// Server is the trusted side of the watch service. It drains registrations
/// into its `Handler`, answers control requests by opening and sealing the
/// capabilities they name, and `fire` publishes a changed watch to the client.
pub const Server = struct {
    pipe: dev.PipeView,
    /// secret and id open the memory capabilities `give`/`take` name and seal
    /// the ones `take` returns.
    secret: *[32]u8,
    id: cap.Identity,
    handler: Handler,

    pub fn init(pipe: dev.PipeView, secret: *[32]u8, id: cap.Identity, handler: Handler) Server {
        return .{ .pipe = pipe, .secret = secret, .id = id, .handler = handler };
    }

    /// serveOne consumes one registration and installs it. It blocks while the
    /// watch lane is empty.
    pub fn serveOne(self: *Server, io: std.Io) anyerror!void {
        var reg: Register = undefined;
        _ = try self.pipe.pipe.lane(self.pipe.lane_offset + watch_lane).consume(io, std.mem.asBytes(&reg));
        return self.handleRegister(reg);
    }

    /// tryServeOne is `serveOne` without blocking, returning whether it
    /// handled a register.
    pub fn tryServeOne(self: *Server) anyerror!bool {
        var reg: Register = undefined;
        if (self.pipe.pipe.lane(self.pipe.lane_offset + watch_lane).tryConsume(std.mem.asBytes(&reg)) == null) return false;
        try self.handleRegister(reg);
        return true;
    }

    /// drain handles every pending register without blocking, returning how
    /// many there were.
    pub fn drain(self: *Server) usize {
        var n: usize = 0;
        var reg: Register = undefined;
        while (self.pipe.pipe.lane(self.pipe.lane_offset + watch_lane).tryConsume(std.mem.asBytes(&reg)) != null) {
            self.handleRegister(reg) catch {};
            n += 1;
        }
        return n;
    }

    /// handleRegister dispatches one watch-lane message to the handler.
    fn handleRegister(self: *Server, reg: Register) anyerror!void {
        switch (reg.kind) {
            .watch => return self.handler.watch(self.id, reg.w),
            .subscribe => return self.handler.subscribe(self.id, reg.w),
            .unsubscribe => return self.handler.unsubscribe(self.id, reg.w),
            else => return,
        }
    }

    /// serveControlOne consumes one `give`/`take` request and posts its reply.
    /// It blocks while the control lane is empty.
    pub fn serveControlOne(self: *Server, io: std.Io) anyerror!void {
        var req: Control = undefined;
        _ = try self.pipe.pipe.lane(self.pipe.lane_offset + control_lane).consume(io, std.mem.asBytes(&req));
        const rep = self.replyFor(req);
        _ = try self.pipe.pipe.lane(self.pipe.lane_offset + control_reply_lane).produce(io, std.mem.asBytes(&rep));
    }

    /// tryServeControlOne is `serveControlOne` without blocking, returning
    /// whether it answered a request.
    pub fn tryServeControlOne(self: *Server) bool {
        // Do not consume a request we cannot answer: a full reply lane would
        // drop the reply and hang the client.
        if (!self.pipe.pipe.lane(self.pipe.lane_offset + control_reply_lane).hasRoom(reply_bytes)) return false;
        var req: Control = undefined;
        if (self.pipe.pipe.lane(self.pipe.lane_offset + control_lane).tryConsume(std.mem.asBytes(&req)) == null) return false;
        const rep = self.replyFor(req);
        _ = self.pipe.pipe.lane(self.pipe.lane_offset + control_reply_lane).tryProduce(std.mem.asBytes(&rep));
        return true;
    }

    /// replyFor opens the request's memory capability or seals the reply's,
    /// turning a handler error into a wire error on the matching reply tag.
    fn replyFor(self: *Server, req: Control) Reply {
        const tag: ReplyTag = switch (req.tag) {
            .give => .gave,
            .take => .took,
            .reset => .reset,
            else => .reset,
        };
        return self.handleControl(req) catch |err| Reply{
            .tag = tag,
            .err = cap.WireError.init(err),
        };
    }

    /// handleControl runs one control request against the handler, translating
    /// the sealed capability to and from the plaintext the handler speaks.
    fn handleControl(self: *Server, req: Control) cap.Error!Reply {
        switch (req.tag) {
            .give => {
                const mem = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), req.mem) catch return error.CapDecryptFailed;
                if (mem.tag != .mem) return error.CapDecryptFailed;
                const count = self.handler.give(self.id, mem.target.shared.prefix) catch return error.OutOfMemory;
                return .{ .tag = .gave, .count = count };
            },
            .take => {
                const prefix = self.handler.take(self.id, req.pages) catch |err| switch (err) {
                    error.NoEmptyPages => return error.NoEmptyPages,
                    else => return error.OutOfMemory,
                };
                const c: cap.Cap = .{ .target = .{ .shared = .{
                    .prefix = prefix,
                    .read = true,
                    .write = true,
                    .execute = false,
                    .refcount = true,
                } }, .tag = .mem };
                return .{ .tag = .took, .mem = c.encrypt(&cap.deriveKey(self.secret, self.id)) };
            },
            .reset => {
                self.handler.reset(self.id) catch return error.OutOfMemory;
                return .{ .tag = .reset };
            },
            else => return error.CapDecryptFailed,
        }
    }

    /// fire reports `w` as changed to the client, blocking while the fire lane
    /// is full.
    pub fn fire(self: *Server, io: std.Io, w: WatchAny) dev.Pipe.IoError!void {
        try self.pipe.pipe.lane(self.pipe.lane_offset + fire_lane).produce(io, std.mem.asBytes(&w));
    }

    /// tryFire is `fire` without blocking: it returns false when the fire lane
    /// is full.
    pub fn tryFire(self: *Server, w: WatchAny) bool {
        return self.pipe.pipe.lane(self.pipe.lane_offset + fire_lane).tryProduce(std.mem.asBytes(&w));
    }
};
