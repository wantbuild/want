//! blobcache is the content-addressed blob service: a guest posts bytes and
//! gets back the CID that names them, fetches a blob by CID into a buffer it
//! owns, and asks which of a set of CIDs the server already holds.
//!
//! Requests travel over a two-lane `dev.Pipe` using the `AskProtocol`. A
//! request never carries an address: it carries a `Cap.Token` and a window
//! inside it, so the server can only touch memory the caller explicitly
//! granted through the capability server. The token is sealed for this service,
//! so mounting it is the whole authorization check, and the mount reply says
//! how far it reaches, which is what bounds the window.
//!
//! The server keeps a capability mounted between requests (`cache.zig`) so a
//! client that reuses a buffer pays for the mount once, and delegates the
//! actual storage to a `Service`, which is the store behind the wire.

const std = @import("std");
const dev = @import("dev");
const Space = @import("mach").riscv64.Space(.sv48);
const svc = @import("root.zig");

const caps = svc.caps;
const cache = @import("cache.zig");

/// CID is a content identifier: the 32-byte digest of a blob's bytes.
pub const CID = [32]u8;

/// bitmap_bytes is how many bytes the `exists` reply's bitmap occupies: one bit
/// per CID, so 32 bytes name 256 CIDs. It is the largest bitmap that fits
/// without making the response union wider than its `post` member.
pub const bitmap_bytes = 32;

/// Bitmap is the `exists` reply: one little-endian bit per CID, set when that
/// CID is present.
pub const Bitmap = [bitmap_bytes]u8;

/// max_exists is the number of CIDs a bitmap names. The caller may name at
/// most this many (`<= max_exists`), so every bit the request can set has room
/// in the reply's bitmap.
pub const max_exists = bitmap_bytes * 8;

/// Algo names the hash a `post` computes the CID with.
pub const Algo = enum(u8) {
    /// BLAKE3, truncated to its 256-bit digest.
    BLAKE3_256,
    /// An algorithm the peer invented: the server rejects it rather than
    /// guessing.
    _,
};

/// Tag names the blobcache operation a request asks for.
pub const Tag = enum(u32) {
    /// get writes a blob into the caller's buffer.
    get,
    /// post stores the caller's bytes and returns their CID.
    post,
    /// exists reports which of the caller's CIDs are present.
    exists,
    /// identify reports the identity a capability must be sealed for before
    /// this service can mount it.
    identify,
    /// A tag the peer invented: the server rejects it rather than trapping.
    _,
};

/// Get is the `get` payload: the blob to fetch and the window of the caller's
/// buffer to write it into.
pub const Get = extern struct {
    cid: CID = @splat(0),
    /// dst names the caller's buffer, sealed for this service.
    dst: svc.Cap.Token = @splat(0),
    /// offset is where the window starts, measured from the capability's first
    /// page; len is how many bytes it covers.
    offset: u32 = 0,
    len: u32 = 0,
};

/// Post is the `post` payload: the window of the caller's buffer holding the
/// bytes to store, and the hash to name them with.
pub const Post = extern struct {
    /// buf names the caller's buffer, sealed for this service.
    buf: svc.Cap.Token = @splat(0),
    offset: u32 = 0,
    len: u32 = 0,
    algo: Algo = .BLAKE3_256,
};

/// Exists is the `exists` payload: the window of the caller's buffer holding
/// repeated CIDs, and how many there are. The window is `len * 32` bytes long.
pub const Exists = extern struct {
    /// cids names the caller's buffer, sealed for this service.
    cids: svc.Cap.Token = @splat(0),
    offset: u32 = 0,
    /// len is the number of CIDs to read.
    len: u32 = 0,
};

/// ReqBody is one blobcache request: each member is one operation's payload,
/// and the tag says which one is live.
pub const ReqBody = svc.WireUnion(extern union {
    get: Get,
    post: Post,
    exists: Exists,
    identify: void,
}, Tag);

