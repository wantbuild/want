//! cap is the capability service: it mints encrypted tokens naming a memory
//! range in an address space, and lets a holder mount, unmount, or transfer
//! them. The trusted server holds the secret, so only it can open or forge a
//! token; a holder can pass one around but cannot read or change the fields.
//!
//! Requests travel over a two-lane `dev.Pipe` using the `AskProtocol`. The
//! server resolves addresses against the `Space` it owns, so `mint_space` turns an
//! address the caller can name into the *hardware* pages behind it: a token
//! always carries real page addresses, and mounting it anywhere is a direct
//! map. That is why a `Space`'s pages are never created by the space: the
//! capability names them, and both ends share them.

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

/// Cap is the plaintext of a capability
pub const Cap = packed struct(u128) {
    target: Target,
    tag: Type,

    pub const Target = packed union(u126) {
        /// shared is a prefix of physical memory.
        shared: packed struct {
            prefix: MemPrefix,
            read: bool,
            write: bool,
            execute: bool,
            /// refcount allows reading the frame's mount reference count.
            refcount: bool = false,
            _pad: u58 = 0,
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
            _pad: u88 = 0,
        },
        /// time names a fraction of a core's compute.
        time: packed struct {
            /// slice is a fraction of the total compute.
            slice: ComputeSlice,
            /// allows calling sched_get on this time slice to see what is scheduled.
            read: bool,
            /// allows writing to the scheduler
            write: bool,
            _pad: u28 = 0,
        },
        /// irq names a device interrupt line. A holder may bind it to a futex
        /// word, turning an interrupt on the line into a wake without ever
        /// handling the interrupt in userspace.
        irq: packed struct {
            irq: u32,
            _pad: u94 = 0,
        },
    };
    pub const Type = enum(u2) {
        iden,
        /// span of memory
        mem,
        /// a fraction of a core's compute
        time,
        /// a device interrupt line
        irq,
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

/// IdentityCap is an identity and a capability that names it, carrying every
/// identity permission. `whoami` and `create` both return one: a caller mounts
/// and unmounts into its own space by naming the identity from `whoami`.
pub const IdentityCap = extern struct {
    id: Identity,
    cap: Cap.Token,
};

/// Tag names the capability operation a request asks for. The names match the
/// payload members of `ReqBody`.
pub const Tag = enum(u32) {
    /// whoami reports the server's identity.
    whoami,
    /// mint_space asks for a capability over `len` bytes of real memory at `addr`.
    mint_space,
    /// mint_compute seals a capability naming the caller's current timeslice.
    mint_compute,
    /// current_compute reports the caller's current timeslice itself.
    current_compute,
    /// split_compute splits a timeslice capability in two.
    split_compute,
    /// mount maps a contents capability into the space of an identity.
    mount,
    /// unmount drops a mount from the space of an identity.
    unmount,
    /// transfer hands a capability token to another identity.
    transfer,
    /// create makes a new identity and returns a capability to it.
    create,
    /// setState installs the hart state of an identity's thread.
    setState,
    /// sched_set puts an identity's thread in a timeslice.
    sched_set,
    /// sched_get reads the identity scheduled at a timeslice.
    sched_get,
    /// sched_unset removes an identity from a timeslice.
    sched_unset,
    /// getState reads the hart state of an identity's thread.
    getState,
    /// waitFor blocks until an identity's thread exits, then answers with its
    /// status.
    waitFor,
    /// destroy removes an identity.
    destroy,
    /// resolve reports the hardware address backing an address in the
    /// caller's own space.
    resolve,
    /// space_refcount reports how many mounts a frame carries.
    space_refcount,
    /// irq_bind routes a device interrupt capability to a futex word.
    irq_bind,
    /// A tag the peer invented: the server rejects it rather than trapping.
    _,
};

/// Notify is one message on the capability service's one-way notify lane: an
/// address and how many waiters to wake there. The lane carries this small
/// struct, not a whole request body, so it holds many notifications.
pub const Notify = extern struct {
    addr: u64,
    num_waiter: u32,
};

/// ECallConfig describes the ecall queues a created identity should get. It is
/// the optional payload of the `create` request: `addr == 0` means the new
/// identity inherits its parent's configuration, so there is no separate tag on
/// the wire. A non-zero `addr` points at queue memory in the parent's space
/// that the kernel maps for the child and reads and writes directly.
pub const ECallConfig = extern struct {
    /// addr is where the child's ecall queues are mapped, or 0 to inherit the
    /// parent's queues rather than override them.
    addr: u64 = 0,
    /// req_queue_len is how many elements each request queue holds.
    req_queue_len: u32 = 0,
    /// resp_queue_len is how many elements the response queue holds.
    resp_queue_len: u32 = 0,
};

/// Protocol builds the wire types for a capability service whose thread
/// operations carry `Thread`. A `Client` always uses the current
/// architecture's; a `Server` is instantiated with the architecture of the peer
/// it serves, so the two ends of one pipe agree on the layout.
fn Protocol(comptime Thread: type) type {
    return struct {
        pub const ReqBody = svc.WireUnion(extern union {
            whoami: void,
            mint_space: extern struct {
                addr: u64,
                len: u64,
            },
            mint_compute: extern struct {},
            current_compute: extern struct {},
            split_compute: extern struct {
                /// slice names the timeslice to split.
                slice: Cap.Token,
                /// offset is how many units from the slice's start the split is.
                offset: u32,
            },
            mount: extern struct {
                /// iden names the identity whose space the contents go into.
                iden: Cap.Token,
                /// dst is where in that space they go.
                dst: MemPrefix,
                /// contents names the pages to map.
                contents: Cap.Token,
                /// len is how many of `contents`'s bytes to map. The capability
                /// rounds its width to a power of two, so a caller that names
                /// an exact segment passes the exact length here.
                len: u64,
            },
            unmount: extern struct {
                /// iden names the identity whose space the mount is dropped from.
                iden: Cap.Token,
                /// dst is the region to drop.
                dst: MemPrefix,
            },
            /// resolve asks for the hardware address backing one page at
            /// `addr` in the caller's own space.
            resolve: extern struct {
                addr: u64,
            },
            transfer: extern struct {
                tok: Cap.Token,
                dest: Identity,
            },
            /// create carries the child's ecall queues as `ECallConfig`; its
            /// `addr` is the discriminator and 0 means inherit.
            create: extern struct {
                /// control_block should be a pointer to a single page.
                /// it will be unmapped from all memory except for the kernels.
                /// The kernel will store all additional state associated with the VM environment
                /// in this block.
                control_block: Cap.Token,
                ecall: ECallConfig,
            },
            setState: extern struct {
                /// iden names the identity whose thread state is set.
                iden: Cap.Token,
                /// state is the hart state to install.
                state: Thread,
            },
            sched_set: extern struct {
                /// slice names the timeslice to run the identity in.
                slice: Cap.Token,
                /// iden names the identity to schedule.
                iden: Cap.Token,
            },
            sched_get: extern struct {
                /// slice names the timeslice to read.
                slice: Cap.Token,
            },
            sched_unset: extern struct {
                /// iden names the identity to unschedule.
                iden: Cap.Token,
                /// slice names the timeslice to remove the identity from.
                slice: Cap.Token,
            },
            getState: extern struct {
                /// iden names the identity whose thread state is read.
                iden: Cap.Token,
            },
            waitFor: extern struct {
                /// iden names the identity whose thread is awaited.
                iden: Cap.Token,
            },
            destroy: extern struct {
                /// iden names the identity to destroy.
                iden: Cap.Token,
            },
            /// space_refcount names the frame whose mount reference count is
            /// asked for.
            space_refcount: extern struct {
                /// frame is a memory capability naming the frame.
                frame: Cap.Token,
            },
            /// irq_bind names the interrupt capability and the futex word an
            /// interrupt on its line should wake.
            irq_bind: extern struct {
                token: Cap.Token,
                word: u64,
            },
        }, Tag);

        pub const RespBody = extern union {
            pub const MintSpace = svc.Fallible(Cap.Token, WireError);
            pub const MintCompute = svc.Fallible(Cap.Token, WireError);
            pub const CurrentCompute = svc.Fallible(u64, WireError);
            pub const SplitCompute = svc.Fallible([2]Cap.Token, WireError);
            /// Mount reports how many bytes it mapped, which is what a server
            /// that cannot read the token needs to bound a later access.
            pub const Mount = svc.Fallible(u64, WireError);
            pub const Unmount = svc.Fallible(void, WireError);
            pub const Transfer = svc.Fallible(Cap.Token, WireError);
            pub const Create = svc.Fallible(IdentityCap, WireError);
            pub const SetState = svc.Fallible(void, WireError);
            pub const SchedSet = svc.Fallible(void, WireError);
            pub const SchedGet = svc.Fallible(Identity, WireError);
            /// SchedUnset returns a fresh capability naming the timeslice the
            /// identity was removed from.
            pub const SchedUnset = svc.Fallible(Cap.Token, WireError);
            pub const GetState = svc.Fallible(Thread, WireError);
            pub const WaitFor = svc.Fallible(u64, WireError);
            pub const Destroy = svc.Fallible(Cap.Token, WireError);
            /// SpaceRefcount reports how many mounts a frame carries. `control`
            /// (MaxU32) means the kernel owns it as a control block.
            pub const SpaceRefcount = svc.Fallible(u32, WireError);
            /// Resolve is the hardware address behind a caller address.
            pub const Resolve = svc.Fallible(u64, WireError);
            pub const IrqBind = svc.Fallible(void, WireError);

            whoami: IdentityCap,
            mint_space: MintSpace,
            mint_compute: MintCompute,
            current_compute: CurrentCompute,
            split_compute: SplitCompute,
            mount: Mount,
            unmount: Unmount,
            transfer: Transfer,
            create: Create,
            setState: SetState,
            sched_set: SchedSet,
            sched_get: SchedGet,
            sched_unset: SchedUnset,
            getState: GetState,
            waitFor: WaitFor,
            destroy: Destroy,
            space_refcount: SpaceRefcount,
            resolve: Resolve,
            irq_bind: IrqBind,
        };

        pub const proto = svc.AskProtocol(@This().ReqBody, @This().RespBody, false);
        pub const Request = @This().proto.Request;
        pub const Response = @This().proto.Response;

        /// notify_lane is where this service's one-way notify lane sits, ahead
        /// of the request and reply lanes; ask_base is the index the Ask
        /// protocol's own lanes start at. Laying the notify lane first means the
        /// Ask protocol can be told where its lanes are rather than assuming
        /// they start at zero.
        pub const notify_lane = 0;
        pub const ask_base = 1;

        /// notify_client_lane and notify_server_lane are the notify lane from
        /// each end: the client writes it, the server reads it.
        pub const notify_client_lane = dev.Pipe.LaneSpec{
            .direction = .producer,
            .log_size = @This().proto.lane_log_size,
            .element = @intCast(@sizeOf(Notify)),
        };
        pub const notify_server_lane = dev.Pipe.LaneSpec{
            .direction = .consumer,
            .log_size = @This().proto.lane_log_size,
            .element = @intCast(@sizeOf(Notify)),
        };

        /// client_lanes and server_lanes are the whole pipe: the one-way notify
        /// lane, then the Ask protocol's request and reply lanes. The two ends
        /// have the same footprint; only the lane directions are mirrored.
        pub const client_lanes = [1]dev.Pipe.LaneSpec{notify_client_lane} ++ @This().proto.client_lanes;
        pub const server_lanes = [1]dev.Pipe.LaneSpec{notify_server_lane} ++ @This().proto.server_lanes;
        pub const client_config = dev.Pipe.Config{ .lanes = &@This().client_lanes };
        pub const server_config = dev.Pipe.Config{ .lanes = &@This().server_lanes };
        pub const pipe_size = client_config.size();
    };
}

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
pub const ReqBody = Protocol(mach.Thread).ReqBody;
pub const RespBody = Protocol(mach.Thread).RespBody;
pub const proto = Protocol(mach.Thread).proto;
/// notify_lane is the notify lane's index, and ask_base the index the Ask
/// protocol's request and reply lanes start at.
pub const notify_lane = Protocol(mach.Thread).notify_lane;
pub const ask_base = Protocol(mach.Thread).ask_base;
/// client_lanes and server_lanes describe the whole capability pipe.
pub const client_lanes = Protocol(mach.Thread).client_lanes;
pub const server_lanes = Protocol(mach.Thread).server_lanes;

/// SendError is what a client call can report: the transport errors of the
/// protocol, plus the capability's own rejections.
pub const SendError = proto.Error || Error;

/// Request and Response are the wire messages this service speaks.
pub const Request = proto.Request;
pub const Response = proto.Response;

/// pipe_size is the byte footprint a capability pipe needs.
pub const pipe_size = Protocol(mach.Thread).pipe_size;

/// serverPipe is the server's view of the pipe in `queue_mem`.
pub fn serverPipe(queue_mem: []const u8) dev.Pipe.InitError!dev.Pipe {
    return dev.Pipe.init(queue_mem, &server_lanes);
}

/// Client is the guest side of the capability service. It asks over the
/// protocol `Service` it was given, so it works over any transport, and it owns
/// the one-way notify lane.
pub const Client = struct {
    /// pipe_config describes the queue memory this client's pipe needs.
    pub const pipe_config = Protocol(mach.Thread).client_config;

    transport: proto.Service,
    /// lane is the one-way notify lane, which the client writes.
    lane: dev.Pipe.Lane,

    /// init wraps a transport for the capability protocol and the notify lane
    /// that sits beside it.
    pub fn init(transport: proto.Service, lane: dev.Pipe.Lane) Client {
        return .{ .transport = transport, .lane = lane };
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

    /// notify wakes `num_waiter` of the waiters at `addr` through the server. It
    /// is one-way and does not wait for a reply, so it is redundant with the
    /// faayn notify syscall but reaches a server from any transport. It never
    /// blocks: a full lane is reported as `WouldBlock`.
    pub fn notify(self: *Client, io: std.Io, addr: u64, num_waiter: u32) error{WouldBlock}!void {
        _ = io;
        const n: Notify = .{ .addr = addr, .num_waiter = num_waiter };
        if (!self.lane.tryProduce(std.mem.asBytes(&n))) return error.WouldBlock;
    }

    /// whoami returns the identity the server associates with this client, and
    /// a capability that names it. A caller that wants to mount into its own
    /// space gets the identity here first, then names it in `mount`.
    pub fn whoami(self: *Client, io: std.Io) SendError!IdentityCap {
        const r = try self.transport.ask(io, .{ .tag = .whoami, .data = .{ .whoami = {} } });
        return r.whoami;
    }

    /// mint_space asks for a capability over `[addr, addr + len)`, an address in the
    /// caller's own space. The server resolves it to the hardware pages behind
    /// it, so the token can be mounted into any other address space.
    ///
    /// The pages behind a range must be contiguous in hardware; a range that
    /// spans separately allocated pages cannot be named by one span
    /// (`error.NotContiguous`).
    pub fn mint_space(self: *Client, io: std.Io, addr: u64, len: u64) SendError!Cap.Token {
        const r = try self.transport.ask(io, .{
            .tag = .mint_space,
            .data = .{ .mint_space = .{ .addr = addr, .len = len } },
        });
        try r.mint_space.err.asError();
        return r.mint_space.payload;
    }

    /// resolve returns the hardware address backing the caller's page at
    /// `addr`, so a driver can name a device-visible physical address for the
    /// buffers it hands a shared-memory device.
    pub fn resolve(self: *Client, io: std.Io, addr: u64) SendError!u64 {
        const r = try self.transport.ask(io, .{ .tag = .resolve, .data = .{ .resolve = .{ .addr = addr } } });
        try r.resolve.err.asError();
        return r.resolve.payload;
    }

    /// currentCompute reads the caller's current timeslice. A caller that
    /// wants to split its slice into shares needs its length, and the
    /// capability is sealed, so it is read here instead.
    pub fn currentCompute(self: *Client, io: std.Io) SendError!u64 {
        const r = try self.transport.ask(io, .{ .tag = .current_compute, .data = .{ .current_compute = .{} } });
        try r.current_compute.err.asError();
        return r.current_compute.payload;
    }

    /// mint_compute returns a capability naming the caller's current
    /// timeslice, so it can schedule itself or split the slice further.
    pub fn mint_compute(self: *Client, io: std.Io) SendError!Cap.Token {
        const r = try self.transport.ask(io, .{ .tag = .mint_compute, .data = .{ .mint_compute = .{} } });
        try r.mint_compute.err.asError();
        return r.mint_compute.payload;
    }

    /// split_compute splits the timeslice named by `tok` at `offset` units from
    /// its start and returns capabilities for the two disjoint parts. The first
    /// part is `offset` units long; the second is the rest.
    pub fn split_compute(self: *Client, io: std.Io, tok: Cap.Token, offset: u32) SendError![2]Cap.Token {
        const r = try self.transport.ask(io, .{ .tag = .split_compute, .data = .{ .split_compute = .{ .slice = tok, .offset = offset } } });
        try r.split_compute.err.asError();
        return r.split_compute.payload;
    }

    /// mount maps `len` bytes of the range named by `contents` into the space
    /// named by `iden` at `dst`, and returns how many bytes it mapped. `iden`
    /// authorizes the mount; it need not belong to the caller.
    pub fn mount(self: *Client, io: std.Io, iden: Cap.Token, dst: MemPrefix, contents: Cap.Token, len: u64) SendError!u64 {
        const r = try self.transport.ask(io, .{
            .tag = .mount,
            .data = .{ .mount = .{ .iden = iden, .dst = dst, .contents = contents, .len = len } },
        });
        try r.mount.err.asError();
        return r.mount.payload;
    }

    /// unmount drops the mount named by `dst` from the space named by `iden`.
    /// `iden` authorizes the unmount; it need not belong to the caller.
    pub fn unmount(self: *Client, io: std.Io, iden: Cap.Token, dst: MemPrefix) SendError!void {
        const r = try self.transport.ask(io, .{ .tag = .unmount, .data = .{ .unmount = .{ .iden = iden, .dst = dst } } });
        try r.unmount.err.asError();
    }

    /// getState reads the hart state of the thread named by `iden`.
    pub fn getState(self: *Client, io: std.Io, iden: Cap.Token) SendError!mach.Thread {
        const r = try self.transport.ask(io, .{
            .tag = .getState,
            .data = .{ .getState = .{ .iden = iden } },
        });
        try r.getState.err.asError();
        return r.getState.payload;
    }

    /// waitFor blocks until the thread named by `iden` exits, then returns its
    /// exit status. The server holds the request open rather than answering, so
    /// a caller may `submit` several and await whichever finishes first.
    pub fn waitFor(self: *Client, io: std.Io, iden: Cap.Token) SendError!u64 {
        const r = try self.transport.ask(io, .{
            .tag = .waitFor,
            .data = .{ .waitFor = .{ .iden = iden } },
        });
        try r.waitFor.err.asError();
        return r.waitFor.payload;
    }

    /// submitWaitFor starts a `waitFor` without waiting and returns its request
    /// id, so a caller can await several children at once.
    pub fn submitWaitFor(self: *Client, io: std.Io, iden: Cap.Token) SendError!u64 {
        return self.transport.submit(io, .{ .tag = .waitFor, .data = .{ .waitFor = .{ .iden = iden } } });
    }

    /// tryWaitFor returns the status of a `submitWaitFor` that has already
    /// answered, and null otherwise, without blocking.
    pub fn tryWaitFor(self: *Client, id: u64) ?u64 {
        const r = self.transport.tryAwait(id) orelse return null;
        r.waitFor.err.asError() catch return 0;
        return r.waitFor.payload;
    }

    /// replyWake is the reply lane's head cursor, the word that changes when a
    /// reply arrives.
    pub fn replyWake(self: *Client) *const u64 {
        return self.transport.wakeWord();
    }

    /// setState installs `state` as the hart state of the thread named by
    /// `iden`. It is how a caller gives a created identity its entry point.
    pub fn setState(self: *Client, io: std.Io, iden: Cap.Token, state: mach.Thread) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .setState,
            .data = .{ .setState = .{ .iden = iden, .state = state } },
        });
        try r.setState.err.asError();
    }

    /// schedSet puts the thread named by `iden` into the timeslice named by
    /// `slice`. Both are capabilities sealed for the server.
    pub fn schedSet(self: *Client, io: std.Io, slice: Cap.Token, iden: Cap.Token) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .sched_set,
            .data = .{ .sched_set = .{ .slice = slice, .iden = iden } },
        });
        try r.sched_set.err.asError();
    }

    /// schedGet reads the identity scheduled at `slice`. It returns the bare
    /// identity, not a capability: reading the schedule grants no authority
    /// over whoever is in it. The slice capability must carry `read`.
    pub fn schedGet(self: *Client, io: std.Io, slice: Cap.Token) SendError!Identity {
        const r = try self.transport.ask(io, .{
            .tag = .sched_get,
            .data = .{ .sched_get = .{ .slice = slice } },
        });
        try r.sched_get.err.asError();
        return r.sched_get.payload;
    }

    /// schedUnset removes the thread named by `iden` from `slice` and returns a
    /// capability naming that timeslice again. It is an error when the identity
    /// is not scheduled at `slice`.
    pub fn schedUnset(self: *Client, io: std.Io, iden: Cap.Token, slice: ComputeSlice) SendError!Cap.Token {
        const r = try self.transport.ask(io, .{
            .tag = .sched_unset,
            .data = .{ .sched_unset = .{ .iden = iden, .slice = slice } },
        });
        try r.sched_unset.err.asError();
        return r.sched_unset.payload;
    }

    /// create asks the server for a new identity and returns its id together
    /// with a capability to it. The capability grants every identity
    /// permission: run it, mount into it, unmount from it, read and install
    /// its thread state, and destroy it.
    ///
    /// `control_block` names a single page that the kernel will use to hold the
    /// new environment's state. The caller mints the page from its own space
    /// and unmaps it before the create, so no guest address space can reach the
    /// kernel's state. `destroy` hands back a capability naming the page.
    ///
    /// `config`, when given, replaces the child's ecall queues; null inherits
    /// the caller's. The two are one wire payload: a null config is sent as an
    /// `ECallConfig` whose `addr` is zero, which is what the server reads as
    /// "inherit".
    pub fn create(self: *Client, io: std.Io, control_block: Cap.Token, config: ?ECallConfig) SendError!IdentityCap {
        const r = try self.transport.ask(io, .{ .tag = .create, .data = .{ .create = .{
            .control_block = control_block,
            .ecall = config orelse .{},
        } } });
        try r.create.err.asError();
        return r.create.payload;
    }

    /// destroy removes the identity named by `iden` and everything it names,
    /// and returns a capability naming the page that held its state. The
    /// kernel has dropped the environment's mappings, so the caller owns the
    /// page again.
    pub fn destroy(self: *Client, io: std.Io, iden: Cap.Token) SendError!Cap.Token {
        const r = try self.transport.ask(io, .{
            .tag = .destroy,
            .data = .{ .destroy = .{ .iden = iden } },
        });
        try r.destroy.err.asError();
        return r.destroy.payload;
    }

    /// space_refcount reports how many mounts the frame named by `frame`
    /// carries. The frame capability must grant `refcount`. The special value
    /// MaxU32 means the kernel holds the frame as an environment's control
    /// block, so it is not mountable.
    pub fn space_refcount(self: *Client, io: std.Io, frame: Cap.Token) SendError!u32 {
        const r = try self.transport.ask(io, .{
            .tag = .space_refcount,
            .data = .{ .space_refcount = .{ .frame = frame } },
        });
        try r.space_refcount.err.asError();
        return r.space_refcount.payload;
    }

    /// bindIrq routes the device interrupt named by `token` to wake waiters on
    /// the futex word at `word`, an address in the caller's own space. The
    /// caller then only parks on that word; it never handles the interrupt.
    pub fn bindIrq(self: *Client, io: std.Io, token: Cap.Token, word: u64) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .irq_bind,
            .data = .{ .irq_bind = .{ .token = token, .word = word } },
        });
        try r.irq_bind.err.asError();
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
pub fn Service(comptime Thread: type) type {
    return struct {
        const Self = @This();
        ctx: ?*anyopaque,
        vtable: *const VTable,

        pub const VTable = struct {
            /// mint_space resolves `[addr, addr + len)` in the handler's space to the
            /// prefix of hardware pages behind it.
            mint_space: *const fn (ctx: ?*anyopaque, caller_id: Identity, addr: u64, len: u64) Error!MemPrefix,
            /// mount maps `len` bytes of the pages named by `prefix` into
            /// `target`'s space at `dst` and returns how many bytes it mapped.
            /// A local mount names the caller's own identity, so
            /// `target == caller_id`.
            mount: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity, prefix: MemPrefix, dst: MemPrefix, len: u64) Error!u64,
            /// unmount drops the mount named by `dst` from `target`'s space.
            unmount: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity, dst: MemPrefix) Error!void,
            /// create makes one new identity for `id`, the identity the request
            /// came in under. `control_block` names the single page the kernel
            /// will store the new environment in; the server has already turned
            /// the sealed token into the hardware prefix behind it. `config` is
            /// the child's ecall queues, or null to inherit the caller's; the
            /// server has already turned the wire's `addr == 0` into null.
            create: *const fn (ctx: ?*anyopaque, caller_id: Identity, control_block: MemPrefix, config: ?ECallConfig) Error!Identity,
            /// getState reads the hart state of `target`'s thread.
            getState: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity) Error!Thread,
            /// waitFor reports the status of `target`'s thread if it has
            /// exited, or null to ask the server to hold the request until
            /// it does.
            waitFor: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity) Error!?u64,
            /// setState installs the hart state of `target`'s thread.
            setState: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity, state: Thread) Error!void,
            /// destroy removes `target` and everything it names, and returns
            /// the hardware page that held its state so the server can hand a
            /// capability for it back to the caller.
            destroy: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity) Error!MemPrefix,
            /// space_refcount reports how many mounts the frame named by
            /// `frame` carries. `control` (MaxU32) means the kernel owns it as
            /// an environment's control block.
            space_refcount: *const fn (ctx: ?*anyopaque, caller_id: Identity, frame: MemPrefix) Error!u32,
            /// resolve returns the hardware address backing `addr` in the
            /// caller's own space.
            resolve: *const fn (ctx: ?*anyopaque, caller_id: Identity, addr: u64) Error!u64,
            /// schedSet puts `target`'s thread in `slice`.
            schedSet: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity, slice: ComputeSlice) Error!void,
            /// schedGet reads the identity scheduled at `slice`, or null
            /// when nothing is.
            schedGet: *const fn (ctx: ?*anyopaque, caller_id: Identity, slice: ComputeSlice) Error!?Identity,
            /// schedUnset removes `target`'s thread from `slice`, reporting
            /// `NotScheduled` when it is not there.
            schedUnset: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity, slice: ComputeSlice) Error!void,
            /// notify wakes `num_waiter` waiters at `addr`.
            notify: *const fn (ctx: ?*anyopaque, caller_id: Identity, addr: u64, num_waiter: u32) Error!void,
            /// currentSlice reports the timeslice the caller is currently
            /// scheduled in, or `NotScheduled` when it is not scheduled.
            currentSlice: *const fn (ctx: ?*anyopaque, caller_id: Identity) Error!ComputeSlice,
            /// irq_bind routes the device interrupt named by `irq` to wake
            /// waiters on the word at `word` in the caller's space.
            irq_bind: *const fn (ctx: ?*anyopaque, caller_id: Identity, irq: u32, word: u64) Error!void,
        };

        /// init erases a concrete handler and its context.
        pub fn init(ctx: ?*anyopaque, vtable: *const VTable) Self {
            return .{ .ctx = ctx, .vtable = vtable };
        }

        pub fn mint_space(self: Self, caller_id: Identity, addr: u64, len: u64) Error!MemPrefix {
            return self.vtable.mint_space(self.ctx, caller_id, addr, len);
        }
        pub fn mount(self: Self, caller_id: Identity, target: Identity, prefix: MemPrefix, dst: MemPrefix, len: u64) Error!u64 {
            return self.vtable.mount(self.ctx, caller_id, target, prefix, dst, len);
        }
        pub fn unmount(self: Self, caller_id: Identity, target: Identity, dst: MemPrefix) Error!void {
            return self.vtable.unmount(self.ctx, caller_id, target, dst);
        }
        pub fn create(self: Self, caller_id: Identity, control_block: MemPrefix, config: ?ECallConfig) Error!Identity {
            return self.vtable.create(self.ctx, caller_id, control_block, config);
        }
        pub fn getState(self: Self, caller_id: Identity, target: Identity) Error!Thread {
            return self.vtable.getState(self.ctx, caller_id, target);
        }
        pub fn waitFor(self: Self, caller_id: Identity, target: Identity) Error!?u64 {
            return self.vtable.waitFor(self.ctx, caller_id, target);
        }
        pub fn setState(self: Self, caller_id: Identity, target: Identity, state: Thread) Error!void {
            return self.vtable.setState(self.ctx, caller_id, target, state);
        }
        pub fn destroy(self: Self, caller_id: Identity, target: Identity) Error!MemPrefix {
            return self.vtable.destroy(self.ctx, caller_id, target);
        }
        pub fn space_refcount(self: Self, caller_id: Identity, frame: MemPrefix) Error!u32 {
            return self.vtable.space_refcount(self.ctx, caller_id, frame);
        }
        pub fn resolve(self: Self, caller_id: Identity, addr: u64) Error!u64 {
            return self.vtable.resolve(self.ctx, caller_id, addr);
        }
        pub fn schedSet(self: Self, caller_id: Identity, target: Identity, slice: ComputeSlice) Error!void {
            return self.vtable.schedSet(self.ctx, caller_id, target, slice);
        }
        pub fn schedGet(self: Self, caller_id: Identity, slice: ComputeSlice) Error!?Identity {
            return self.vtable.schedGet(self.ctx, caller_id, slice);
        }
        pub fn schedUnset(self: Self, caller_id: Identity, target: Identity, slice: ComputeSlice) Error!void {
            return self.vtable.schedUnset(self.ctx, caller_id, target, slice);
        }
        pub fn notify(self: Self, caller_id: Identity, addr: u64, num_waiter: u32) Error!void {
            return self.vtable.notify(self.ctx, caller_id, addr, num_waiter);
        }
        pub fn currentSlice(self: Self, caller_id: Identity) Error!ComputeSlice {
            return self.vtable.currentSlice(self.ctx, caller_id);
        }
        pub fn irq_bind(self: Self, caller_id: Identity, irq: u32, word: u64) Error!void {
            return self.vtable.irq_bind(self.ctx, caller_id, irq, word);
        }
    };
}

