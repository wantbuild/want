//! cap is the capability service's remaining operations: it reseals a token
//! for another identity (`transfer`) and reports how many bytes a memory
//! capability covers (`mem_size`). The trusted server holds the secret, so only
//! it can open or forge a token; a holder can pass one around but cannot read
//! or change the fields.
//!
//! Requests travel over a two-lane `dev.Pipe` using the `AskProtocol`. The
//! identity, compute, and page-table operations that used to live here now sit
//! on the kernel and page-table services.

const std = @import("std");
const dev = @import("dnu/dev");
const Space = @import("dnu/mach").Space;
const svc = @import("root.zig");
const mach = @import("dnu/mach");

/// Identity identifies a principal (a hart, task, or address space owner).
pub const Identity = u32;

// MemPrefix refers to a prefix of memory.
// It is intended to be agnostic to the page size.
// Depending on the page size of the system, certain values of MemPrefix
// may be invalid.
pub const MemPrefix = packed struct(u64) {
    /// start is the first byte address of the region.
    start: u58,
    /// log_size is the log2 of the region's size in bytes.
    log_size: u6,

    /// bytes is the region's size, `2^log_size`.
    pub fn bytes(self: MemPrefix) u64 {
        return @as(u64, 1) << self.log_size;
    }

    /// end is one past the region's last byte address.
    pub fn end(self: MemPrefix) u64 {
        return @as(u64, self.start) + self.bytes();
    }

    pub fn size(self: MemPrefix) u64 {
        return 1 << self.log_size;
    }
};

/// ComputeSlice is a fraction of the total compute available
/// core is the id of the CPU core.
/// slot is the offset in a round-robin scheduling loop.
/// slot: 0, bits: 0 is the whole slice.
/// There is 1 0 bit slot
/// There are 2 1 bit slots.
/// There are 4 2 bit slots, etc.
/// Time can only be divided from the current slot, and TimeSlices form a tree.
pub const ComputeSlice = packed struct(u96) {
    core: u32 = 0,
    slice: ThreadSlice = .{},

    pub fn all(core_id: u32) ComputeSlice {
        return .{ .core = core_id, .slice = ThreadSlice.all() };
    }
};

/// ThreadSlice is a timeslice from a single hardware thread.
/// The HART's total capacity is MAX_UINT32 units.
/// Phase controls where in the loop, len is how many units.
pub const ThreadSlice = packed struct(u64) {
    phase: u32 = 0,
    len: u32 = 0,

    pub fn all() ThreadSlice {
        return .{ .phase = 0, .len = std.math.maxInt(u32) };
    }

    pub fn start(self: ThreadSlice) u32 {
        return self.phase;
    }

    pub fn end(self: ThreadSlice) u32 {
        return self.phase +% self.len;
    }
};

/// PttNode is the plaintext of a page-table-node capability: a run of
/// contiguous page-table nodes starting at the hardware address `base`, all at
/// the same radix `level` (0 is the leaf level). It lives here, with the
/// capability plaintext, so the page-table service can depend on it without
/// depending back up on this one.
pub const PttNode = packed struct {
    /// base is the hardware address of the first node page.
    base: u58 = 0,
    /// count is how many contiguous node pages the capability names.
    count: u16 = 0,
    /// level is the radix level every node in the run sits at.
    level: u4 = 0,
    /// read, write, and execute are the permission bits a `ptnode_get`
    /// constructs a child capability with.
    read: bool = true,
    write: bool = true,
    execute: bool = true,
    _pad: u44 = 0,
};

