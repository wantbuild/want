//! random is the entropy service: a Keccak sponge that entropy sources seed
//! and clients draw 256-bit values from.
//!
//! It is not an `AskProtocol`. The pipe has exactly two lanes, one per
//! direction: each lane's buffer is a page and its element is one 256-bit draw,
//! so a lane buffers a page of draws and a producer only blocks when that page
//! is full. The take lane (lane 0) runs server to client and the give lane
//! (lane 1) runs client to server.
//!
//! The server is the single implementation: there is no handler behind the
//! pipe. `serve` runs each direction as its own `io.async` task, so a take
//! parked on a full take lane cannot stop a give from being absorbed, and a
//! give parked on a full give lane cannot stop a take.
//!
//! The pool is a Keccak sponge: the 1600-bit permutation with the SHAKE256
//! rate of 136 bytes, so its 64-byte capacity gives each 256-bit draw 256-bit
//! security. A give draws secret entropy from the pool, derives a
//! caller-specific mask from it, blinds the contribution with that mask, and
//! absorbs the blinded value; a take permutes, squeezes 256 bits, and permutes
//! again, so the output is neither recoverable from the state nor repeated. Seed credit is tracked per source: each identity
//! lands in one of `bucket_count` buckets, and a bucket keeps the largest claim
//! it has seen, so repeated gives from one identity never add up and a caller
//! cannot seed the pool alone. The pool stays unreadable until the buckets
//! total at least `seeded_bits`, and a take waits for that instead of failing.

const std = @import("std");
const dev = @import("dnu/dev");
const cap = @import("root.zig").cap;

/// Entropy256 is one 256-bit entropy contribution or draw.
pub const Entropy256 = [32]u8;

pub const Service256 = struct {
    userdata: ?*anyopaque,
    vtable: VTable,
    pub const VTable = struct {
        /// take receives entropy from the random device.
        ///
        /// - The returned value is gauranteed to be unique to this call
        /// and will never be given out to any other call to take
        /// across all clients for the server.
        /// - Evidence that the return value was given out to this call
        /// will be removed from the server's state.
        take: *const fn (io: std.Io) anyerror!Entropy256,
        /// give provides entropy to the random device.
        give: *const fn (io: std.Io, e: Entropy256) anyerror!void,
    };
};

/// element_bytes is the size of one lane element: a 256-bit draw. The lane's
/// buffer is a whole page, so the ring buffers `dev.Pipe.PAGE_BYTES /
/// element_bytes` elements before a producer blocks.
pub const element_bytes: usize = @sizeOf(Entropy256);

/// lane_log_size is the base-2 log of the lane buffer: one page, so the ring
/// holds a page of elements.
const lane_log_size: u6 = 12;

/// take_lane and give_lane are the two lanes' indices within the service's
/// slice of the pipe. The client consumes take and produces give; the server
/// mirrors it.
const take_lane: usize = 0;
const give_lane: usize = 1;

/// client_lanes is the client's view: it reads the take lane and writes the
/// give lane.
pub const client_lanes: [2]dev.Pipe.LaneSpec = .{
    .{ .direction = .consumer, .log_size = lane_log_size, .element = @intCast(element_bytes) },
    .{ .direction = .producer, .log_size = lane_log_size, .element = @intCast(element_bytes) },
};

/// server_lanes is the same two lanes from the server's end: each direction is
/// flipped, so the server produces take and consumes give.
pub const server_lanes: [2]dev.Pipe.LaneSpec = .{
    .{ .direction = .producer, .log_size = lane_log_size, .element = @intCast(element_bytes) },
    .{ .direction = .consumer, .log_size = lane_log_size, .element = @intCast(element_bytes) },
};

/// client_config and server_config describe the queue memory each end needs.
/// Both ends have the same footprint; only the lane directions are mirrored.
pub const client_config = dev.Pipe.Config{ .lanes = &client_lanes };
pub const server_config = dev.Pipe.Config{ .lanes = &server_lanes };

/// pipe_size is the byte footprint the two lanes need.
pub const pipe_size = client_config.size();

/// bucketCount is the size of the per-source credit table: one bucket per bit
/// of the seed target, so one identity's single claim can never reach
/// `Server256.seeded_bits` on its own.
const bucket_count: usize = 256;

/// bucketOf maps an identity to its credit bucket. The mix keeps sequential
/// identities from landing in adjacent buckets and keeps a caller that picks
/// identities from predicting where they land.
fn bucketOf(id: cap.Identity) u8 {
    return @truncate(std.hash.Wyhash.hash(0x9e37_79b9_7f4a_7c15, std.mem.asBytes(&id)));
}

