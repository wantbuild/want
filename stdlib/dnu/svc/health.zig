//! Health is the heartbeat protocol: a peer pings, its peer pongs, and a silence
//! is noticed instead of waited on forever.
//!
//! A heartbeat is not a request/response exchange. One heartbeat is in flight at
//! a time and its message carries a challenge the pong echoes, so a pong from an
//! earlier heartbeat is recognizable and dropped. The checker gives up at a
//! deadline.
//!
//! A heartbeat is inherently p2p: the two ends are the same kind of peer and
//! either may check the other. So there is one `Node`, and `Side` says which end
//! of the pipe it holds. The pipe carries both directions — each end's pings and
//! the pongs answering them — so a node can check its peer and answer its peer
//! with the same type. The Asker uses it in one direction only, and its
//! client/server naming is the convention the sides are named for.

const std = @import("std");
const dev = @import("dnu/dev");
const svc = @import("root.zig");

/// Side is which end of the heartbeat pipe a node holds. The two ends are peers;
/// the names come from the Asker's convention, where the client asks and the
/// server answers.
pub const Side = enum {
    /// client is the end that checks its peer, in the Asker's convention.
    client,
    /// server is the end that answers, in the Asker's convention.
    server,
};

/// Tag names the heartbeat message kind: a ping asks for proof of life and a
/// pong gives it. A tag the peer invented is rejected rather than trapping.
pub const Tag = enum(u8) {
    ping,
    pong,
    _,
};

/// MsgBody is the heartbeat payload, the same 16 bytes in both directions: a
/// ping's challenge and the pong that echoes it.
pub const MsgBody = extern union {
    ping: [16]u8,
    pong: [16]u8,
};

/// Msg is a heartbeat message on the wire.
pub const Msg = svc.WireUnion(MsgBody, Tag);

/// lane_log_size is the base-2 log of each lane's buffer: 256 bytes, which
/// holds 15 heartbeat messages. A heartbeat is 17 bytes and only one is in
/// flight, so the extra room is headroom for pongs left behind by heartbeats
/// that were skipped rather than waited for.
pub const lane_log_size: u6 = 8;

/// lanes is the heartbeat pipe, in memory order: the client's pings, the pongs
/// answering them, the server's pings, and the pongs answering those. Both ends
/// hold the same memory in the same order, so only the directions differ.
pub const lanes = struct {
    /// client is the checking end's view: it produces pings on lane 0 and
    /// consumes pongs on lane 1, and it consumes the server's pings on lane 2
    /// and produces their pongs on lane 3.
    pub const client: [4]dev.Pipe.LaneSpec = .{
        .{ .direction = .producer, .log_size = lane_log_size, .element = @intCast(@sizeOf(Msg)) },
        .{ .direction = .consumer, .log_size = lane_log_size, .element = @intCast(@sizeOf(Msg)) },
        .{ .direction = .consumer, .log_size = lane_log_size, .element = @intCast(@sizeOf(Msg)) },
        .{ .direction = .producer, .log_size = lane_log_size, .element = @intCast(@sizeOf(Msg)) },
    };
    /// server is the mirrored end's view: the same four lanes, each direction
    /// flipped.
    pub const server: [4]dev.Pipe.LaneSpec = .{
        .{ .direction = .consumer, .log_size = lane_log_size, .element = @intCast(@sizeOf(Msg)) },
        .{ .direction = .producer, .log_size = lane_log_size, .element = @intCast(@sizeOf(Msg)) },
        .{ .direction = .producer, .log_size = lane_log_size, .element = @intCast(@sizeOf(Msg)) },
        .{ .direction = .consumer, .log_size = lane_log_size, .element = @intCast(@sizeOf(Msg)) },
    };

    /// of is the lane list a node on `side` views the pipe with.
    pub fn of(side: Side) *const [4]dev.Pipe.LaneSpec {
        return switch (side) {
            .client => &client,
            .server => &server,
        };
    }
};

/// pipe_size is the byte footprint a heartbeat pipe needs; both ends have the
/// same footprint because they describe the same lanes.
pub const pipe_size = dev.Pipe.size(&lanes.client);

/// client_config and server_config describe the queue memory each end needs. The
/// two have the same footprint; only the lane directions are mirrored.
pub const client_config = dev.Pipe.Config{ .lanes = &lanes.client };
pub const server_config = dev.Pipe.Config{ .lanes = &lanes.server };

/// default_ack_nanos is how long a checker waits for a pong before deciding the
/// peer is gone: one millisecond.
pub const default_ack_nanos: u64 = 1_000_000;