/// Cap is the plaintext of a capability
pub const Cap = packed struct(u128) {
    target: Target,
    tag: Type,

    pub const Target = packed union(u125) {
        /// frames is a prefix of hardware frames: RAM or device MMIO.
        frames: packed struct {
            prefix: MemPrefix,
            read: bool,
            write: bool,
            execute: bool,
            /// peek allows reading the hardware address prefix through `cap.peek`.
            peek: bool = false,
            /// refcount allows reading the frame's mount reference count.
            refcount: bool = false,
            _pad: u56 = 0,
        },
        /// iden names a principal rather than a range. A packed union's fields
        /// all have to be the backing width, so the identity is padded out to
        /// it.
        iden: packed struct {
            id: Identity,
            /// allows this identity to be run.
            exec: bool,
            /// allows memory to be mounted into this identity's space
            mount: bool,
            /// allows memory to be unmounted from this identity's space
            unmount: bool,
            /// allows this identity's thread state to be read.
            get_state: bool,
            /// allows this identity's thread state to be installed.
            set_state: bool,
            /// allows this identity to be destroyed.
            destroy: bool,
            /// allows reading and installing this identity's page-table root.
            root: bool = false,
            _pad: u86 = 0,
        },
        /// time names a fraction of a core's compute.
        time: packed struct {
            /// slice is a fraction of the total compute.
            slice: ComputeSlice,
            /// allows calling sched_get on this time slice to see what is scheduled.
            read: bool,
            /// allows writing to the scheduler
            write: bool,
            _pad: u27 = 0,
        },
        /// irq names a device interrupt line. A holder may bind it to a futex
        /// word, turning an interrupt on the line into a wake without ever
        /// handling the interrupt in userspace.
        irq: packed struct {
            irq: u32,
            /// bind allows binding the line to a guest wake word.
            bind: bool = false,
            /// peek allows reading the line number.
            peek: bool = false,
            _pad: u91 = 0,
        },
        /// doorbell names a guest -> device line. A holder may notify it, and
        /// a device-side holder may watch it.
        doorbell: packed struct {
            line: u32,
            /// notify allows asserting the line toward the device.
            notify: bool = false,
            /// watch allows binding/watching the line on the device side.
            watch: bool = false,
            /// peek allows reading the line number.
            peek: bool = false,
            _pad: u90 = 0,
        },
        /// ptnode names a run of page-table nodes.
        ptnode: PttNode,
    };
    pub const Type = enum(u3) {
        iden,
        /// span of memory
        mem,
        /// a fraction of a core's compute
        time,
        /// a device interrupt line
        irq,
        /// a run of page-table nodes
        ptnode,
        /// a guest -> device notification line
        doorbell,
    };

    /// Token is the sealed form of a `Cap`: 16 bytes of ciphertext followed by
    /// a 16-byte authentication tag.
    ///
    /// It is sealed with AES-256-SIV, a deterministic authenticated-encryption
    /// mode from the standard library (CBC-MAC plus CTR), so the token needs no
    /// nonce and no hand-written block-cipher plumbing. Since the tag is
    /// derived from the plaintext, the same capability under the same identity
    /// key always yields the same token, while any modified token fails
    /// authentication.
    pub const Token = [32]u8;
    /// Cipher is the deterministic AEAD the token is sealed with.
    pub const Cipher = std.crypto.aead.aes_siv.Aes256Siv;
    /// tag_length is the authentication tag, carried in the token's second half.
    pub const tag_length = Cipher.tag_length;
    /// key_length is the SIV key: two AES-256 keys.
    pub const key_length = Cipher.key_length;
    /// ad is the associated data: a domain tag that keeps capability tokens
    /// from being valid in any other SIV use of the same key.
    const ad = "dnu.cap.v1";

    /// encrypt seals the capability under `key`.
    pub fn encrypt(self: Cap, key: *const [key_length]u8) Token {
        const plain: [16]u8 = @bitCast(self);
        var tok: Token = undefined;
        Cipher.encrypt(tok[0..16], tok[16..32], &plain, ad, null, key.*);
        return tok;
    }

    /// decrypt opens a token sealed under `key`, returning
    /// `AuthenticationFailed` if the tag does not verify.
    pub fn decrypt(key: *const [key_length]u8, tok: Token) !Cap {
        var plain: [16]u8 = undefined;
        Cipher.decrypt(&plain, tok[0..16], tok[16..32].*, ad, null, key.*) catch
            return error.AuthenticationFailed;
        return @bitCast(plain);
    }
};