/// xorBytes writes `a ^ b` into `dst`, one target-width vector at a time, with
/// a scalar tail for whatever is left over. `len` is comptime, so the trip
/// count and the tail are known when the function is compiled.
fn xorBytes(comptime len: usize, dst: *[len]u8, a: *const [len]u8, b: *const [len]u8) void {
    const vec_len = std.simd.suggestVectorLength(u8) orelse 16;
    const V = @Vector(vec_len, u8);
    var i: usize = 0;
    while (i + vec_len <= len) : (i += vec_len) {
        const va: V = @as(*align(1) const V, @ptrCast(@as([*]const u8, a) + i)).*;
        const vb: V = @as(*align(1) const V, @ptrCast(@as([*]const u8, b) + i)).*;
        @as(*align(1) V, @ptrCast(@as([*]u8, dst) + i)).* = va ^ vb;
    }
    while (i < len) : (i += 1) dst[i] = a[i] ^ b[i];
}

/// Client256 is the untrusted side of the pool: it reads the take lane to
/// implement `take` and writes the give lane to implement `give`.
pub const Client256 = struct {
    pipe: dev.PipeView,

    pub fn init(pipe: dev.PipeView) Client256 {
        return .{ .pipe = pipe };
    }

    /// take returns the next draw the server posted. The lane buffers a page
    /// of draws, so it only blocks when no draw is waiting.
    pub fn take(self: Client256, io: std.Io) !Entropy256 {
        var e: Entropy256 = undefined;
        _ = try self.takeLane().consume(io, &e);
        return e;
    }

    /// give sends `e` to the server. The lane buffers a page of contributions,
    /// so it only blocks when the server is behind.
    pub fn give(self: Client256, io: std.Io, e: Entropy256) !void {
        try self.giveLane().produce(io, &e);
    }

    /// takeLane is the server-to-client lane, which the client consumes.
    fn takeLane(self: Client256) dev.Pipe.Lane {
        return self.pipe.pipe.lane(self.pipe.lane_offset + take_lane);
    }

    /// giveLane is the client-to-server lane, which the client produces.
    fn giveLane(self: Client256) dev.Pipe.Lane {
        return self.pipe.pipe.lane(self.pipe.lane_offset + give_lane);
    }
};