/// Role names the four lanes a node uses, by what they carry, for its side. The
/// two ends hold the same memory, so the same lane carries opposite things
/// depending on which end you are; this is the translation.
const Role = struct {
    /// ping_out is where this node sends its pings.
    ping_out: usize,
    /// pong_in is where this node receives the pongs answering them.
    pong_in: usize,
    /// ping_in is where this node receives the peer's pings.
    ping_in: usize,
    /// pong_out is where this node sends the pongs answering them.
    pong_out: usize,
};

fn roleOf(side: Side) Role {
    return switch (side) {
        .client => .{ .ping_out = 0, .pong_in = 1, .ping_in = 2, .pong_out = 3 },
        .server => .{ .ping_out = 2, .pong_in = 3, .ping_in = 0, .pong_out = 1 },
    };
}

/// Node is one end of a heartbeat pipe. It can check its peer and answer its
/// peer, so the same type serves both ends; `side` says which end it is.
pub const Node = struct {
    /// side is the end of the pipe this node holds. It fixes the lane
    /// directions and nothing else: a node may check and answer on either side.
    side: Side,
    pipe: dev.Pipe,
    /// lane_base is the index of this node's first heartbeat lane in `pipe`. A
    /// standalone heartbeat pipe starts at 0; a pipe that appends the heartbeat
    /// lanes to its own protocol's lanes starts at that protocol's lane count.
    lane_base: usize = 0,
    /// ack_timeout, when given, is a device timer where the deadline of the
    /// heartbeat in flight is published. It is optional: without one the
    /// deadline lives in the node alone.
    ack_timeout: ?*dev.Timer = null,
    /// ack_nanos is how long to wait for a pong. Zero means "do not wait": the
    /// next heartbeat times out at once.
    ack_nanos: u64 = default_ack_nanos,
    /// challenge is the heartbeat in flight, or null when there is none. One at
    /// a time: a second would make the pong's meaning ambiguous.
    challenge: ?[16]u8 = null,
    /// seq numbers the challenges, so a pong from an earlier heartbeat is
    /// recognizable as stale.
    seq: u64 = 0,
    /// deadline_nanos is when the heartbeat in flight must be answered, or zero
    /// when nothing is in flight. It is mirrored to `ack_timeout` when there is
    /// one.
    deadline_nanos: u64 = 0,
    /// answered counts the heartbeats this node has answered, so a caller can
    /// tell a peer that is checking from one that is not.
    answered: u64 = 0,

    /// init views `queue_mem` as a heartbeat pipe from `side`. The buffer must be
    /// exactly `pipe_size` bytes. `timer`, when given, is where deadlines are
    /// published.
    pub fn init(side: Side, queue_mem: []const u8, timer: ?*dev.Timer) dev.Pipe.InitError!Node {
        return initIn(side, try dev.Pipe.init(queue_mem, lanes.of(side)), 0, timer);
    }

    /// initIn builds a node over `pipe`, whose heartbeat lanes start at
    /// `lane_base`. A pipe that appends the heartbeat lanes to its own protocol's
    /// lanes uses this, so both protocols share one pipe.
    pub fn initIn(side: Side, pipe: dev.Pipe, lane_base: usize, timer: ?*dev.Timer) Node {
        return .{
            .side = side,
            .pipe = pipe,
            .lane_base = lane_base,
            .ack_timeout = timer,
        };
    }

    /// sendPing puts a heartbeat in flight without waiting for its pong. It
    /// reports `error.HeartbeatInFlight` while a previous heartbeat is
    /// unanswered.
    pub fn sendPing(self: *Node, io: std.Io) !void {
        if (self.challenge != null) return error.HeartbeatInFlight;
        const challenge = self.nextChallenge();
        const msg = Msg{ .tag = .ping, .data = .{ .ping = challenge } };
        try self.pipe.lane(self.lane_base + roleOf(self.side).ping_out).produce(io, std.mem.asBytes(&msg));
        self.challenge = challenge;
        self.arm(io);
    }

    /// waitPong blocks until the heartbeat in flight is answered, dropping pongs
    /// that answer earlier heartbeats. It reports `error.NoPing` when nothing is
    /// in flight and `error.Timeout` when the deadline passes.
    ///
    /// It always leaves the pong lane empty: the pong it waits for is the last
    /// one the peer sends, so anything still in the lane answers a heartbeat
    /// that was skipped or given up on. Draining here keeps a long-lived node
    /// from slowly filling its lane with stale answers.
    pub fn waitPong(self: *Node, io: std.Io) !void {
        const want = self.challenge orelse {
            self.drain(io);
            return error.NoPing;
        };
        const lane = self.pipe.lane(self.lane_base + roleOf(self.side).pong_in);
        const head = lane.head;
        while (true) {
            var msg: Msg = undefined;
            if (lane.tryConsume(std.mem.asBytes(&msg))) |_| {
                lane.wake(io);
                if (msg.tag == .pong and std.mem.eql(u8, &msg.data.pong, &want)) {
                    self.abandon();
                    self.drain(io);
                    return;
                }
                continue;
            }
            // A zero acknowledgement window or a passed deadline means the peer
            // is not going to answer in time.
            if (self.ack_nanos == 0 or std.Io.Timestamp.now(io, .awake).nanoseconds >= @as(i96, self.deadline_nanos)) {
                self.abandon();
                self.drain(io);
                return error.Timeout;
            }
            // Park on the lane's head cursor until the deadline: the pong's
            // arrival moves it, and a timeout returns without a move.
            std.Io.futexWaitTimeout(io, u32, @ptrCast(head), @truncate(head.*), .{ .deadline = .{
                .raw = .{ .nanoseconds = @intCast(self.deadline_nanos) },
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Canceled => return err,
            };
        }
    }

    /// ping sends a heartbeat and waits for its pong: `sendPing` then `waitPong`.
    pub fn ping(self: *Node, io: std.Io) !void {
        try self.sendPing(io);
        return self.waitPong(io);
    }

    /// skipNext abandons the heartbeat in flight without waiting for its pong,
    /// so a caller that has just heard from the peer another way does not check
    /// it as well. It does nothing when no heartbeat is in flight.
    pub fn skipNext(self: *Node) void {
        if (self.challenge == null) return;
        self.abandon();
    }

    /// pending reports whether a heartbeat is in flight.
    pub fn pending(self: *const Node) bool {
        return self.challenge != null;
    }

    /// deadline is the published deadline, or zero when nothing is in flight.
    pub fn deadline(self: *const Node) u64 {
        return self.deadline_nanos;
    }

    /// pongLane is the lane this node's peer's pongs arrive on. It is exposed so a
    /// caller can watch the lane directly, as a test does.
    pub fn pongLane(self: *const Node) dev.Pipe.Lane {
        return self.pipe.lane(self.lane_base + roleOf(self.side).pong_in);
    }

    /// serveOne answers one heartbeat, blocking until a ping arrives. A message
    /// that is not a ping is dropped rather than answered.
    pub fn serveOne(self: *Node, io: std.Io) !void {
        const r = roleOf(self.side);
        var msg: Msg = undefined;
        _ = try self.pipe.lane(self.lane_base + r.ping_in).consume(io, std.mem.asBytes(&msg));
        if (msg.tag != .ping) return;
        const pong = Msg{ .tag = .pong, .data = .{ .pong = msg.data.ping } };
        try self.pipe.lane(self.lane_base + r.pong_out).produce(io, std.mem.asBytes(&pong));
        self.answered += 1;
    }

    /// tryServeOne answers a heartbeat if one is already waiting and reports
    /// whether it did. A node that serves requests also calls this between them,
    /// so a heartbeat is answered whenever the node is up.
    pub fn tryServeOne(self: *Node, io: std.Io) bool {
        if (self.pipe.lane(self.lane_base + roleOf(self.side).ping_in).peek() == null) return false;
        self.serveOne(io) catch return false;
        return true;
    }

    /// run answers heartbeats until the wait is canceled.
    pub fn run(self: *Node, io: std.Io) !void {
        while (true) {
            self.serveOne(io) catch |err| switch (err) {
                error.Canceled => return,
                else => return err,
            };
        }
    }

    /// nextChallenge is a fresh challenge: a counter, so a pong from an earlier
    /// heartbeat cannot be mistaken for the current one. The protocol only needs
    /// the challenges to differ.
    fn nextChallenge(self: *Node) [16]u8 {
        self.seq += 1;
        var challenge: [16]u8 = @splat(0);
        std.mem.writeInt(u64, challenge[0..8], self.seq, .little);
        return challenge;
    }

    /// arm publishes the heartbeat in flight's deadline: the clock reading plus
    /// the acknowledgement window, mirrored to the timer when there is one.
    fn arm(self: *Node, io: std.Io) void {
        const now: u64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
        self.deadline_nanos = now +% self.ack_nanos;
        if (self.ack_timeout) |timer| timer.until_nanos = self.deadline_nanos;
    }

    /// drain empties the pong lane. Every message in it answers a heartbeat that
    /// has already been given up on, so it would only be dropped later; taking
    /// it now keeps the lane from filling with stale answers.
    fn drain(self: *Node, io: std.Io) void {
        const lane = self.pipe.lane(self.lane_base + roleOf(self.side).pong_in);
        var msg: Msg = undefined;
        while (lane.tryConsume(std.mem.asBytes(&msg)) != null) lane.wake(io);
    }

    /// abandon drops the heartbeat in flight, so its pong, if it ever arrives, is
    /// dropped as stale.
    fn abandon(self: *Node) void {
        self.challenge = null;
        self.deadline_nanos = 0;
        if (self.ack_timeout) |timer| timer.until_nanos = 0;
    }
};