/// WireError is the on-the-wire outcome: `OK` means the request succeeded.
pub const WireError = enum(u8) {
    OK = 0,
    /// The blob is not in the store.
    NotFound = 1,
    /// The destination is smaller than the blob, so nothing was written.
    ShortBuffer = 2,
    /// The request asked to move more bytes than one request may carry, or
    /// named more CIDs than the reply's bitmap can hold.
    TooLarge = 3,
    /// The window is not inside the capability.
    OutOfBounds = 4,
    /// The capability server would not mount the token.
    CapRejected = 5,
    /// The request named a hash this build does not compute.
    BadAlgo = 6,
    /// The store failed in a way the wire does not name.
    Failed = 7,
    /// A tag this build does not know.
    Unknown = 8,
    _,

    /// asError turns a wire code into the client's error set.
    pub fn asError(self: WireError) Error!void {
        return switch (self) {
            .OK => {},
            .NotFound => error.NotFound,
            .ShortBuffer => error.ShortBuffer,
            .TooLarge => error.TooLarge,
            .OutOfBounds => error.OutOfBounds,
            .CapRejected => error.CapRejected,
            .BadAlgo => error.BadAlgo,
            .Unknown => error.UnknownOp,
            // Including a code this build does not know.
            else => error.StoreFailed,
        };
    }
};

/// Error is what a client call reports besides the transport's own errors.
pub const Error = error{
    NotFound,
    ShortBuffer,
    TooLarge,
    OutOfBounds,
    CapRejected,
    BadAlgo,
    UnknownOp,
    StoreFailed,
};

/// RespBody reports the outcome: a `get` writes `len` bytes, a `post` returns
/// the CID the bytes hash to, `exists` returns the bitmap of present CIDs, and
/// `identify` reports the identity the server mounts for.
pub const RespBody = extern union {
    pub const GetResp = svc.Fallible(u32, WireError);
    pub const PostResp = svc.Fallible(CID, WireError);
    pub const ExistsResp = svc.Fallible(Bitmap, WireError);

    get: GetResp,
    post: PostResp,
    exists: ExistsResp,
    identify: caps.Identity,
};

pub const proto = svc.AskProtocol(ReqBody, RespBody, false);

/// Request and Response are the wire messages this service speaks.
pub const Request = proto.Request;
pub const Response = proto.Response;

/// pipe_size is the byte footprint a blobcache pipe needs; the caller maps or
/// reserves that many bytes at the pipe address.
pub const pipe_size = proto.pipe_size;

/// serverPipe is the server's view of the pipe in `queue_mem`.
pub fn serverPipe(queue_mem: []const u8) dev.Pipe.InitError!dev.Pipe {
    return dev.Pipe.init(queue_mem, &proto.server_lanes);
}

/// Service is the trusted side's storage: the piece that actually holds blobs
/// and computes their CIDs. The server is transport; the Service is policy. It
/// is the same shape as the other handler interfaces in the service layer: an
/// erased context and a table of function pointers.
pub const Service = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// post stores `data` and returns the CID `algo` names it by. A remote
        /// implementation ignores `io` and forwards the request.
        post: *const fn (userdata: ?*anyopaque, io: std.Io, algo: Algo, data: []const u8) anyerror!CID,
        /// get copies the blob named by `cid` into `dst` and returns its
        /// length. A blob larger than `dst` is `error.ShortBuffer`, not a
        /// silent truncation; a missing blob is `error.BlobNotFound`.
        get: *const fn (userdata: ?*anyopaque, io: std.Io, cid: CID, dst: []u8) anyerror!usize,
        /// exists returns one bit per CID, in the order given.
        exists: *const fn (userdata: ?*anyopaque, io: std.Io, cids: []const CID) anyerror!Bitmap,
    };

    /// init erases a concrete store and its context.
    pub fn init(userdata: ?*anyopaque, vtable: *const VTable) Service {
        return .{ .userdata = userdata, .vtable = vtable };
    }

    pub fn post(self: Service, io: std.Io, algo: Algo, data: []const u8) anyerror!CID {
        return self.vtable.post(self.userdata, io, algo, data);
    }

    pub fn get(self: Service, io: std.Io, cid: CID, dst: []u8) anyerror!usize {
        return self.vtable.get(self.userdata, io, cid, dst);
    }

    pub fn exists(self: Service, io: std.Io, cids: []const CID) anyerror!Bitmap {
        return self.vtable.exists(self.userdata, io, cids);
    }
};