pub fn deriveKey(secret: *[32]u8, iden: Identity) [Cap.key_length]u8 {
    var ret: [Cap.key_length]u8 = undefined;
    const iden_bytes: [4]u8 = @bitCast(iden);
    std.crypto.hash.blake2.Blake2b512.hash(&iden_bytes, &ret, .{ .key = secret });
    return ret;
}

/// Tag names the capability operation a request asks for. The names match the
/// payload members of `ReqBody`.
pub const Tag = enum(u32) {
    /// transfer hands a capability token to another identity.
    transfer,
    /// mem_size reports how many bytes a memory capability covers.
    mem_size,
    /// peek reports the hardware address prefix a frame capability names.
    peek,
    /// A tag the peer invented: the server rejects it rather than trapping.
    _,
};

/// Protocol builds the wire types for a capability service whose thread
/// operations carry `Thread`. A `Client` always uses the current
/// architecture's; a `Server` is instantiated with the architecture of the peer
/// it serves, so the two ends of one pipe agree on the layout.
const Protocol = struct {
    pub const ReqBody = svc.WireUnion(extern union {
        transfer: extern struct {
            tok: Cap.Token,
            dest: Identity,
        },
        /// mem_size names the memory capability whose width is asked for.
        mem_size: extern struct {
            frame: Cap.Token,
        },
        /// peek names the frame capability whose hardware prefix is asked for.
        peek: extern struct {
            frame: Cap.Token,
        },
    }, Tag);

    pub const RespBody = extern union {
        /// Transfer reports the capability resealed for the destination.
        pub const Transfer = svc.Fallible(Cap.Token, WireError);
        pub const MemSize = svc.Fallible(u64, WireError);
        pub const Peek = svc.Fallible(MemPrefix, WireError);

        transfer: Transfer,
        mem_size: MemSize,
        peek: Peek,
    };

    pub const proto = svc.AskProtocol(@This().ReqBody, @This().RespBody, false);
    pub const Request = @This().proto.Request;
    pub const Response = @This().proto.Response;

    /// client_lanes, server_lanes, client_config, server_config, and
    /// pipe_size describe the whole capability pipe. The one-way notify
    /// lane now belongs to the watch service, so the ask lanes start at
    /// zero.
    pub const client_lanes = @This().proto.client_lanes;
    pub const server_lanes = @This().proto.server_lanes;
    pub const client_config = dev.Pipe.Config{ .lanes = &@This().client_lanes };
    pub const server_config = dev.Pipe.Config{ .lanes = &@This().server_lanes };
    pub const pipe_size = client_config.size();
};

/// Error is what the client reports for a rejected request.
pub const Error = error{
    /// The token does not authenticate under this identity's key, or does not
    /// name a span of memory.
    CapDecryptFailed,
    /// The range is not mapped in the server's address space.
    NotMapped,
    /// The range's pages are not contiguous in hardware, so one span cannot
    /// name them.
    NotContiguous,
    /// A mount was asked for where pages are already mapped.
    AlreadyMapped,
    /// Retired: a `Region` is page-aligned by construction. The code is kept so
    /// the wire numbering does not shift.
    Misaligned,
    /// `unmount` was asked for an address that is not a mount's start.
    NotMounted,
    /// `unsched` was asked for an identity that is not at that timeslice.
    NotScheduled,
    /// A timeslice split was asked for at an offset outside the slice.
    BadSlice,
    /// `waitFor` named an identity that has been destroyed, so its exit status
    /// is gone. A creator must wait before it destroys.
    Destroyed,
    /// The capability does not grant the permission the operation needs.
    PermissionDenied,
    /// A bounded structure the server owns could not grow.
    OutOfMemory,
    /// A page moved between kernel and userspace while it was still
    /// referenced, or a node was destroyed while a tree still pointed at it.
    NotEmpty,
    /// A ptnode index, slot, or level is out of range or inconsistent.
    BadIndex,
    /// The watch store cannot free the requested pages while watches are live;
    /// reset it first.
    NoEmptyPages,
    /// The identity has no compute scheduled in the requested core and window.
    NoComputeFound,
    /// The server does not implement the operation (a machine-mode launcher
    /// has no `whoami`, for instance).
    NotAvailable,
};