/// Server is the trusted side: it holds the secret and the identity, so it can
/// seal and open capabilities and answer `whoami`. Everything that touches an
/// address space or makes an identity goes to the `Service`.
///
/// `Server` is generic over `Thread`, the hart state its peer uses. A server
/// that serves a machine other than the one it runs on is instantiated with
/// that machine's state, so the two ends of a pipe agree on the layout.
pub fn Server(comptime Thread: type) type {
    const P = Protocol(Thread);
    return struct {
        /// pipe_config describes the queue memory this server's pipe needs.
        pub const pipe_config = P.server_config;
        /// Request and Response are this server's wire messages.
        pub const Request = P.Request;
        pub const Response = P.Response;

        pipe: dev.Pipe,
        secret: *[32]u8,
        id: Identity,
        /// mu serializes the pipe and `pending_wait`: the owner serves requests
        /// on its core while another core's `exit` calls `halted`.
        mu: std.atomic.Mutex = .unlocked,
        /// asker synchronizes access to the pipe. It holds no context of its own,
        /// so it can be built in `init` even though the Server is returned by value.
        asker: P.proto.Server,
        /// service answers every operation that needs state the server does not
        /// have: the address space (mint_space, mount, unmount) and the identities
        /// (create).
        service: Service(Thread),
        /// pending_wait holds `waitFor`s that arrived before their target
        /// halted, so `halted` can answer the ones that match.
        pending_wait: [8]PendingWait = @splat(.{}),
        pending_wait_len: usize = 0,

        const PendingWait = struct {
            target: Identity = 0,
            req_id: u64 = 0,
        };

        /// pipe is this server's view of the pipe in `queue_mem`. It is the
        /// server-lane view for this server's own `Thread`, so a caller can drive a
        /// server directly (peek its requests) without mixing architectures.
        pub fn serverPipe(queue_mem: []const u8) dev.Pipe.InitError!dev.Pipe {
            return dev.Pipe.init(queue_mem, &P.server_lanes);
        }

        fn lock(self: *@This()) void {
            while (!self.mu.tryLock()) {}
        }

        fn unlock(self: *@This()) void {
            self.mu.unlock();
        }

        /// init returns a Server for the pipe in `queue_mem`. Every operation that
        /// needs the environment's address space or identities goes to `handler`.
        pub fn init(secret: *[32]u8, id: Identity, queue_mem: []const u8, service: Service(Thread)) dev.Pipe.InitError!@This() {
            const pipe = try dev.Pipe.init(queue_mem, &P.server_lanes);
            // The notify lane is the service's own; the Ask protocol's request and
            // reply lanes start after it.
            return .{ .secret = secret, .id = id, .service = service, .pipe = pipe, .asker = .initOn(pipe, P.ask_base) };
        }

        /// serveOne drains any pending one-way notifications and then blocks for
        /// one request and applies it.
        pub fn serveOne(self: *@This(), io: std.Io) !void {
            _ = self.drainNotify();
            return self.asker.serveOne(io, self, serveHandle);
        }

        /// serveOneNB drains any pending notifications, then serves one pending
        /// request without blocking and without a `std.Io`, returning whether it
        /// served one. It is the cooperative driver's entry: a request just
        /// consumed leaves the reply lane with room, so the reply never waits.
        pub fn serveOneNB(self: *@This()) bool {
            self.lock();
            defer self.unlock();
            _ = self.drainNotify();
            var request: P.Request = undefined;
            if (self.pipe.lane(self.asker.base).tryConsume(std.mem.asBytes(&request)) == null) return false;
            const body = serveHandle(self, request.req_id, request.body) orelse return true;
            const response = P.Response{ .req_id = request.req_id, .body = body };
            _ = self.pipe.lane(self.asker.base + 1).tryProduce(std.mem.asBytes(&response));
            return true;
        }

        /// halted answers every `waitFor` held for `target`, now that it has
        /// exited with `status`, and reports whether it answered any. A waiter
        /// fields its `waitFor` on its own capability server, so the kernel asks
        /// every server, not just the target's.
        pub fn halted(self: *@This(), target: Identity, status: u64) bool {
            self.lock();
            defer self.unlock();
            var answered = false;
            var i: usize = 0;
            while (i < self.pending_wait_len) {
                if (self.pending_wait[i].target != target) {
                    i += 1;
                    continue;
                }
                const response = P.Response{
                    .req_id = self.pending_wait[i].req_id,
                    .body = .{ .waitFor = .{ .payload = status, .err = .OK } },
                };
                _ = self.pipe.lane(self.asker.base + 1).tryProduce(std.mem.asBytes(&response));
                answered = true;
                self.pending_wait_len -= 1;
                self.pending_wait[i] = self.pending_wait[self.pending_wait_len];
            }
            return answered;
        }

        /// notifyOne turns one lane notification into a handler call. It does
        /// not go through `handle`: notify has its own lane and payload, not a
        /// request tag.
        fn notifyOne(ctx: *anyopaque, note: Notify) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.service.notify(self.id, note.addr, note.num_waiter) catch {};
        }

        /// drainNotify applies every pending one-way notification without
        /// blocking, returning how many there were. A driver that is not serving
        /// a request calls it so a posted notify is not stranded until the next
        /// request.
        pub fn drainNotify(self: *@This()) usize {
            var n: usize = 0;
            var note: Notify = undefined;
            while (self.pipe.lane(P.notify_lane).tryConsume(std.mem.asBytes(&note)) != null) {
                notifyOne(self, note);
                n += 1;
            }
            return n;
        }

        /// identityCap seals a capability that names `id` with every identity
        /// permission, under this server's own identity. The server that asks
        /// `whoami` or `create` is the one that later opens it.
        fn identityCap(self: *const @This(), id: Identity) Cap.Token {
            const cap: Cap = .{ .target = .{ .iden = .{
                .id = id,
                .exec = true,
                .mount = true,
                .unmount = true,
                .get_state = true,
                .set_state = true,
                .destroy = true,
            } }, .tag = .iden };
            return cap.encrypt(&deriveKey(self.secret, self.id));
        }

        /// handle answers one request. It returns the reply body, or an `Error`
        /// the caller turns into that request's error reply. It never defers,
        /// so the dispatch reads as the happy path: a `try` here is the whole
        /// error story.
        fn handle(self: *@This(), req_id: u64, req: P.ReqBody) Error!?P.RespBody {
            switch (req.tag) {
                .whoami => return .{ .whoami = .{ .id = self.id, .cap = self.identityCap(self.id) } },
                .mint_space => {
                    const m = req.data.mint_space;
                    // The handler names the hardware pages; the server turns that
                    // into a sealed capability.
                    const prefix = try self.service.mint_space(self.id, m.addr, m.len);
                    const cap: Cap = .{
                        .target = .{ .shared = .{
                            .prefix = prefix,
                            .read = true,
                            .write = true,
                            .execute = false,
                            .refcount = true,
                        } },
                        .tag = .mem,
                    };
                    return .{ .mint_space = .{ .payload = cap.encrypt(&deriveKey(self.secret, self.id)), .err = .OK } };
                },
                .mint_compute => {
                    const slice = try self.service.currentSlice(self.id);
                    const cap: Cap = .{ .target = .{ .time = .{ .slice = slice, .read = true, .write = true } }, .tag = .time };
                    return .{ .mint_compute = .{ .payload = cap.encrypt(&deriveKey(self.secret, self.id)), .err = .OK } };
                },
                .current_compute => {
                    const slice = try self.service.currentSlice(self.id);
                    return .{ .current_compute = .{ .payload = slice.slice.len, .err = .OK } };
                },
                .split_compute => {
                    const m = req.data.split_compute;
                    const parent = Cap.decrypt(&deriveKey(self.secret, self.id), m.slice) catch return error.CapDecryptFailed;
                    if (parent.tag != .time) return error.CapDecryptFailed;
                    if (!parent.target.time.write) return error.PermissionDenied;
                    const cs = parent.target.time.slice;
                    if (m.offset == 0 or m.offset >= cs.slice.len) return error.BadSlice;
                    const first: ComputeSlice = .{ .core = cs.core, .slice = .{ .phase = cs.slice.phase, .len = m.offset } };
                    const second: ComputeSlice = .{ .core = cs.core, .slice = .{ .phase = cs.slice.phase +% m.offset, .len = cs.slice.len - m.offset } };
                    const cap_a: Cap = .{ .target = .{ .time = .{ .slice = first, .read = parent.target.time.read, .write = parent.target.time.write } }, .tag = .time };
                    const cap_b: Cap = .{ .target = .{ .time = .{ .slice = second, .read = parent.target.time.read, .write = parent.target.time.write } }, .tag = .time };
                    return .{ .split_compute = .{ .payload = .{
                        cap_a.encrypt(&deriveKey(self.secret, self.id)),
                        cap_b.encrypt(&deriveKey(self.secret, self.id)),
                    }, .err = .OK } };
                },
                .mount => {
                    const m = req.data.mount;
                    // `iden` selects the target identity; it is sealed for this
                    // server, so the server can open it even though the space it
                    // names is another identity's.
                    const iden = Cap.decrypt(&deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                    if (iden.tag != .iden) return error.CapDecryptFailed;
                    const contents = Cap.decrypt(&deriveKey(self.secret, self.id), m.contents) catch return error.CapDecryptFailed;
                    if (contents.tag != .mem) return error.CapDecryptFailed;
                    const count = try self.service.mount(self.id, iden.target.iden.id, contents.target.shared.prefix, m.dst, m.len);
                    return .{ .mount = .{ .payload = count, .err = .OK } };
                },
                .unmount => {
                    const m = req.data.unmount;
                    const iden = Cap.decrypt(&deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                    if (iden.tag != .iden) return error.CapDecryptFailed;
                    try self.service.unmount(self.id, iden.target.iden.id, m.dst);
                    return .{ .unmount = .{ .payload = {}, .err = .OK } };
                },
                .transfer => {
                    const t = req.data.transfer;
                    const cap = Cap.decrypt(&deriveKey(self.secret, self.id), t.tok) catch return error.CapDecryptFailed;
                    return .{ .transfer = .{ .payload = cap.encrypt(&deriveKey(self.secret, t.dest)), .err = .OK } };
                },
                .create => {
                    // The control block is the page the kernel keeps the new
                    // environment in. It is sealed for this server's identity,
                    // so the server opens it and speaks in hardware addresses.
                    const c = req.data.create;
                    const block = Cap.decrypt(&deriveKey(self.secret, self.id), c.control_block) catch return error.CapDecryptFailed;
                    if (block.tag != .mem) return error.CapDecryptFailed;
                    // The wire has no tag: a zero `addr` is what "inherit"
                    // looks like, so the service only sees the override.
                    const config: ?ECallConfig = if (c.ecall.addr == 0) null else c.ecall;
                    const new_id = try self.service.create(self.id, block.target.shared.prefix, config);
                    return .{ .create = .{ .payload = .{
                        .id = new_id,
                        .cap = self.identityCap(new_id),
                    }, .err = .OK } };
                },
                .getState => {
                    const m = req.data.getState;
                    const iden = Cap.decrypt(&deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                    if (iden.tag != .iden) return error.CapDecryptFailed;
                    if (!iden.target.iden.get_state) return error.PermissionDenied;
                    const state = try self.service.getState(self.id, iden.target.iden.id);
                    return .{ .getState = .{ .payload = state, .err = .OK } };
                },
                .waitFor => {
                    const m = req.data.waitFor;
                    const iden = Cap.decrypt(&deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                    if (iden.tag != .iden) return error.CapDecryptFailed;
                    if (!iden.target.iden.get_state) return error.PermissionDenied;
                    if (try self.service.waitFor(self.id, iden.target.iden.id)) |status| {
                        return .{ .waitFor = .{ .payload = status, .err = .OK } };
                    }
                    // Not halted yet: hold the request and answer it from
                    // `halted` when the thread exits.
                    if (self.pending_wait_len < self.pending_wait.len) {
                        self.pending_wait[self.pending_wait_len] = .{ .target = iden.target.iden.id, .req_id = req_id };
                        self.pending_wait_len += 1;
                    }
                    return null;
                },
                .setState => {
                    const m = req.data.setState;
                    const iden = Cap.decrypt(&deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                    if (iden.tag != .iden) return error.CapDecryptFailed;
                    if (!iden.target.iden.set_state) return error.PermissionDenied;
                    try self.service.setState(self.id, iden.target.iden.id, m.state);
                    return .{ .setState = .{ .payload = {}, .err = .OK } };
                },
                .sched_set => {
                    const m = req.data.sched_set;
                    const slice = Cap.decrypt(&deriveKey(self.secret, self.id), m.slice) catch return error.CapDecryptFailed;
                    if (slice.tag != .time) return error.CapDecryptFailed;
                    if (!slice.target.time.write) return error.PermissionDenied;
                    const iden = Cap.decrypt(&deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                    if (iden.tag != .iden) return error.CapDecryptFailed;
                    try self.service.schedSet(self.id, iden.target.iden.id, slice.target.time.slice);
                    return .{ .sched_set = .{ .payload = {}, .err = .OK } };
                },
                .sched_get => {
                    const m = req.data.sched_get;
                    const slice = Cap.decrypt(&deriveKey(self.secret, self.id), m.slice) catch return error.CapDecryptFailed;
                    if (slice.tag != .time) return error.CapDecryptFailed;
                    if (!slice.target.time.read) return error.PermissionDenied;
                    const scheduled = try self.service.schedGet(self.id, slice.target.time.slice);
                    const id = scheduled orelse return error.NotScheduled;
                    return .{ .sched_get = .{ .payload = id, .err = .OK } };
                },
                .sched_unset => {
                    const m = req.data.sched_unset;
                    const slice = Cap.decrypt(&deriveKey(self.secret, self.id), m.slice) catch return error.CapDecryptFailed;
                    if (slice.tag != .time) return error.CapDecryptFailed;
                    if (!slice.target.time.write) return error.PermissionDenied;
                    const iden = Cap.decrypt(&deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                    if (iden.tag != .iden) return error.CapDecryptFailed;
                    try self.service.schedUnset(self.id, iden.target.iden.id, slice.target.time.slice);
                    const cap: Cap = .{ .target = .{ .time = .{ .slice = slice.target.time.slice, .read = true, .write = true } }, .tag = .time };
                    return .{ .sched_unset = .{ .payload = cap.encrypt(&deriveKey(self.secret, self.id)), .err = .OK } };
                },
                .destroy => {
                    const m = req.data.destroy;
                    const iden = Cap.decrypt(&deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                    if (iden.tag != .iden) return error.CapDecryptFailed;
                    if (!iden.target.iden.destroy) return error.PermissionDenied;
                    // The kernel returns the page the environment lived in; the
                    // server reseals it as a memory capability for the caller.
                    const prefix = try self.service.destroy(self.id, iden.target.iden.id);
                    const cap: Cap = .{ .target = .{ .shared = .{
                        .prefix = prefix,
                        .read = true,
                        .write = true,
                        .execute = false,
                        .refcount = true,
                    } }, .tag = .mem };
                    return .{ .destroy = .{ .payload = cap.encrypt(&deriveKey(self.secret, self.id)), .err = .OK } };
                },
                .space_refcount => {
                    const m = req.data.space_refcount;
                    const frame = Cap.decrypt(&deriveKey(self.secret, self.id), m.frame) catch return error.CapDecryptFailed;
                    if (frame.tag != .mem) return error.CapDecryptFailed;
                    if (!frame.target.shared.refcount) return error.PermissionDenied;
                    const count = try self.service.space_refcount(self.id, frame.target.shared.prefix);
                    return .{ .space_refcount = .{ .payload = count, .err = .OK } };
                },
                .resolve => {
                    const m = req.data.resolve;
                    const phys = try self.service.resolve(self.id, m.addr);
                    return .{ .resolve = .{ .payload = phys, .err = .OK } };
                },
                .irq_bind => {
                    const m = req.data.irq_bind;
                    const irq_cap = Cap.decrypt(&deriveKey(self.secret, self.id), m.token) catch return error.CapDecryptFailed;
                    if (irq_cap.tag != .irq) return error.CapDecryptFailed;
                    try self.service.irq_bind(self.id, irq_cap.target.irq.irq, m.word);
                    return .{ .irq_bind = .{ .payload = {}, .err = .OK } };
                },
                else => return error.CapDecryptFailed,
            }
        }

        /// errorBody builds the error reply for `tag`. It is paired with `handle`
        /// so every branch above only has to report an error, not spell out the
        /// wire body for it.
        fn errorBody(tag: Tag, err: Error) P.RespBody {
            const wire: WireError = WireError.init(err);
            return switch (tag) {
                .whoami => .{ .whoami = .{ .id = 0, .cap = @splat(0) } },
                .mint_space => .{ .mint_space = .{ .payload = @splat(0), .err = wire } },
                .mint_compute => .{ .mint_compute = .{ .payload = @splat(0), .err = wire } },
                .split_compute => .{ .split_compute = .{ .payload = std.mem.zeroes([2]Cap.Token), .err = wire } },
                .mount => .{ .mount = .{ .payload = 0, .err = wire } },
                .unmount => .{ .unmount = .{ .payload = {}, .err = wire } },
                .transfer => .{ .transfer = .{ .payload = @splat(0), .err = wire } },
                .create => .{ .create = .{ .payload = .{ .id = 0, .cap = @splat(0) }, .err = wire } },
                .destroy => .{ .destroy = .{ .payload = @splat(0), .err = wire } },
                .space_refcount => .{ .space_refcount = .{ .payload = 0, .err = wire } },
                .resolve => .{ .resolve = .{ .payload = 0, .err = wire } },
                .irq_bind => .{ .irq_bind = .{ .payload = {}, .err = wire } },
                .setState => .{ .setState = .{ .payload = {}, .err = wire } },
                .sched_set => .{ .sched_set = .{ .payload = {}, .err = wire } },
                .sched_get => .{ .sched_get = .{ .payload = 0, .err = wire } },
                .sched_unset => .{ .sched_unset = .{ .payload = @splat(0), .err = wire } },
                .getState => .{ .getState = .{ .payload = std.mem.zeroes(Thread), .err = wire } },
                .waitFor => .{ .waitFor = .{ .payload = 0, .err = wire } },
                else => .{ .mount = .{ .payload = 0, .err = wire } },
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
}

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