/// Client implements the guest side of blobcache. It turns a buffer into a
/// capability the service may mount, remembers the token for buffers it has
/// used before, and asks over the protocol `Service` it was given.
pub const Client = struct {
    /// pipe_config describes the queue memory this client's pipe needs.
    pub const pipe_config = proto.client_config;

    /// max_grants bounds the tokens kept for reuse. A program that reuses the
    /// same few buffers stays inside it; one that rotates through more buffers
    /// re-grants, which costs one mint_space and one transfer.
    const max_grants = 8;

    /// Grant is a minted capability for a buffer: the page base it starts at,
    /// how many pages it covers, and the token sealed for the service.
    const Grant = struct {
        base: u64 = 0,
        pages: u64 = 0,
        tok: caps.Cap.Token = @splat(0),
        used: bool = false,
        last_used: u64 = 0,
    };

    transport: proto.Service,
    /// caps is how a buffer becomes a capability: mint_space in this address
    /// space, then transfer it to the service's identity.
    caps: *caps.Client,
    /// dest is the service's identity, asked for once.
    dest: caps.Identity = 0,
    grants: [max_grants]Grant = @splat(.{}),
    grant_tick: u64 = 0,

    /// init wraps a transport and the capability client the buffers are granted
    /// through.
    pub fn init(transport: proto.Service, caps_client: *caps.Client) Client {
        return .{ .transport = transport, .caps = caps_client };
    }

    /// deinit releases the transport behind the client.
    pub fn deinit(self: *Client, io: std.Io) void {
        self.transport.deinit(io);
    }

    /// identify returns the identity this service's capabilities must be sealed
    /// for, asking the service once and remembering it.
    pub fn identify(self: *Client, io: std.Io) !caps.Identity {
        if (self.dest != 0) return self.dest;
        const r = try self.transport.ask(io, .{ .tag = .identify, .data = .{ .identify = {} } });
        self.dest = r.identify;
        return self.dest;
    }

    /// post stores `data` and returns the CID it is named by under `algo`.
    pub fn post(self: *Client, io: std.Io, data: []const u8, algo: Algo) !CID {
        const g = try self.grant(io, data);
        const r = try self.transport.ask(io, .{ .tag = .post, .data = .{ .post = .{
            .buf = g.tok,
            .offset = @intCast(@intFromPtr(data.ptr) - g.base),
            .len = @intCast(data.len),
            .algo = algo,
        } } });
        try r.post.err.asError();
        return r.post.payload;
    }

    /// get copies the blob named by `cid` into `dst` and returns its length. A
    /// blob larger than `dst` is an error, not a silent truncation.
    pub fn get(self: *Client, io: std.Io, cid: CID, dst: []u8) !usize {
        const g = try self.grant(io, dst);
        const r = try self.transport.ask(io, .{ .tag = .get, .data = .{ .get = .{
            .cid = cid,
            .dst = g.tok,
            .offset = @intCast(@intFromPtr(dst.ptr) - g.base),
            .len = @intCast(dst.len),
        } } });
        try r.get.err.asError();
        return r.get.payload;
    }

    /// exists reports, for each CID in `cids`, whether the service holds it.
    pub fn exists(self: *Client, io: std.Io, cids: []const CID) !Bitmap {
        if (cids.len > max_exists) return error.TooLarge;
        if (cids.len == 0) return @splat(0);
        const bytes = std.mem.sliceAsBytes(cids);
        const g = try self.grant(io, bytes);
        const r = try self.transport.ask(io, .{ .tag = .exists, .data = .{ .exists = .{
            .cids = g.tok,
            .offset = @intCast(@intFromPtr(bytes.ptr) - g.base),
            .len = @intCast(cids.len),
        } } });
        try r.exists.err.asError();
        return r.exists.payload;
    }

    /// grant returns a token for the pages covering `buf`, minting and
    /// transferring it the first time and reusing it after that.
    fn grant(self: *Client, io: std.Io, buf: []const u8) !Grant {
        const base = alignBack(@intFromPtr(buf.ptr));
        const pages = @max(1, (parseOffset(@intFromPtr(buf.ptr)) + buf.len + Space.PAGE_BYTES - 1) / Space.PAGE_BYTES);

        self.grant_tick += 1;
        for (&self.grants) |*g| {
            if (g.used and g.base == base and g.pages == pages) {
                g.last_used = self.grant_tick;
                return g.*;
            }
        }

        // The pages are named in this address space and sealed for the
        // service, which is the only identity that has to be able to open them.
        const dest = try self.identify(io);
        const mine = try self.caps.mint_space(io, base, pages * Space.PAGE_BYTES);
        const tok = try self.caps.transfer(io, mine, dest);

        const slot = self.grantSlot();
        self.grants[slot] = .{
            .base = base,
            .pages = pages,
            .tok = tok,
            .used = true,
            .last_used = self.grant_tick,
        };
        return self.grants[slot];
    }

    /// grantSlot is the grant to reuse: a free one, or the least recently used.
    fn grantSlot(self: *Client) usize {
        var pick: usize = 0;
        for (self.grants, 0..) |g, i| {
            if (!g.used) return i;
            if (g.last_used < self.grants[pick].last_used) pick = i;
        }
        return pick;
    }

    fn alignBack(addr: u64) u64 {
        return addr & ~(Space.PAGE_BYTES - 1);
    }

    fn parseOffset(addr: u64) u64 {
        return addr - alignBack(addr);
    }
};