/// WireError is the on-the-wire error code: `OK` means the request succeeded.
pub const WireError = enum(u8) {
    OK = 0,
    CapDecryptFailed = 1,
    NotMapped = 2,
    NotContiguous = 3,
    AlreadyMapped = 4,
    Misaligned = 5,
    NotMounted = 6,
    NotScheduled = 7,
    PermissionDenied = 8,
    BadSlice = 9,
    Destroyed = 10,
    OutOfMemory = 11,
    NotEmpty = 12,
    BadIndex = 13,
    NoEmptyPages = 14,
    NoComputeFound = 15,
    NotAvailable = 16,
    _,

    /// asError turns a wire code into the client's error set.
    pub fn asError(self: WireError) Error!void {
        return switch (self) {
            .OK => {},
            .NotMapped => error.NotMapped,
            .NotContiguous => error.NotContiguous,
            .AlreadyMapped => error.AlreadyMapped,
            .Misaligned => error.Misaligned,
            .NotMounted => error.NotMounted,
            .NotScheduled => error.NotScheduled,
            .PermissionDenied => error.PermissionDenied,
            .BadSlice => error.BadSlice,
            .Destroyed => error.Destroyed,
            .OutOfMemory => error.OutOfMemory,
            .NotEmpty => error.NotEmpty,
            .BadIndex => error.BadIndex,
            .NoEmptyPages => error.NoEmptyPages,
            .NoComputeFound => error.NoComputeFound,
            .NotAvailable => error.NotAvailable,
            // Including a code this build does not know.
            else => error.CapDecryptFailed,
        };
    }

    /// init turns a client error back into a wire code.
    pub fn init(e: Error) WireError {
        return switch (e) {
            error.CapDecryptFailed => .CapDecryptFailed,
            error.NotMapped => .NotMapped,
            error.NotContiguous => .NotContiguous,
            error.AlreadyMapped => .AlreadyMapped,
            error.Misaligned => .Misaligned,
            error.NotMounted => .NotMounted,
            error.NotScheduled => .NotScheduled,
            error.PermissionDenied => .PermissionDenied,
            error.BadSlice => .BadSlice,
            error.Destroyed => .Destroyed,
            error.OutOfMemory => .OutOfMemory,
            error.NotEmpty => .NotEmpty,
            error.BadIndex => .BadIndex,
            error.NoEmptyPages => .NoEmptyPages,
            error.NoComputeFound => .NoComputeFound,
            error.NotAvailable => .NotAvailable,
        };
    }

    /// initSpace turns a `Space` rejection into a wire code. Anything else the
    /// space can fail with (a map that cannot grow) is reported as the generic
    /// rejection.
    fn initSpace(e: anyerror) WireError {
        return switch (e) {
            error.PageNotMapped, error.OutOfBounds, error.BadAddress => .NotMapped,
            error.PageAlreadyMapped => .AlreadyMapped,
            error.NotMounted => .NotMounted,
            else => .CapDecryptFailed,
        };
    }
};

/// The client speaks the current architecture's protocol.
pub const ReqBody = Protocol.ReqBody;
pub const RespBody = Protocol.RespBody;
pub const proto = Protocol.proto;
/// client_lanes and server_lanes describe the whole capability pipe.
pub const client_lanes = Protocol.client_lanes;
pub const server_lanes = Protocol.server_lanes;

/// SendError is what a client call can report: the transport errors of the
/// protocol, plus the capability's own rejections.
pub const SendError = proto.Error || Error;