/// Server256 is the entropy pool itself. It owns the Keccak state and the seed
/// credit; the environment seeds it through `give`/`fromDevice`, and `serve`
/// runs it over a pipe.
pub const Server256 = struct {
    /// buckets credits entropy per source. An identity always lands in the same
    /// bucket and a bucket keeps the largest claim it has seen, so repeated
    /// gives from one identity never add up. A collision keeps the larger claim
    /// and drops the smaller, so the total is conservative, never optimistic.
    buckets: [bucket_count]u8 = @splat(0),
    /// total is the sum of `buckets`. It is cached so `take` is one comparison,
    /// and it saturates at `bucket_count * 255`, which fits a `u16`.
    total: u16 = 0,
    /// mu serializes the pool. `serve` runs the two directions as separate
    /// tasks, so both `take` and `give` may touch the state at once.
    mu: std.Io.Mutex = .init,
    /// seeded is broadcast when the pool first reaches `seeded_bits`, so a
    /// take that arrives before the pool is seeded waits instead of failing.
    seeded: std.Io.Condition = .init,
    state: std.crypto.core.keccak.KeccakF(1600) = .{},

    /// seeded_bits is how much credited entropy the pool needs before it may be
    /// read.
    pub const seeded_bits: u16 = 256;

    /// keccak_rate is the sponge's rate: the SHAKE256 rate of 136 bytes, which
    /// leaves a 64-byte capacity, and so 256 bits of security.
    const keccak_rate: usize = 136;

    /// absorb_domain, squeeze_domain, and mask_domain keep the three uses of
    /// the permutation distinct. Each is XORed into the sponge's capacity at
    /// `keccak_rate`, outside the rate the entropy occupies.
    const absorb_domain: u8 = 0x01;
    const squeeze_domain: u8 = 0x02;
    const mask_domain: u8 = 0x03;
    const domain_offset: usize = keccak_rate;

    /// give blinds the caller's contribution with a mask derived from secret
    /// pool state and the caller's identity, then absorbs the blinded value.
    /// Because the mask is unpredictable, a caller cannot choose `e` to cancel
    /// the state, and the same bytes from two callers inject different values.
    /// The mask is derived off the lock; the pool is locked only to squeeze and
    /// to absorb.
    ///
    /// The contribution's seed credit goes to the caller's bucket, which keeps
    /// the largest claim seen there, so a caller that gives repeatedly is only
    /// ever credited once. The claim saturates the bucket at 255 bits, so
    /// reaching `seeded_bits` takes at least two distinct buckets.
    pub fn give(self: *Server256, io: std.Io, id: cap.Identity, e: Entropy256, trust_bits: u16) !void {
        // Draw secret entropy from the pool and ratchet it out, then release
        // the lock so the mixing below is local.
        const pooled = try self.forceTake(io);
        const mask = maskFor(pooled, id);
        var blinded: Entropy256 = undefined;
        xorBytes(blinded.len, &blinded, &e, &mask);
        // Absorb the blinded contribution, so the pool sees only the masked
        // value.
        try self.mu.lock(io);
        defer self.mu.unlock(io);
        self.state.addByte(absorb_domain, domain_offset);
        self.state.addBytes(&blinded);
        self.state.permute();
        const b = bucketOf(id);
        const claimed: u8 = @intCast(@min(trust_bits, std.math.maxInt(u8)));
        if (claimed > self.buckets[b]) {
            self.total += claimed - self.buckets[b];
            self.buckets[b] = claimed;
        }
        if (self.total >= seeded_bits) self.seeded.broadcast(io);
    }

    /// take waits for the pool to be seeded, then squeezes 256 bits.
    pub fn take(self: *Server256, io: std.Io, id: cap.Identity) !Entropy256 {
        _ = id;
        {
            try self.mu.lock(io);
            defer self.mu.unlock(io);
            while (self.total < seeded_bits) try self.seeded.wait(io, &self.mu);
        }
        return self.forceTake(io);
    }

    /// forceTake squeezes 256 bits from whatever the pool holds, without regard
    /// to `total`. `take` gates it on the pool being seeded; `give` uses
    /// it to draw the secret for a caller's mask.
    ///
    /// The state is permuted before the squeeze and ratcheted after it, so each
    /// draw is unique and the state that produced it is gone.
    fn forceTake(self: *Server256, io: std.Io) !Entropy256 {
        try self.mu.lock(io);
        defer self.mu.unlock(io);
        self.state.addByte(squeeze_domain, domain_offset);
        self.state.permute();
        var e: Entropy256 = undefined;
        self.state.extractBytes(&e);
        self.state.permute();
        return e;
    }

    /// maskFor turns a pool draw and a caller's identity into an unpredictable
    /// 256-bit mask. It runs on a throwaway permutation, so it needs no lock
    /// and cannot disturb the pool.
    fn maskFor(pooled: Entropy256, id: cap.Identity) Entropy256 {
        var local: std.crypto.core.keccak.KeccakF(1600) = .{};
        local.addByte(mask_domain, domain_offset);
        local.addBytes(&pooled);
        for (std.mem.asBytes(&id), 0..) |b, i| local.addByte(b, @sizeOf(Entropy256) + i);
        local.permute();
        var mask: Entropy256 = undefined;
        local.extractBytes(&mask);
        return mask;
    }

    /// serve services both lanes of one client's pipe until one of the
    /// directions fails. Each direction runs as its own task, so neither lane's
    /// backpressure can stall the other.
    pub fn serve(self: *Server256, io: std.Io, id: cap.Identity, trust_bits: u16, pipe: dev.PipeView) !void {
        const take_end = pipe.pipe.lane(pipe.lane_offset + take_lane);
        const give_end = pipe.pipe.lane(pipe.lane_offset + give_lane);
        var take_future = io.async(serveTake, .{ self, io, id, take_end });
        var give_future = io.async(serveGive, .{ self, io, id, trust_bits, give_end });
        take_future.await(io) catch |err| {
            give_future.cancel(io) catch {};
            return err;
        };
        give_future.await(io) catch |err| {
            take_future.cancel(io) catch {};
            return err;
        };
    }

    /// serveTake draws from the pool and posts to the take lane, forever.
    fn serveTake(self: *Server256, io: std.Io, id: cap.Identity, lane: dev.Pipe.Lane) anyerror!void {
        while (true) {
            const e = try self.take(io, id);
            try lane.produce(io, &e);
        }
    }

    /// serveGive drains the give lane into the pool, forever.
    fn serveGive(self: *Server256, io: std.Io, id: cap.Identity, trust_bits: u16, lane: dev.Pipe.Lane) anyerror!void {
        while (true) {
            var e: Entropy256 = undefined;
            _ = try lane.consume(io, &e);
            try self.give(io, id, e, trust_bits);
        }
    }

    /// Device is a platform entropy source. Each variant is its own source, so
    /// the pool credits each one in its own bucket.
    pub const Device = union(enum) {
        /// rng_seed is QEMU's `/chosen/rng-seed` device-tree property.
        rng_seed: dev.random.RngSeed,

        /// source is the identity the pool credits this device under. The top
        /// of the identity space is reserved for devices, so a device never
        /// collides with a client identity.
        pub fn source(self: Device) cap.Identity {
            return 0xffff_0000 | @as(cap.Identity, @intFromEnum(std.meta.activeTag(self)));
        }
    };

    /// fromDevice credits one draw from a platform device. It reads a fresh
    /// value and gives it under the device's reserved identity, so a device
    /// read repeatedly is still credited only once.
    pub fn fromDevice(self: *Server256, io: std.Io, trust_bits: u16, x: Device) !void {
        switch (x) {
            .rng_seed => |seed| {
                var e: Entropy256 = undefined;
                try seed.fill(&e);
                try self.give(io, x.source(), e, trust_bits);
            },
        }
    }
};

test "serve is a concrete entry point" {
    // Taking the address forces the serve loop and both direction tasks to be
    // analyzed even though the host tests never run them (they need a real
    // concurrent `Io`).
    _ = &Server256.serve;
}