/// Server is the trusted side: it owns an address space of its own, mounts the
/// caller's capabilities into it, and works through that. It never needs the
/// caller's space, and it never reads a token.
pub const Server = struct {
    /// pipe_config describes the queue memory this server's pipe needs.
    pub const pipe_config = proto.server_config;

    /// Config sizes the service.
    pub const Config = struct {
        /// max_transfer is the most bytes one request may move or mount.
        max_transfer: u64 = 16 * Space.PAGE_BYTES,
        /// cache_entries is how many capabilities stay mounted between calls.
        cache_entries: usize = 4,
    };

    a: std.mem.Allocator,
    /// service is the store the blobs live in. The server keeps only the pipe
    /// and the mounts; the service keeps the bytes.
    service: Service,
    /// caps speaks to the capability server that owns `space`, and is the
    /// identity this service publishes: tokens are sealed for it.
    caps: *caps.Client,
    /// space is the service's own address space: only the cache's mounts live
    /// in it. The caller owns it (the capability server that mounts for this
    /// service holds the same one) and keeps it alive as long as the server.
    space: *Space,
    mount_cache: cache.Cache,
    config: Config,
    pipe: dev.Pipe,
    asker: proto.Server,
    /// io is set by `serveOne` so the handler can reach the store and the
    /// capability client.
    io: std.Io = undefined,
    identity: ?caps.Identity = null,
    /// staging is the bounce buffer a `get` reads a blob into before copying it
    /// page by page into the caller's capability. It is `max_transfer` long
    /// and allocated once, so serving a request never allocates.
    staging: []u8,

    /// init returns a Server for the pipe in `queue_mem`. `service` is the
    /// store the blobs live in, and `space` is the address space the server
    /// mounts into; the caller keeps both alive. Nothing the server holds
    /// points back at itself, so it can be built and returned by value.
    pub fn init(
        a: std.mem.Allocator,
        service: Service,
        cap_client: *caps.Client,
        space: *Space,
        config: Config,
        queue_mem: []const u8,
    ) !Server {
        // The mounts start well clear of anything a real address space uses:
        // this space holds nothing but them.
        const base: u64 = 0x8000_0000_0000;
        const pipe = try dev.Pipe.init(queue_mem, &proto.server_lanes);
        const staging = try a.alloc(u8, @intCast(config.max_transfer));
        errdefer a.free(staging);
        return .{
            .a = a,
            .service = service,
            .caps = cap_client,
            .space = space,
            .mount_cache = try cache.Cache.init(a, cap_client, base, .{ .entries = config.cache_entries }),
            .config = config,
            .pipe = pipe,
            .asker = .init(pipe),
            .staging = staging,
        };
    }

    /// deinit unmounts what is still cached, releases the staging buffer, and
    /// forgets the server.
    pub fn deinit(self: *Server, io: std.Io) void {
        self.mount_cache.deinit(io);
        self.a.free(self.staging);
        self.* = undefined;
    }

    /// serveOne blocks for one request and applies it.
    pub fn serveOne(self: *Server, io: std.Io) !void {
        self.io = io;
        return self.asker.serveOne(io, self, handle);
    }

    fn handle(ctx: *anyopaque, req_id: u64, req: ReqBody) ?RespBody {
        _ = req_id;
        const self: *Server = @ptrCast(@alignCast(ctx));
        return switch (req.tag) {
            .get => self.get(req.data.get),
            .post => self.post(req.data.post),
            .exists => self.exists(req.data.exists),
            .identify => .{ .identify = self.identify() },
            else => .{ .get = .{ .payload = 0, .err = .Unknown } },
        };
    }

    /// identify is the identity a client must seal its capabilities for: this
    /// service's, as the capability server sees it.
    fn identify(self: *Server) caps.Identity {
        if (self.identity) |id| return id;
        const who = self.caps.whoami(self.io) catch return 0;
        self.identity = who.id;
        return who.id;
    }

    fn get(self: *Server, req: Get) RespBody {
        const mounted = switch (self.region(req.dst, req.offset, req.len)) {
            .region => |r| r,
            .reject => |code| return .{ .get = .{ .payload = 0, .err = code } },
        };
        const len: usize = req.len;
        const n = self.service.get(self.io, req.cid, self.staging[0..len]) catch |err|
            return .{ .get = .{ .payload = 0, .err = storeError(err) } };
        self.space.copyIn(mounted.at + @as(u64, req.offset), self.staging[0..n]) catch
            return .{ .get = .{ .payload = 0, .err = .OutOfBounds } };
        return .{ .get = .{ .payload = @intCast(n), .err = .OK } };
    }

    fn post(self: *Server, req: Post) RespBody {
        if (req.algo != .BLAKE3_256)
            return .{ .post = .{ .payload = @splat(0), .err = .BadAlgo } };
        const mounted = switch (self.region(req.buf, req.offset, req.len)) {
            .region => |r| r,
            .reject => |code| return .{ .post = .{ .payload = @splat(0), .err = code } },
        };
        const len: usize = req.len;
        self.space.copyOut(self.staging[0..len], mounted.at + @as(u64, req.offset)) catch
            return .{ .post = .{ .payload = @splat(0), .err = .OutOfBounds } };
        const cid = self.service.post(self.io, req.algo, self.staging[0..len]) catch |err|
            return .{ .post = .{ .payload = @splat(0), .err = storeError(err) } };
        return .{ .post = .{ .payload = cid, .err = .OK } };
    }

    fn exists(self: *Server, req: Exists) RespBody {
        if (req.len > max_exists)
            return .{ .exists = .{ .payload = @splat(0), .err = .TooLarge } };
        const bytes: u64 = @as(u64, req.len) * @sizeOf(CID);
        const mounted = switch (self.region(req.cids, req.offset, bytes)) {
            .region => |r| r,
            .reject => |code| return .{ .exists = .{ .payload = @splat(0), .err = code } },
        };
        const n: usize = @intCast(bytes);
        self.space.copyOut(self.staging[0..n], mounted.at + @as(u64, req.offset)) catch
            return .{ .exists = .{ .payload = @splat(0), .err = .OutOfBounds } };
        const cids = std.mem.bytesAsSlice(CID, self.staging[0..n]);
        const bitmap = self.service.exists(self.io, cids) catch |err|
            return .{ .exists = .{ .payload = @splat(0), .err = storeError(err) } };
        return .{ .exists = .{ .payload = bitmap, .err = .OK } };
    }

    /// region mounts the request's capability, if it is not mounted already,
    /// and checks that the requested window lies inside it. On failure it
    /// returns the wire code to report.
    fn region(self: *Server, tok: caps.Cap.Token, offset: u32, len: u64) union(enum) {
        region: cache.Region,
        reject: WireError,
    } {
        if (len > self.config.max_transfer) return .{ .reject = .TooLarge };
        const r = self.mount_cache.get(self.io, tok) catch return .{ .reject = .CapRejected };
        // The mount reply is the authority, not the caller's claim.
        const end = std.math.add(u64, @as(u64, offset), len) catch return .{ .reject = .OutOfBounds };
        if (end > r.len) return .{ .reject = .OutOfBounds };
        return .{ .region = r };
    }
};

/// storeError maps a store's error onto the wire. A blob that is missing or
/// larger than the destination has a name; everything else is `Failed`, since
/// the wire does not carry the store's whole error set.
fn storeError(err: anyerror) WireError {
    return switch (err) {
        error.BlobNotFound => .NotFound,
        error.ShortBuffer => .ShortBuffer,
        else => .Failed,
    };
}