/// Request and Response are the wire messages this service speaks.
pub const Request = proto.Request;
pub const Response = proto.Response;

/// pipe_size is the byte footprint a capability pipe needs.
pub const pipe_size = Protocol.pipe_size;

/// serverPipe is the server's view of the pipe in `queue_mem`.
pub fn serverPipe(queue_mem: []const u8) dev.Pipe.InitError!dev.Pipe {
    return dev.Pipe.init(queue_mem, &server_lanes);
}

/// Client is the guest side of the capability service. It asks over the
/// protocol `Service` it was given, so it works over any transport.
pub const Client = struct {
    /// pipe_config describes the queue memory this client's pipe needs.
    pub const pipe_config = Protocol.client_config;

    transport: proto.Service,

    /// init wraps a transport for the capability protocol.
    pub fn init(transport: proto.Service) Client {
        return .{ .transport = transport };
    }

    /// service returns the type-erased transport this client asks over. It is
    /// implemented by the client (and, through it, by the pipe).
    pub fn service(self: *Client) proto.Service {
        return self.transport;
    }

    /// deinit releases the transport behind the service.
    pub fn deinit(self: *Client, io: std.Io) void {
        self.transport.deinit(io);
    }

    /// replyWake is the reply lane's head cursor, the word that changes when a
    /// reply arrives.
    pub fn replyWake(self: *Client) *const u64 {
        return self.transport.wakeWord();
    }

    /// memSize reports how many bytes the memory capability `frame` covers.
    pub fn memSize(self: *Client, io: std.Io, frame: Cap.Token) SendError!u64 {
        const r = try self.transport.ask(io, .{
            .tag = .mem_size,
            .data = .{ .mem_size = .{ .frame = frame } },
        });
        try r.mem_size.err.asError();
        return r.mem_size.payload;
    }

    /// peek reports the hardware address prefix named by `frame`. The
    /// capability must carry the `peek` permission bit.
    pub fn peek(self: *Client, io: std.Io, frame: Cap.Token) SendError!MemPrefix {
        const r = try self.transport.ask(io, .{
            .tag = .peek,
            .data = .{ .peek = .{ .frame = frame } },
        });
        try r.peek.err.asError();
        return r.peek.payload;
    }

    /// transfer reseals `tok` for `dest` and returns the new token.
    pub fn transfer(self: *Client, io: std.Io, tok: Cap.Token, dest: Identity) SendError!Cap.Token {
        const r = try self.transport.ask(io, .{
            .tag = .transfer,
            .data = .{ .transfer = .{ .tok = tok, .dest = dest } },
        });
        try r.transfer.err.asError();
        return r.transfer.payload;
    }
};

/// Service is the environment's side of the capability service. It is the
/// same shape as every other handler interface in the service layer: an
/// erased context and a table of function pointers. `Thread` is the hart
/// state its peer uses, so a server for another machine instantiates the
/// service with that machine's state.
pub const Service = struct {
    const Self = @This();
    ctx: ?*anyopaque,
    vtable: *const VTable,

    /// transfer and mem_size are answered by the server itself, so the
    /// capability handler has no operations left to delegate.
    pub const VTable = struct {};

    /// init erases a concrete handler and its context.
    pub fn init(ctx: ?*anyopaque, vtable: *const VTable) Self {
        return .{ .ctx = ctx, .vtable = vtable };
    }
};

/// Server is the trusted side: it holds the secret and the identity, so it can
/// seal and open capabilities and answer `whoami`. Everything that touches an
/// address space or makes an identity goes to the `Service`.
///
/// `Server` is generic over `Thread`, the hart state its peer uses. A server
/// that serves a machine other than the one it runs on is instantiated with
/// that machine's state, so the two ends of a pipe agree on the layout.
pub const Server = struct {
    const P = Protocol;
    /// pipe_config describes the queue memory this server's pipe needs.
    pub const pipe_config = P.server_config;
    /// Request and Response are this server's wire messages.
    pub const Request = P.Request;
    pub const Response = P.Response;

    pipe: dev.Pipe,
    secret: *[32]u8,
    id: Identity,
    /// mu serializes the pipe: several cores may service the same
    /// environment at once.
    mu: std.atomic.Mutex = .unlocked,
    /// asker synchronizes access to the pipe. It holds no context of its own,
    /// so it can be built in `init` even though the Server is returned by value.
    asker: P.proto.Server,
    /// service answers every operation that needs state the server does not
    /// have: the address space and the identities.
    service: Service,

    /// serverPipe is this server's view of the pipe in `queue_mem`. It is the
    /// server-lane view for this server's own `Thread`, so a caller can drive a
    /// server directly (peek its requests) without mixing architectures.
    pub fn serverPipe(queue_mem: []const u8) dev.Pipe.InitError!dev.Pipe {
        return dev.Pipe.init(queue_mem, &P.server_lanes);
    }

    fn lock(self: *@This()) void {
        while (!self.mu.tryLock()) {
            mach.serviceTlbShootdown();
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *@This()) void {
        self.mu.unlock();
    }

    /// initOn returns a Server whose request and reply lanes sit at `base` in
    /// `pipe`, so a shared pipe can carry the capability lanes after another
    /// service's. Every operation that needs the environment's address space or
    /// identities goes to `service`.
    pub fn initOn(secret: *[32]u8, id: Identity, pipe: dev.Pipe, base: usize, service: Service) @This() {
        return .{ .secret = secret, .id = id, .service = service, .pipe = pipe, .asker = .initOn(pipe, base) };
    }

    /// init returns a Server for the pipe in `queue_mem`. Every operation that
    /// needs the environment's address space or identities goes to `handler`.
    pub fn init(secret: *[32]u8, id: Identity, queue_mem: []const u8, service: Service) dev.Pipe.InitError!@This() {
        const pipe = try dev.Pipe.init(queue_mem, &P.server_lanes);
        return initOn(secret, id, pipe, 0, service);
    }

    /// serveOne blocks for one request and applies it.
    pub fn serveOne(self: *@This(), io: std.Io) !void {
        return self.asker.serveOne(io, self, serveHandle);
    }

    /// serveOneNB serves one pending request without waiting for a request or
    /// `std.Io`, returning whether it made progress. The server lock is taken
    /// blocking: several cores may service the same environment at once, and a
    /// tryLock here can lose the request to a concurrent driver.
    pub fn serveOneNB(self: *@This()) bool {
        self.lock();
        defer self.unlock();
        // Do not consume a request we cannot answer: a full reply lane would
        // drop the reply and hang the client.
        if (!self.pipe.lane(self.asker.base + 1).hasRoom(@sizeOf(P.Response))) return false;
        var request: P.Request = undefined;
        if (self.pipe.lane(self.asker.base).tryConsume(std.mem.asBytes(&request)) == null) return false;
        const body = serveHandle(self, request.req_id, request.body) orelse return true;
        const response = P.Response{ .req_id = request.req_id, .body = body };
        _ = self.pipe.lane(self.asker.base + 1).tryProduce(std.mem.asBytes(&response));
        return true;
    }

    /// handle answers one request. It returns the reply body, or an `Error`
    /// the caller turns into that request's error reply. It never defers,
    /// so the dispatch reads as the happy path: a `try` here is the whole
    /// error story.
    fn handle(self: *@This(), req_id: u64, req: P.ReqBody) Error!?P.RespBody {
        _ = req_id;
        switch (req.tag) {
            .transfer => {
                const t = req.data.transfer;
                const cap = Cap.decrypt(&deriveKey(self.secret, self.id), t.tok) catch return error.CapDecryptFailed;
                return .{ .transfer = .{ .payload = cap.encrypt(&deriveKey(self.secret, t.dest)), .err = .OK } };
            },
            .mem_size => {
                const m = req.data.mem_size;
                const frame = Cap.decrypt(&deriveKey(self.secret, self.id), m.frame) catch return error.CapDecryptFailed;
                if (frame.tag != .mem) return error.CapDecryptFailed;
                return .{ .mem_size = .{ .payload = frame.target.frames.prefix.bytes(), .err = .OK } };
            },
            .peek => {
                const m = req.data.peek;
                const frame = Cap.decrypt(&deriveKey(self.secret, self.id), m.frame) catch return error.CapDecryptFailed;
                if (frame.tag != .mem) return error.CapDecryptFailed;
                if (!frame.target.frames.peek) return error.PermissionDenied;
                return .{ .peek = .{ .payload = frame.target.frames.prefix, .err = .OK } };
            },
            else => return error.CapDecryptFailed,
        }
    }

    /// errorBody builds the error reply for `tag`. It is paired with `handle`
    /// so every branch above only has to report an error, not spell out the
    /// wire body for it.
    fn errorBody(tag: Tag, err: Error) P.RespBody {
        const wire_err: WireError = WireError.init(err);
        return switch (tag) {
            .transfer => .{ .transfer = .{ .payload = @splat(0), .err = wire_err } },
            .mem_size => .{ .mem_size = .{ .payload = 0, .err = wire_err } },
            .peek => .{ .peek = .{ .payload = .{ .start = 0, .log_size = 0 }, .err = wire_err } },
            else => .{ .transfer = .{ .payload = @splat(0), .err = wire_err } },
        };
    }

    /// serveHandle adapts `handle` to the asker's handler, which lets a
    /// handler defer a reply (return null) but not fail. `handle` never
    /// defers, so its error becomes that request's error reply.
    fn serveHandle(ctx: *anyopaque, req_id: u64, req: P.ReqBody) ?P.RespBody {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.handle(req_id, req) catch |err| errorBody(req.tag, err);
    }
};

/// span turns `[addr, addr + len)` in `space` into a `MemPrefix` naming the
/// hardware pages behind it. The pages must be mapped and contiguous, because
/// one prefix names one run of memory, and the run must be a power of two,
/// because one `MemPrefix` names one size.
pub fn span(space: *Space, addr: u64, len: u64) Error!MemPrefix {
    if (len == 0) return error.CapDecryptFailed;
    const first = std.mem.alignBackward(u64, addr, Space.PAGE_BYTES);
    const end = std.math.add(u64, addr, len) catch return error.NotMapped;
    const last = std.mem.alignForward(u64, end, Space.PAGE_BYTES);
    const count = (last - first) >> Space.PAGE_LOG_BYTES;

    const head = space.loadPage(first) catch return error.NotMapped;
    var i: u64 = 1;
    while (i < count) : (i += 1) {
        const page = space.loadPage(first + i * Space.PAGE_BYTES) catch return error.NotMapped;
        // A capability names one run, so the pages have to be next to each
        // other in hardware, not just next to each other here.
        if (@intFromPtr(page) != @intFromPtr(head) + i * Space.PAGE_BYTES) return error.NotContiguous;
    }

    const bytes = count * Space.PAGE_BYTES;
    if (bytes & (bytes - 1) != 0) return error.NotContiguous;
    return .{
        .start = @intCast(@intFromPtr(head)),
        .log_size = @intCast(std.math.log2_int(u64, bytes)),
    };
}

/// initSpace turns a `Space` rejection into a capability error, so a handler
/// that maps memory can report it the way the server expects.
pub fn initSpace(e: anyerror) Error {
    return switch (e) {
        error.PageNotMapped, error.OutOfBounds, error.BadAddress => error.NotMapped,
        error.PageAlreadyMapped => error.AlreadyMapped,
        error.NotMounted => error.NotMounted,
        // A target in user mode cannot take a mapping change.
        error.Busy => error.NotMapped,
        else => error.CapDecryptFailed,
    };
}
