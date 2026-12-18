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

/// Prot is the access a leaf mapping grants. It carries only the bits a caller
/// is allowed to set; hardware- and kernel-owned bits (present, accessed,
/// dirty, global, ...) never appear here and are read back through
/// `ptnode_list`.
pub const Prot = packed struct(u8) {
    read: bool = false,
    write: bool = false,
    execute: bool = false,
    _pad: u5 = 0,
};

/// StopKind says why a thread stopped.
pub const StopKind = enum(u8) {
    /// exited with a status.
    exited,
    /// trapped: `code` is the machine trap cause and `addr` the fault address.
    faulted,
    _,
};

/// Stop is one stop event a `waitFor` reports: a thread exit or a synchronous
/// fault. It is delivered by the kernel straight to the waiter, not through an
/// ecall.
pub const Stop = extern struct {
    kind: StopKind = .exited,
    /// code is the exit status (exited) or machine trap cause (faulted).
    code: u64 = 0,
    /// addr is the faulting address (faulted), 0 otherwise.
    addr: u64 = 0,
    /// pc is the pc at the trap (faulted), 0 otherwise.
    pc: u64 = 0,
};

/// PttNode is the plaintext of a page-table-node capability: a run of
/// contiguous page-table nodes starting at the hardware address `base`, all at
/// the same radix `level` (0 is the leaf level).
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

/// NodeInfo is a page-table node as the service speaks it, before the server
/// seals it into a capability.
pub const NodeInfo = extern struct {
    base: u64,
    count: u16,
    level: u8,
};

/// list_count is how many raw entries `ptnode_list` returns in one reply: one
/// cache line. A request for more is rejected.
pub const list_count = 8;

/// ListResult is a window of raw page-table entries: `entries[0..len]`, with
/// `len` at most `list_count`.
pub const ListResult = extern struct {
    entries: [list_count]u64 = @splat(0),
    len: u32 = 0,
    _pad: u32 = 0,
};

/// EntryKind names what a `ptnode_get` entry holds.
pub const EntryKind = enum(u8) { frame, node, _ };

/// EntryInfo is what a `ptnode_get` finds: either a frame mapping or a child
/// node. The server turns it into the matching sealed capability.
pub const EntryInfo = extern struct {
    kind: EntryKind = .frame,
    /// level is the block level for a frame entry (0 for a 4 KiB leaf) or the
    /// radix level of a child node.
    level: u8 = 0,
    /// count is meaningful for a node: how many contiguous node pages the
    /// capability names.
    count: u16 = 0,
    _pad: u32 = 0,
    /// phys is the hardware address the entry names: the frame page, or the
    /// child node page.
    phys: u64 = 0,
    /// read, write, and execute are the permission bits carried into the
    /// minted capability.
    read: bool = false,
    write: bool = false,
    execute: bool = false,
    _pad2: [3]u8 = .{ 0, 0, 0 },
};

/// Entry is the result of a `ptnode_get`: the sealed capability plus the
/// metadata describing the entry it came from.
pub const Entry = extern struct {
    token: Cap.Token = @splat(0),
    info: EntryInfo = .{},
};

/// Cap is the plaintext of a capability
pub const Cap = packed struct(u128) {
    target: Target,
    tag: Type,

    pub const Target = packed union(u125) {
        /// shared is a prefix of physical memory.
        shared: packed struct {
            prefix: MemPrefix,
            read: bool,
            write: bool,
            execute: bool,
            /// refcount allows reading the frame's mount reference count.
            refcount: bool = false,
            _pad: u57 = 0,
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
            _pad: u93 = 0,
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
    /// space_refcount reports how many mounts a frame carries.
    space_refcount,
    /// irq_bind routes a device interrupt capability to a futex word.
    irq_bind,
    /// get_root reads an identity's page-table root as a ptnode capability.
    get_root,
    /// set_root installs an identity's page-table root from a ptnode capability.
    set_root,
    /// mem_size reports how many bytes a memory capability covers.
    mem_size,
    /// ptnode_create turns a frame capability into a page-table-node capability.
    ptnode_create,
    /// ptnode_destroy turns a page-table-node capability back into a frame one.
    ptnode_destroy,
    /// ptnode_put_entry writes a leaf mapping in one node.
    ptnode_put_entry,
    /// ptnode_put_range writes a run of leaf mappings in one node.
    ptnode_put_range,
    /// ptnode_put_block writes a block mapping in one node.
    ptnode_put_block,
    /// ptnode_put_index writes an index entry pointing at another node.
    ptnode_put_index,
    /// ptnode_get reads one entry and mints the capability it names.
    ptnode_get,
    /// ptnode_list reads a window of raw entries from one node.
    ptnode_list,
    /// ptnode_delete clears one entry in one node.
    ptnode_delete,
    /// ptnode_delete_range clears `count` consecutive entries in one node.
    ptnode_delete_range,
    /// tlb_flush invalidates translations for `[addr, addr+len)`.
    tlb_flush,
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
                /// root is the ptnode capability naming the new environment's
                /// page-table root. An all-zero token means the kernel owns the
                /// page tables, as it did before ptnodes existed.
                root: Cap.Token = @splat(0),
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
            /// get_root names the identity whose page-table root is read.
            get_root: extern struct {
                iden: Cap.Token,
            },
            /// set_root names the identity and the ptnode to install as its root.
            set_root: extern struct {
                iden: Cap.Token,
                root: Cap.Token,
            },
            /// mem_size names the memory capability whose width is asked for.
            mem_size: extern struct {
                frame: Cap.Token,
            },
            /// ptnode_create reinterprets the frames named by `mem` as
            /// `count` page-table nodes at `level`.
            ptnode_create: extern struct {
                mem: Cap.Token,
                count: u16,
                level: u8,
            },
            /// ptnode_destroy turns a node capability back into a frame one.
            ptnode_destroy: extern struct {
                node: Cap.Token,
            },
            /// ptnode_put_entry installs a leaf mapping in node `index`, slot
            /// `slot`, backed by `frame`.
            ptnode_put_entry: extern struct {
                node: Cap.Token,
                index: u16,
                slot: u16,
                frame: Cap.Token,
                /// frame_off is how many pages into the frame run the mapping
                /// starts.
                frame_off: u32,
                prot: Prot,
            },
            /// ptnode_put_range installs `count` consecutive leaf mappings in
            /// node `index`, starting at slot `slot` and frame page `frame_off`.
            ptnode_put_range: extern struct {
                node: Cap.Token,
                index: u16,
                slot: u16,
                frame: Cap.Token,
                frame_off: u32,
                count: u16,
                prot: Prot,
            },
            /// ptnode_put_block installs a block mapping at node `index`, slot
            /// `slot`, spanning 2^(9*level) pages of `frame`.
            ptnode_put_block: extern struct {
                node: Cap.Token,
                index: u16,
                slot: u16,
                frame: Cap.Token,
                frame_off: u32,
                level: u8,
                prot: Prot,
            },
            /// ptnode_put_index installs an index entry in node `index`, slot
            /// `slot`, pointing at another node.
            ptnode_put_index: extern struct {
                node: Cap.Token,
                index: u16,
                slot: u16,
                child: Cap.Token,
                child_index: u16,
            },
            /// ptnode_get reads node `index`, slot `slot` and mints the
            /// capability it names.
            ptnode_get: extern struct {
                node: Cap.Token,
                index: u16,
                slot: u16,
            },
            /// ptnode_list reads a window of raw entries from node `index`.
            ptnode_list: extern struct {
                node: Cap.Token,
                index: u16,
                offset: u16,
                count: u16,
            },
            /// ptnode_delete clears node `index`, slot `slot`.
            ptnode_delete: extern struct {
                node: Cap.Token,
                index: u16,
                slot: u16,
            },
            /// ptnode_delete_range clears `count` consecutive entries starting
            /// at slot `slot` in node `index`.
            ptnode_delete_range: extern struct {
                node: Cap.Token,
                index: u16,
                slot: u16,
                count: u16,
            },
            /// tlb_flush invalidates translations for the virtual range.
            tlb_flush: extern struct {
                addr: u64,
                len: u64,
            },
        }, Tag);

        pub const RespBody = extern union {
            pub const MintSpace = svc.Fallible(Cap.Token, WireError);
            pub const MintCompute = svc.Fallible(Cap.Token, WireError);
            pub const CurrentCompute = svc.Fallible(u64, WireError);
            pub const SplitCompute = svc.Fallible([2]Cap.Token, WireError);
            /// Mount reports how many bytes it mapped, which is what a server
            /// that cannot read the token needs to bound a later access.
            pub const Transfer = svc.Fallible(Cap.Token, WireError);
            pub const Create = svc.Fallible(IdentityCap, WireError);
            pub const SetState = svc.Fallible(void, WireError);
            pub const SchedSet = svc.Fallible(void, WireError);
            pub const SchedGet = svc.Fallible(Identity, WireError);
            /// SchedUnset returns a fresh capability naming the timeslice the
            /// identity was removed from.
            pub const SchedUnset = svc.Fallible(Cap.Token, WireError);
            pub const GetState = svc.Fallible(Thread, WireError);
            pub const WaitFor = svc.Fallible(Stop, WireError);
            pub const Destroy = svc.Fallible(Cap.Token, WireError);
            /// SpaceRefcount reports how many mounts a frame carries. `control`
            /// (MaxU32) means the kernel owns it as a control block.
            pub const SpaceRefcount = svc.Fallible(i64, WireError);
            pub const IrqBind = svc.Fallible(void, WireError);
            pub const GetRoot = svc.Fallible(Cap.Token, WireError);
            pub const SetRoot = svc.Fallible(void, WireError);
            pub const MemSize = svc.Fallible(u64, WireError);
            pub const PttNodeCreate = svc.Fallible(Cap.Token, WireError);
            pub const PttNodeDestroy = svc.Fallible(Cap.Token, WireError);
            pub const PttNodePutEntry = svc.Fallible(void, WireError);
            pub const PttNodePutRange = svc.Fallible(void, WireError);
            pub const PttNodePutBlock = svc.Fallible(void, WireError);
            pub const PttNodePutIndex = svc.Fallible(void, WireError);
            pub const PttNodeGet = svc.Fallible(Entry, WireError);
            pub const PttNodeList = svc.Fallible(ListResult, WireError);
            pub const PttNodeDelete = svc.Fallible(void, WireError);
            pub const PttNodeDeleteRange = svc.Fallible(void, WireError);
            pub const TlbFlush = svc.Fallible(void, WireError);

            whoami: IdentityCap,
            mint_space: MintSpace,
            mint_compute: MintCompute,
            current_compute: CurrentCompute,
            split_compute: SplitCompute,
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
            irq_bind: IrqBind,
            get_root: GetRoot,
            set_root: SetRoot,
            mem_size: MemSize,
            ptnode_create: PttNodeCreate,
            ptnode_destroy: PttNodeDestroy,
            ptnode_put_entry: PttNodePutEntry,
            ptnode_put_range: PttNodePutRange,
            ptnode_put_block: PttNodePutBlock,
            ptnode_put_index: PttNodePutIndex,
            ptnode_get: PttNodeGet,
            ptnode_list: PttNodeList,
            ptnode_delete: PttNodeDelete,
            ptnode_delete_range: PttNodeDeleteRange,
            tlb_flush: TlbFlush,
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
    /// A page moved between kernel and userspace while it was still
    /// referenced, or a node was destroyed while a tree still pointed at it.
    NotEmpty,
    /// A ptnode index, slot, or level is out of range or inconsistent.
    BadIndex,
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

/// client_inflight_capacity bounds the fixed in-flight request table user
/// programs build over their capability pipe. Linuxemu keeps one asynchronous
/// waitFor request per live guest task, so this needs enough headroom for a
/// multi-threaded toolchain plus a few synchronous capability calls.
pub const client_inflight_capacity = 512;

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
    ///
    /// Deprecated: new code should obtain frame capabilities by walking its own
    /// page table with `getRoot` + `ptnodeGet` (see `frameAt`). This entry point
    /// remains for services that hand out multi-page buffers and will be
    /// removed once those callers move to ptnode-based grants.
    pub fn mint_space(self: *Client, io: std.Io, addr: u64, len: u64) SendError!Cap.Token {
        const r = try self.transport.ask(io, .{
            .tag = .mint_space,
            .data = .{ .mint_space = .{ .addr = addr, .len = len } },
        });
        try r.mint_space.err.asError();
        return r.mint_space.payload;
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

    /// getState reads the hart state of the thread named by `iden`.
    pub fn getState(self: *Client, io: std.Io, iden: Cap.Token) SendError!mach.Thread {
        const r = try self.transport.ask(io, .{
            .tag = .getState,
            .data = .{ .getState = .{ .iden = iden } },
        });
        try r.getState.err.asError();
        return r.getState.payload;
    }

    /// waitFor blocks until the thread named by `iden` stops (exits or
    /// faults), then returns the stop event. The server holds the request open
    /// rather than answering, so a caller may `submit` several and await
    /// whichever finishes first.
    pub fn waitFor(self: *Client, io: std.Io, iden: Cap.Token) SendError!Stop {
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

    /// tryWaitFor returns the stop of a `submitWaitFor` that has already
    /// answered, and null otherwise, without blocking.
    pub fn tryWaitFor(self: *Client, id: u64) ?Stop {
        const r = self.transport.tryAwait(id) orelse return null;
        r.waitFor.err.asError() catch return null;
        return r.waitFor.payload;
    }

    /// forgetWaitFor drops an outstanding `submitWaitFor` from the client's
    /// in-flight table without waiting for its reply.
    pub fn forgetWaitFor(self: *Client, id: u64) void {
        self.transport.forget(id);
    }

    /// WaitPoll is the result of polling one outstanding `submitWaitFor`.
    pub const WaitPoll = union(enum) {
        pending,
        stopped: Stop,
        failed: Error,
    };

    /// pollWaitFor is `tryWaitFor` with an explicit distinction between a
    /// request still pending and one answered with an error. Either kind of
    /// answer removes the request from the client's in-flight table.
    pub fn pollWaitFor(self: *Client, id: u64) WaitPoll {
        const r = self.transport.tryAwait(id) orelse return .pending;
        r.waitFor.err.asError() catch |e| return .{ .failed = e };
        return .{ .stopped = r.waitFor.payload };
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
    pub fn create(self: *Client, io: std.Io, control_block: Cap.Token, root: Cap.Token, config: ?ECallConfig) SendError!IdentityCap {
        const r = try self.transport.ask(io, .{ .tag = .create, .data = .{ .create = .{
            .control_block = control_block,
            .root = root,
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
    pub fn space_refcount(self: *Client, io: std.Io, frame: Cap.Token) SendError!i64 {
        const r = try self.transport.ask(io, .{
            .tag = .space_refcount,
            .data = .{ .space_refcount = .{ .frame = frame } },
        });
        try r.space_refcount.err.asError();
        return r.space_refcount.payload;
    }

    /// getRoot returns the ptnode capability naming `iden`'s page-table root.
    pub fn getRoot(self: *Client, io: std.Io, iden: Cap.Token) SendError!Cap.Token {
        const r = try self.transport.ask(io, .{
            .tag = .get_root,
            .data = .{ .get_root = .{ .iden = iden } },
        });
        try r.get_root.err.asError();
        return r.get_root.payload;
    }

    /// setRoot installs `root` as `iden`'s page-table root. It is how a parent
    /// hands a child the tree it built.
    pub fn setRoot(self: *Client, io: std.Io, iden: Cap.Token, root: Cap.Token) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .set_root,
            .data = .{ .set_root = .{ .iden = iden, .root = root } },
        });
        try r.set_root.err.asError();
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

    /// ptnodeCreate reinterprets the frames named by `mem` as `count`
    /// page-table nodes at `level` and returns a capability naming them.
    /// `mem` must name unreferenced frames; the kernel refuses a page that is
    /// still mapped.
    pub fn ptnodeCreate(self: *Client, io: std.Io, mem: Cap.Token, count: u16, level: u8) SendError!Cap.Token {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_create,
            .data = .{ .ptnode_create = .{ .mem = mem, .count = count, .level = level } },
        });
        try r.ptnode_create.err.asError();
        return r.ptnode_create.payload;
    }

    /// ptnodeDestroy turns a node capability back into a frame capability. It
    /// fails if any node is still referenced.
    pub fn ptnodeDestroy(self: *Client, io: std.Io, node: Cap.Token) SendError!Cap.Token {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_destroy,
            .data = .{ .ptnode_destroy = .{ .node = node } },
        });
        try r.ptnode_destroy.err.asError();
        return r.ptnode_destroy.payload;
    }

    /// ptnodePutRange installs `count` consecutive leaf mappings in `node`'s
    /// page `index`, starting at `slot`, backed by `count` pages of `frame`
    /// from page `frame_off`. `slot + count` must not cross the table.
    pub fn ptnodePutRange(self: *Client, io: std.Io, node: Cap.Token, index: u16, slot: u16, frame: Cap.Token, frame_off: u32, count: u16, prot: Prot) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_put_range,
            .data = .{ .ptnode_put_range = .{ .node = node, .index = index, .slot = slot, .frame = frame, .frame_off = frame_off, .count = count, .prot = prot } },
        });
        try r.ptnode_put_range.err.asError();
    }

    /// ptnodePutBlock installs a block mapping at `node`'s page `index`, entry
    /// `slot`, spanning 2^(9*level) pages of `frame` from page `frame_off`.
    pub fn ptnodePutBlock(self: *Client, io: std.Io, node: Cap.Token, index: u16, slot: u16, frame: Cap.Token, frame_off: u32, level: u8, prot: Prot) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_put_block,
            .data = .{ .ptnode_put_block = .{ .node = node, .index = index, .slot = slot, .frame = frame, .frame_off = frame_off, .level = level, .prot = prot } },
        });
        try r.ptnode_put_block.err.asError();
    }

    /// ptnodePutEntry installs a leaf mapping in `node`'s page `index`, entry
    /// `slot`, backed by `frame`.
    pub fn ptnodePutEntry(self: *Client, io: std.Io, node: Cap.Token, index: u16, slot: u16, frame: Cap.Token, frame_off: u32, prot: Prot) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_put_entry,
            .data = .{ .ptnode_put_entry = .{ .node = node, .index = index, .slot = slot, .frame = frame, .frame_off = frame_off, .prot = prot } },
        });
        try r.ptnode_put_entry.err.asError();
    }

    /// ptnodePutIndex installs an index entry in `node`'s page `index`, entry
    /// `slot`, pointing at `child`'s page `child_index`.
    pub fn ptnodePutIndex(self: *Client, io: std.Io, node: Cap.Token, index: u16, slot: u16, child: Cap.Token, child_index: u16) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_put_index,
            .data = .{ .ptnode_put_index = .{ .node = node, .index = index, .slot = slot, .child = child, .child_index = child_index } },
        });
        try r.ptnode_put_index.err.asError();
    }

    /// ptnodeGet reads `node`'s page `index`, entry `slot`, and returns the
    /// capability the entry names (a frame or a child node) together with its
    /// metadata.
    pub fn ptnodeGet(self: *Client, io: std.Io, node: Cap.Token, index: u16, slot: u16) SendError!Entry {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_get,
            .data = .{ .ptnode_get = .{ .node = node, .index = index, .slot = slot } },
        });
        try r.ptnode_get.err.asError();
        return r.ptnode_get.payload;
    }

    /// ptnodeGetToken is `ptnodeGet` for callers that only need the token; it
    /// is kept as a convenience and is not the preferred inspection path.
    pub fn ptnodeGetToken(self: *Client, io: std.Io, node: Cap.Token, index: u16, slot: u16) SendError!Cap.Token {
        return (try self.ptnodeGet(io, node, index, slot)).token;
    }

    /// ptnodeList reads up to `list_count` raw entries from `node`'s page
    /// `index`, starting at entry `offset`. A request for more than
    /// `list_count` is rejected.
    pub fn ptnodeList(self: *Client, io: std.Io, node: Cap.Token, index: u16, offset: u16, count: u16) SendError!ListResult {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_list,
            .data = .{ .ptnode_list = .{ .node = node, .index = index, .offset = offset, .count = count } },
        });
        try r.ptnode_list.err.asError();
        return r.ptnode_list.payload;
    }

    /// ptnodeDelete clears `node`'s page `index`, entry `slot`.
    pub fn ptnodeDelete(self: *Client, io: std.Io, node: Cap.Token, index: u16, slot: u16) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_delete,
            .data = .{ .ptnode_delete = .{ .node = node, .index = index, .slot = slot } },
        });
        try r.ptnode_delete.err.asError();
    }

    /// ptnodeDeleteRange clears `count` consecutive entries starting at `slot`
    /// in `node`'s page `index`.
    pub fn ptnodeDeleteRange(self: *Client, io: std.Io, node: Cap.Token, index: u16, slot: u16, count: u16) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .ptnode_delete_range,
            .data = .{ .ptnode_delete_range = .{ .node = node, .index = index, .slot = slot, .count = count } },
        });
        try r.ptnode_delete_range.err.asError();
    }

    /// tlbFlush invalidates translations for `[addr, addr + len)` on the
    /// server's core.
    pub fn tlbFlush(self: *Client, io: std.Io, addr: u64, len: u64) SendError!void {
        const r = try self.transport.ask(io, .{
            .tag = .tlb_flush,
            .data = .{ .tlb_flush = .{ .addr = addr, .len = len } },
        });
        try r.tlb_flush.err.asError();
    }
};

/// vpn is the radix-tree index for `va` at `level`, where level 0 is the leaf
/// level and each level takes 9 bits of the virtual address.
pub fn vpn(va: u64, level: u5) u16 {
    const shift: u6 = @intCast(Space.PAGE_LOG_BYTES + 9 * @as(u6, level));
    return @intCast((va >> shift) & 0x1ff);
}

/// Frame is a frame capability obtained from a page-table walk, together with
/// where `va` sits inside the capability's span.
pub const Frame = struct {
    token: Cap.Token,
    info: EntryInfo,
    /// frame_off is the page offset of `va` inside the capability's `MemPrefix`.
    frame_off: u32,
    /// pages is the number of pages the capability covers.
    pages: u32,
};

/// frameAt walks the page table rooted at `root` to `va` using `ptnodeGet` and
/// returns the frame capability covering it, plus the offset of the page in
/// that capability. It is the ptnode-based replacement for `mint_space` when
/// the caller can name the page in its own address space.
pub fn frameAt(self: *Client, io: std.Io, root: Cap.Token, va: u64, levels: u5) SendError!Frame {
    var node = root;
    var level: u5 = levels - 1;
    var base: u64 = 0;
    while (true) {
        const shift: u6 = @intCast(Space.PAGE_LOG_BYTES + 9 * @as(u32, level));
        const slot = vpn(va, @intCast(level));
        const entry_base = base + (@as(u64, slot) << shift);
        const entry = self.ptnodeGet(io, node, 0, slot) catch |err| switch (err) {
            error.NotMounted => return error.NotMapped,
            else => return err,
        };
        switch (entry.info.kind) {
            .frame => {
                const pages: u64 = @as(u64, 1) << @intCast(9 * @as(u32, level));
                const block_span = pages << Space.PAGE_LOG_BYTES;
                if (va < entry_base or va >= entry_base + block_span) return error.NotMapped;
                const off: u64 = (va - entry_base) >> Space.PAGE_LOG_BYTES;
                return .{
                    .token = entry.token,
                    .info = entry.info,
                    .frame_off = @intCast(off),
                    .pages = @intCast(pages),
                };
            },
            .node => {
                if (level == 0) return error.NotMapped;
                base = entry_base;
                node = entry.token;
                level -= 1;
            },
            else => return error.NotMapped,
        }
    }
}

/// PageTable maps frames into a caller-built page table by walking it with the
/// ptnode primitives. It allocates interior nodes from caller-provided pools,
/// one pool per radix level, so the kernel never keeps a page-table allocator.
///
/// A pool is a ptnode capability naming a run of free nodes at one level. The
/// caller builds it from memory it has minted and unmapped (so the pages have
/// no userspace reference), then hands it over with `setPool`. Nodes are handed
/// out in order; a space that outgrows its pool fails with `OutOfMemory` rather
/// than allocating.
pub const PageTable = struct {
    client: *Client,
    io: std.Io,
    /// root is the capability naming the table's root node.
    root: Cap.Token,
    /// levels is how many radix levels the table has (4 on the machines dnu
    /// supports).
    levels: u5,
    /// pools[level] is the node run to draw level-`level` nodes from.
    pools: [max_levels]?Pool = @splat(null),
    /// used[level] is how many nodes have been handed out from that pool.
    used: [max_levels]u16 = @splat(0),

    pub const max_levels = 5;

    /// Pool is a run of free page-table nodes at one level.
    pub const Pool = struct { cap: Cap.Token, count: u16 };

    /// NodeRef names one node inside a ptnode run.
    const NodeRef = struct { cap: Cap.Token, index: u16 };

    /// init returns a builder over `root`.
    pub fn init(client: *Client, io: std.Io, root: Cap.Token, levels: u5) PageTable {
        return .{ .client = client, .io = io, .root = root, .levels = levels };
    }

    /// setPool installs the node run to allocate `level` nodes from.
    pub fn setPool(self: *PageTable, level: u4, cap: Cap.Token, count: u16) void {
        self.pools[level] = .{ .cap = cap, .count = count };
    }

    /// mapRange maps `count` pages of `frame` starting at page `frame_off` at
    /// `va`, choosing the largest aligned block for each chunk. The frame's
    /// size (from `memSize`) bounds the block size, since a block must be
    /// aligned to it. The request count is logarithmic in the run; the kernel
    /// writes one entry per block.
    pub fn mapRange(self: *PageTable, va: u64, frame: Cap.Token, frame_off: u32, count: u64, prot: Prot) SendError!void {
        const page_bytes: u64 = 4096;
        const frame_bytes = try self.client.memSize(self.io, frame);
        const max_block: u4 = 2;
        var i: u64 = 0;
        while (i < count) {
            const at = va + i * page_bytes;
            var level: u4 = 0;
            var l: u4 = 1;
            while (l <= max_block) : (l += 1) {
                const pages = @as(u64, 1) << @intCast(9 * @as(u6, l));
                const bytes = pages * page_bytes;
                if (bytes > frame_bytes) break;
                if (count - i < pages) break;
                if (at & (bytes - 1) != 0) break;
                if ((@as(u64, frame_off) + i) & (pages - 1) != 0) break;
                level = l;
            }
            if (level == 0) {
                const in_table = 512 - @as(u64, vpn(at, 0));
                const chunk = @min(count - i, in_table);
                const leaf = try self.ensure(at, 0);
                try self.client.ptnodePutRange(self.io, leaf.cap, leaf.index, vpn(at, 0), frame, frame_off + @as(u32, @intCast(i)), @intCast(chunk), prot);
                i += chunk;
            } else {
                const node = try self.ensure(at, level);
                try self.client.ptnodePutBlock(self.io, node.cap, node.index, vpn(at, level), frame, frame_off + @as(u32, @intCast(i)), @intCast(level), prot);
                i += @as(u64, 1) << @intCast(9 * @as(u6, level));
            }
        }
        try self.client.tlbFlush(self.io, va, count * page_bytes);
    }

    /// ensureRange creates the interior nodes covering every page in
    /// `[at, at + bytes)`, so a later `ptnode` write to any of them finds a
    /// path. It is how a caller pre-builds a region the kernel must reach,
    /// such as the capability pipe.
    pub fn ensureRange(self: *PageTable, at: u64, bytes: u64) SendError!void {
        if (bytes == 0) return;
        const end = std.math.add(u64, at, bytes) catch return error.CapDecryptFailed;
        var p = std.mem.alignBackward(u64, at, 512 * Space.PAGE_BYTES);
        while (p < end) : (p += 512 * Space.PAGE_BYTES) _ = try self.ensure(p, 0);
    }

    /// mapLeaves installs `count` pages of `frame` from page `frame_off` at
    /// `va` using only 4 KiB leaves, so the result is removable with `unmap`
    /// even when it is larger than one table.
    pub fn mapLeaves(self: *PageTable, va: u64, frame: Cap.Token, frame_off: u32, count: u64, prot: Prot) SendError!void {
        var i: u64 = 0;
        while (i < count) {
            const at = va + i * Space.PAGE_BYTES;
            const in_table = 512 - @as(u64, vpn(at, 0));
            const chunk = @min(count - i, in_table);
            const leaf = try self.ensure(at, 0);
            try self.client.ptnodePutRange(self.io, leaf.cap, leaf.index, vpn(at, 0), frame, frame_off + @as(u32, @intCast(i)), @intCast(chunk), prot);
            i += chunk;
        }
        try self.client.tlbFlush(self.io, va, count * Space.PAGE_BYTES);
    }

    /// unmapRange clears every entry covering `bytes` from `va`, deleting the
    /// largest aligned block that fits so a mapping made with `mapRange` comes
    /// apart in one entry per block rather than one per page.
    pub fn unmapRange(self: *PageTable, va: u64, bytes: u64) SendError!void {
        var at = va;
        var rem = bytes;
        while (rem > 0) {
            const gb = @as(u64, 1) << 30;
            const mb = @as(u64, 1) << 21;
            if (rem >= gb and at % gb == 0) {
                if (self.tryDeleteLevel(at, 2)) {
                    at += gb;
                    rem -= gb;
                    continue;
                }
            } else if (rem >= mb and at % mb == 0) {
                if (self.tryDeleteLevel(at, 1)) {
                    at += mb;
                    rem -= mb;
                    continue;
                }
            }
            try self.unmap(at);
            at += Space.PAGE_BYTES;
            rem -= @min(rem, Space.PAGE_BYTES);
        }
    }

    /// unmapLeavesRange clears leaf mappings covering `[va, va + bytes)` made
    /// with `mapLeaves`, without interpreting any interior entry as a block.
    /// `unmapRange` can delete whole interior index nodes in one call for
    /// mappings made with `mapRange`; doing that to a leaf-mapped tree orphans
    /// the leaf refcounts underneath. This walks only level-0 entries.
    pub fn unmapLeavesRange(self: *PageTable, va: u64, bytes: u64) SendError!void {
        if (bytes == 0) return;
        const end = std.math.add(u64, va, bytes) catch return error.CapDecryptFailed;
        var at = std.mem.alignBackward(u64, va, Space.PAGE_BYTES);
        while (at < end) {
            const remaining_pages = (end - at) / Space.PAGE_BYTES;
            const first = vpn(at, 0);
            const chunk: u64 = @min(512 - first, remaining_pages);
            const leaf = self.ensureNoAlloc(at, 0) orelse {
                at += chunk * Space.PAGE_BYTES;
                continue;
            };
            self.client.ptnodeDeleteRange(self.io, leaf.cap, leaf.index, first, @intCast(chunk)) catch |e| switch (e) {
                error.NotMounted => {},
                else => return e,
            };
            at += chunk * Space.PAGE_BYTES;
        }
        try self.client.tlbFlush(self.io, va, bytes);
    }

    /// tryDeleteLevel removes the entry naming the whole block at `level`
    /// covering `va`, if one exists. It leaves a child-table index in place so
    /// a single-page unmap inside a large mapped region never tears down the
    /// subtree holding its neighbours.
    fn tryDeleteLevel(self: *PageTable, va: u64, level: u4) bool {
        const node = self.ensureNoAlloc(va, level) orelse return false;
        const slot = vpn(va, level);
        const entry = self.client.ptnodeGet(self.io, node.cap, node.index, slot) catch return false;
        if (entry.info.kind != .frame or entry.info.level != level) return false;
        self.client.ptnodeDelete(self.io, node.cap, node.index, slot) catch return false;
        return true;
    }

    /// ensureNoAlloc is `ensure` without creating missing interior nodes.
    fn ensureNoAlloc(self: *PageTable, va: u64, level: u4) ?NodeRef {
        var node: NodeRef = .{ .cap = self.root, .index = 0 };
        var l: u5 = self.levels - 1;
        while (l > level) : (l -= 1) {
            const entry = self.client.ptnodeGet(self.io, node.cap, node.index, vpn(va, l)) catch return null;
            if (entry.info.kind != .node) return null;
            node = .{ .cap = entry.token, .index = 0 };
        }
        return node;
    }

    /// unmap clears the leaf at `va`.
    pub fn unmap(self: *PageTable, va: u64) SendError!void {
        const leaf = try self.ensure(va, 0);
        try self.client.ptnodeDelete(self.io, leaf.cap, leaf.index, vpn(va, 0));
        try self.client.tlbFlush(self.io, va, Space.PAGE_BYTES);
    }

    /// ensure returns the node at `level` covering `va`, creating the nodes on
    /// the path that do not exist yet.
    fn ensure(self: *PageTable, va: u64, level: u4) SendError!NodeRef {
        if (self.levels == 0 or level >= self.levels) return error.CapDecryptFailed;
        var node: NodeRef = .{ .cap = self.root, .index = 0 };
        var l: u5 = self.levels - 1;
        while (l > level) : (l -= 1) {
            const existing: ?Entry = self.client.ptnodeGet(self.io, node.cap, node.index, vpn(va, l)) catch |e| switch (e) {
                error.NotMounted => null,
                else => return e,
            };
            if (existing) |entry| {
                const cap = switch (entry.info.kind) {
                    .node => entry.token,
                    else => return error.AlreadyMapped,
                };
                node = .{ .cap = cap, .index = 0 };
            } else {
                const fresh = try self.allocNode(@intCast(l - 1));
                try self.client.ptnodePutIndex(self.io, node.cap, node.index, vpn(va, l), fresh.cap, fresh.index);
                node = fresh;
            }
        }
        return node;
    }

    /// allocNode hands out the next node from `level`'s pool.
    fn allocNode(self: *PageTable, level: u4) SendError!NodeRef {
        const pool = self.pools[level] orelse return error.OutOfMemory;
        if (self.used[level] >= pool.count) return error.OutOfMemory;
        const index = self.used[level];
        self.used[level] += 1;
        return .{ .cap = pool.cap, .index = index };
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
            /// create makes one new identity for `id`, the identity the request
            /// came in under. `control_block` names the single page the kernel
            /// will store the new environment in; the server has already turned
            /// the sealed token into the hardware prefix behind it. `config` is
            /// the child's ecall queues, or null to inherit the caller's; the
            /// server has already turned the wire's `addr == 0` into null.
            create: *const fn (ctx: ?*anyopaque, caller_id: Identity, control_block: MemPrefix, root: ?PttNode, config: ?ECallConfig) Error!Identity,
            /// getState reads the hart state of `target`'s thread.
            getState: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity) Error!Thread,
            /// waitFor reports the stop event of `target`'s thread if it has
            /// stopped, or null to ask the server to hold the request until
            /// it does.
            waitFor: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity) Error!?Stop,
            /// setState installs the hart state of `target`'s thread.
            setState: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity, state: Thread) Error!void,
            /// destroy removes `target` and everything it names, and returns
            /// the hardware page that held its state so the server can hand a
            /// capability for it back to the caller.
            destroy: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity) Error!MemPrefix,
            /// space_refcount reports how many mounts the frame named by
            /// `frame` carries. `control` (MaxU32) means the kernel owns it as
            /// an environment's control block.
            space_refcount: *const fn (ctx: ?*anyopaque, caller_id: Identity, frame: MemPrefix) Error!i64,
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
            /// ptnode_create reinterprets the frames named by `mem` as `count`
            /// page-table nodes at `level` and returns their description.
            /// get_root reads `target`'s page-table root.
            get_root: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity) Error!NodeInfo,
            /// set_root installs `root` as `target`'s page-table root.
            set_root: *const fn (ctx: ?*anyopaque, caller_id: Identity, target: Identity, root: PttNode) Error!void,
            ptnode_create: *const fn (ctx: ?*anyopaque, caller_id: Identity, mem: MemPrefix, count: u16, level: u8) Error!NodeInfo,
            /// ptnode_destroy turns a node capability back into the frame
            /// prefix it was made from, failing if any node is still
            /// referenced.
            ptnode_destroy: *const fn (ctx: ?*anyopaque, caller_id: Identity, node: PttNode) Error!MemPrefix,
            /// ptnode_put_entry installs a leaf mapping in `node`, slot `slot`,
            /// backed by `frame`.
            ptnode_put_entry: *const fn (ctx: ?*anyopaque, caller_id: Identity, node: PttNode, index: u16, slot: u16, frame: MemPrefix, frame_off: u32, prot: Prot) Error!void,
            /// ptnode_put_range installs `count` consecutive leaves in `node`.
            ptnode_put_range: *const fn (ctx: ?*anyopaque, caller_id: Identity, node: PttNode, index: u16, slot: u16, frame: MemPrefix, frame_off: u32, count: u16, prot: Prot) Error!void,
            /// ptnode_put_block installs a block mapping in `node`.
            ptnode_put_block: *const fn (ctx: ?*anyopaque, caller_id: Identity, node: PttNode, index: u16, slot: u16, frame: MemPrefix, frame_off: u32, level: u8, prot: Prot) Error!void,
            /// ptnode_put_index installs an index entry in `node`, slot `slot`,
            /// pointing at `child`.
            ptnode_put_index: *const fn (ctx: ?*anyopaque, caller_id: Identity, node: PttNode, index: u16, slot: u16, child: PttNode, child_index: u16) Error!void,
            /// ptnode_get reads `node`, slot `slot` and describes the entry.
            ptnode_get: *const fn (ctx: ?*anyopaque, caller_id: Identity, node: PttNode, index: u16, slot: u16) Error!EntryInfo,
            /// ptnode_list reads a window of raw entries from `node`.
            ptnode_list: *const fn (ctx: ?*anyopaque, caller_id: Identity, node: PttNode, index: u16, offset: u16, count: u16) Error!ListResult,
            /// ptnode_delete clears `node`, slot `slot`.
            ptnode_delete: *const fn (ctx: ?*anyopaque, caller_id: Identity, node: PttNode, index: u16, slot: u16) Error!void,
            /// ptnode_delete_range clears `count` consecutive entries in `node`.
            ptnode_delete_range: *const fn (ctx: ?*anyopaque, caller_id: Identity, node: PttNode, index: u16, slot: u16, count: u16) Error!void,
            /// tlb_flush invalidates translations for `[addr, addr + len)`.
            tlb_flush: *const fn (ctx: ?*anyopaque, caller_id: Identity, addr: u64, len: u64) Error!void,
        };

        /// init erases a concrete handler and its context.
        pub fn init(ctx: ?*anyopaque, vtable: *const VTable) Self {
            return .{ .ctx = ctx, .vtable = vtable };
        }

        pub fn mint_space(self: Self, caller_id: Identity, addr: u64, len: u64) Error!MemPrefix {
            return self.vtable.mint_space(self.ctx, caller_id, addr, len);
        }
        pub fn create(self: Self, caller_id: Identity, control_block: MemPrefix, root: ?PttNode, config: ?ECallConfig) Error!Identity {
            return self.vtable.create(self.ctx, caller_id, control_block, root, config);
        }
        pub fn getState(self: Self, caller_id: Identity, target: Identity) Error!Thread {
            return self.vtable.getState(self.ctx, caller_id, target);
        }
        pub fn waitFor(self: Self, caller_id: Identity, target: Identity) Error!?Stop {
            return self.vtable.waitFor(self.ctx, caller_id, target);
        }
        pub fn setState(self: Self, caller_id: Identity, target: Identity, state: Thread) Error!void {
            return self.vtable.setState(self.ctx, caller_id, target, state);
        }
        pub fn destroy(self: Self, caller_id: Identity, target: Identity) Error!MemPrefix {
            return self.vtable.destroy(self.ctx, caller_id, target);
        }
        pub fn space_refcount(self: Self, caller_id: Identity, frame: MemPrefix) Error!i64 {
            return self.vtable.space_refcount(self.ctx, caller_id, frame);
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
        pub fn get_root(self: Self, caller_id: Identity, target: Identity) Error!NodeInfo {
            return self.vtable.get_root(self.ctx, caller_id, target);
        }
        pub fn set_root(self: Self, caller_id: Identity, target: Identity, root: PttNode) Error!void {
            return self.vtable.set_root(self.ctx, caller_id, target, root);
        }
        pub fn ptnode_create(self: Self, caller_id: Identity, mem: MemPrefix, count: u16, level: u8) Error!NodeInfo {
            return self.vtable.ptnode_create(self.ctx, caller_id, mem, count, level);
        }
        pub fn ptnode_destroy(self: Self, caller_id: Identity, node: PttNode) Error!MemPrefix {
            return self.vtable.ptnode_destroy(self.ctx, caller_id, node);
        }
        pub fn ptnode_put_entry(self: Self, caller_id: Identity, node: PttNode, index: u16, slot: u16, frame: MemPrefix, frame_off: u32, prot: Prot) Error!void {
            return self.vtable.ptnode_put_entry(self.ctx, caller_id, node, index, slot, frame, frame_off, prot);
        }
        pub fn ptnode_put_range(self: Self, caller_id: Identity, node: PttNode, index: u16, slot: u16, frame: MemPrefix, frame_off: u32, count: u16, prot: Prot) Error!void {
            return self.vtable.ptnode_put_range(self.ctx, caller_id, node, index, slot, frame, frame_off, count, prot);
        }
        pub fn ptnode_put_block(self: Self, caller_id: Identity, node: PttNode, index: u16, slot: u16, frame: MemPrefix, frame_off: u32, level: u8, prot: Prot) Error!void {
            return self.vtable.ptnode_put_block(self.ctx, caller_id, node, index, slot, frame, frame_off, level, prot);
        }
        pub fn ptnode_put_index(self: Self, caller_id: Identity, node: PttNode, index: u16, slot: u16, child: PttNode, child_index: u16) Error!void {
            return self.vtable.ptnode_put_index(self.ctx, caller_id, node, index, slot, child, child_index);
        }
        pub fn ptnode_get(self: Self, caller_id: Identity, node: PttNode, index: u16, slot: u16) Error!EntryInfo {
            return self.vtable.ptnode_get(self.ctx, caller_id, node, index, slot);
        }
        pub fn ptnode_list(self: Self, caller_id: Identity, node: PttNode, index: u16, offset: u16, count: u16) Error!ListResult {
            return self.vtable.ptnode_list(self.ctx, caller_id, node, index, offset, count);
        }
        pub fn ptnode_delete(self: Self, caller_id: Identity, node: PttNode, index: u16, slot: u16) Error!void {
            return self.vtable.ptnode_delete(self.ctx, caller_id, node, index, slot);
        }
        pub fn ptnode_delete_range(self: Self, caller_id: Identity, node: PttNode, index: u16, slot: u16, count: u16) Error!void {
            return self.vtable.ptnode_delete_range(self.ctx, caller_id, node, index, slot, count);
        }
        pub fn tlb_flush(self: Self, caller_id: Identity, addr: u64, len: u64) Error!void {
            return self.vtable.tlb_flush(self.ctx, caller_id, addr, len);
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
        pending_wait: []PendingWait = &.{},
        pending_wait_len: usize = 0,
        /// pending_alloc, when set, lets the wait list grow past its initial
        /// capacity instead of silently dropping waiter requests.
        pending_alloc: ?std.mem.Allocator = null,

        const PendingWait = struct {
            target: Identity = 0,
            req_id: u64 = 0,
            /// ready marks a stop or error whose reply could not be posted yet
            /// because the reply lane was full. `drainWaitRepliesLocked` retries
            /// these before serving new requests.
            ready: bool = false,
            stop: Stop = .{},
            wait_err: WireError = .OK,
        };

        fn ensurePendingSlot(self: *@This()) Error!void {
            if (self.pending_wait_len < self.pending_wait.len) return;
            const alloc = self.pending_alloc orelse return error.OutOfMemory;
            const new_cap: usize = if (self.pending_wait.len == 0) 8 else self.pending_wait.len * 2;
            const fresh = try alloc.alloc(PendingWait, new_cap);
            if (self.pending_wait.len != 0) {
                @memcpy(fresh[0..self.pending_wait_len], self.pending_wait[0..self.pending_wait_len]);
                alloc.free(self.pending_wait);
            }
            self.pending_wait = fresh;
        }

        /// initWithAllocator is `init` with a backing allocator for the
        /// pending-wait list. The kernel uses it so a server can hold one
        /// waitFor per live environment.
        pub fn initWithAllocator(
            secret: *[32]u8,
            id: Identity,
            queue_mem: []const u8,
            service: Service(Thread),
            alloc: std.mem.Allocator,
        ) (dev.Pipe.InitError || std.mem.Allocator.Error)!@This() {
            var s = try init(secret, id, queue_mem, service);
            s.pending_alloc = alloc;
            return s;
        }

        /// deinitPending releases the grown wait list. Callers that used the
        /// default fixed-capacity init need not call it.
        pub fn deinitPending(self: *@This()) void {
            if (self.pending_alloc) |alloc| {
                if (self.pending_wait.len != 0) alloc.free(self.pending_wait);
            }
            self.pending_wait = &.{};
            self.pending_wait_len = 0;
        }

        /// pipe is this server's view of the pipe in `queue_mem`. It is the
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

        fn tryReplyWaitLocked(self: *@This(), pending: *const PendingWait) bool {
            const body: P.RespBody = if (pending.wait_err != .OK)
                .{ .waitFor = .{ .payload = .{}, .err = pending.wait_err } }
            else
                .{ .waitFor = .{ .payload = pending.stop, .err = .OK } };
            const response = P.Response{ .req_id = pending.req_id, .body = body };
            return self.pipe.lane(self.asker.base + 1).tryProduce(std.mem.asBytes(&response));
        }

        /// drainWaitRepliesLocked posts replies for stopped or destroyed targets
        /// whose waitFor reply could not fit in the reply lane when the event
        /// arrived. The caller must hold the server lock.
        fn drainWaitRepliesLocked(self: *@This()) bool {
            var progressed = false;
            var i: usize = 0;
            while (i < self.pending_wait_len) {
                if (!self.pending_wait[i].ready) {
                    i += 1;
                    continue;
                }
                if (!self.tryReplyWaitLocked(&self.pending_wait[i])) break;
                progressed = true;
                self.pending_wait_len -= 1;
                self.pending_wait[i] = self.pending_wait[self.pending_wait_len];
            }
            return progressed;
        }

        /// serveOneNB drains any pending notifications and ready wait replies,
        /// then serves one pending request without waiting for a request or
        /// `std.Io`, returning whether it made progress. It is the cooperative
        /// driver's entry: a request just consumed leaves the reply lane with
        /// room, so the reply never waits. The server lock is taken blocking:
        /// several cores may service the same cause VM at once, and a
        /// tryLock here can lose the request to a concurrent `pickCause`.
        pub fn serveOneNB(self: *@This()) bool {
            self.lock();
            defer self.unlock();
            const notified = self.drainNotify();
            const sent_wait = self.drainWaitRepliesLocked();
            const progress = notified != 0 or sent_wait;
            // Do not consume a request we cannot answer: a full reply lane would
            // drop the reply and hang the client.
            if (!self.pipe.lane(self.asker.base + 1).hasRoom(@sizeOf(P.Response))) return progress;
            var request: P.Request = undefined;
            if (self.pipe.lane(self.asker.base).tryConsume(std.mem.asBytes(&request)) == null) return progress;
            const body = serveHandle(self, request.req_id, request.body) orelse return true;
            const response = P.Response{ .req_id = request.req_id, .body = body };
            _ = self.pipe.lane(self.asker.base + 1).tryProduce(std.mem.asBytes(&response));
            return true;
        }

        /// halted records a stop for every `waitFor` held for `target`, now that
        /// it has exited with `status`, and reports whether it posted a reply. A
        /// waiter fields its `waitFor` on its own capability server, so the
        /// kernel asks every server, not just the target's. If the reply lane is
        /// full the event stays queued in `pending_wait` and is retried by
        /// `drainWaitRepliesLocked`.
        pub fn halted(self: *@This(), target: Identity, stop: Stop) bool {
            self.lock();
            defer self.unlock();
            var answered = self.drainWaitRepliesLocked();
            var i: usize = 0;
            while (i < self.pending_wait_len) {
                if (self.pending_wait[i].target != target) {
                    i += 1;
                    continue;
                }
                self.pending_wait[i].ready = true;
                self.pending_wait[i].stop = stop;
                self.pending_wait[i].wait_err = .OK;
                if (!self.tryReplyWaitLocked(&self.pending_wait[i])) {
                    i += 1;
                    continue;
                }
                answered = true;
                self.pending_wait_len -= 1;
                self.pending_wait[i] = self.pending_wait[self.pending_wait_len];
            }
            return answered;
        }

        /// failWaitersLocked answers every pending `waitFor` for `target` with
        /// an error. The caller already holds the server lock (it is used from
        /// the destroy handler, where a destroyed target can no longer report a
        /// stop event). Replies that do not fit in the reply lane are retried by
        /// `drainWaitRepliesLocked`.
        fn failWaitersLocked(self: *@This(), target: Identity, err: WireError) bool {
            var answered = false;
            var i: usize = 0;
            while (i < self.pending_wait_len) {
                if (self.pending_wait[i].target != target) {
                    i += 1;
                    continue;
                }
                self.pending_wait[i].ready = true;
                self.pending_wait[i].wait_err = err;
                if (!self.tryReplyWaitLocked(&self.pending_wait[i])) {
                    i += 1;
                    continue;
                }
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
                .root = true,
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
                    // An all-zero root token means the kernel owns the page
                    // tables; a ptnode token installs a caller-built tree.
                    const root: ?PttNode = if (std.mem.allEqual(u8, c.root[0..], 0)) null else blk: {
                        const r = Cap.decrypt(&deriveKey(self.secret, self.id), c.root) catch return error.CapDecryptFailed;
                        if (r.tag != .ptnode) return error.CapDecryptFailed;
                        break :blk r.target.ptnode;
                    };
                    // The wire has no tag: a zero `addr` is what "inherit"
                    // looks like, so the service only sees the override.
                    const config: ?ECallConfig = if (c.ecall.addr == 0) null else c.ecall;
                    const new_id = try self.service.create(self.id, block.target.shared.prefix, root, config);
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
                    if (try self.service.waitFor(self.id, iden.target.iden.id)) |stop| {
                        return .{ .waitFor = .{ .payload = stop, .err = .OK } };
                    }
                    // Not halted yet: hold the request and answer it from
                    // `halted` when the thread exits.
                    try self.ensurePendingSlot();
                    self.pending_wait[self.pending_wait_len] = .{ .target = iden.target.iden.id, .req_id = req_id };
                    self.pending_wait_len += 1;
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
                    const target_id = iden.target.iden.id;
                    const prefix = try self.service.destroy(self.id, target_id);
                    // A pending waitFor on a destroyed identity can no longer
                    // observe a stop event; answer it instead of leaking the
                    // request forever.
                    _ = self.failWaitersLocked(target_id, .Destroyed);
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
                .irq_bind => {
                    const m = req.data.irq_bind;
                    const irq_cap = Cap.decrypt(&deriveKey(self.secret, self.id), m.token) catch return error.CapDecryptFailed;
                    if (irq_cap.tag != .irq) return error.CapDecryptFailed;
                    try self.service.irq_bind(self.id, irq_cap.target.irq.irq, m.word);
                    return .{ .irq_bind = .{ .payload = {}, .err = .OK } };
                },
                .get_root => {
                    const m = req.data.get_root;
                    const iden = Cap.decrypt(&deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                    if (iden.tag != .iden) return error.CapDecryptFailed;
                    if (!iden.target.iden.root) return error.PermissionDenied;
                    const info = try self.service.get_root(self.id, iden.target.iden.id);
                    const cap: Cap = .{ .target = .{ .ptnode = .{
                        .base = @intCast(info.base),
                        .count = info.count,
                        .level = @intCast(info.level),
                        .read = true,
                        .write = true,
                        .execute = true,
                    } }, .tag = .ptnode };
                    return .{ .get_root = .{ .payload = cap.encrypt(&deriveKey(self.secret, self.id)), .err = .OK } };
                },
                .mem_size => {
                    const m = req.data.mem_size;
                    const frame = Cap.decrypt(&deriveKey(self.secret, self.id), m.frame) catch return error.CapDecryptFailed;
                    if (frame.tag != .mem) return error.CapDecryptFailed;
                    return .{ .mem_size = .{ .payload = frame.target.shared.prefix.bytes(), .err = .OK } };
                },
                .set_root => {
                    const m = req.data.set_root;
                    const iden = Cap.decrypt(&deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                    if (iden.tag != .iden) return error.CapDecryptFailed;
                    if (!iden.target.iden.root) return error.PermissionDenied;
                    const root = Cap.decrypt(&deriveKey(self.secret, self.id), m.root) catch return error.CapDecryptFailed;
                    if (root.tag != .ptnode) return error.CapDecryptFailed;
                    try self.service.set_root(self.id, iden.target.iden.id, root.target.ptnode);
                    return .{ .set_root = .{ .payload = {}, .err = .OK } };
                },
                .ptnode_create => {
                    const m = req.data.ptnode_create;
                    const mem = Cap.decrypt(&deriveKey(self.secret, self.id), m.mem) catch return error.CapDecryptFailed;
                    if (mem.tag != .mem) return error.CapDecryptFailed;
                    const info = try self.service.ptnode_create(self.id, mem.target.shared.prefix, m.count, m.level);
                    const cap: Cap = .{ .target = .{ .ptnode = .{
                        .base = @intCast(info.base),
                        .count = info.count,
                        .level = @intCast(info.level),
                        .read = true,
                        .write = true,
                        .execute = true,
                    } }, .tag = .ptnode };
                    return .{ .ptnode_create = .{ .payload = cap.encrypt(&deriveKey(self.secret, self.id)), .err = .OK } };
                },
                .ptnode_destroy => {
                    const m = req.data.ptnode_destroy;
                    const node = Cap.decrypt(&deriveKey(self.secret, self.id), m.node) catch return error.CapDecryptFailed;
                    if (node.tag != .ptnode) return error.CapDecryptFailed;
                    const prefix = try self.service.ptnode_destroy(self.id, node.target.ptnode);
                    const cap: Cap = .{ .target = .{ .shared = .{
                        .prefix = prefix,
                        .read = true,
                        .write = true,
                        .execute = false,
                        .refcount = true,
                    } }, .tag = .mem };
                    return .{ .ptnode_destroy = .{ .payload = cap.encrypt(&deriveKey(self.secret, self.id)), .err = .OK } };
                },
                .ptnode_put_entry => {
                    const m = req.data.ptnode_put_entry;
                    const node = Cap.decrypt(&deriveKey(self.secret, self.id), m.node) catch return error.CapDecryptFailed;
                    if (node.tag != .ptnode) return error.CapDecryptFailed;
                    const frame = Cap.decrypt(&deriveKey(self.secret, self.id), m.frame) catch return error.CapDecryptFailed;
                    if (frame.tag != .mem) return error.CapDecryptFailed;
                    try self.service.ptnode_put_entry(self.id, node.target.ptnode, m.index, m.slot, frame.target.shared.prefix, m.frame_off, m.prot);
                    return .{ .ptnode_put_entry = .{ .payload = {}, .err = .OK } };
                },
                .ptnode_put_range => {
                    const m = req.data.ptnode_put_range;
                    const node = Cap.decrypt(&deriveKey(self.secret, self.id), m.node) catch return error.CapDecryptFailed;
                    if (node.tag != .ptnode) return error.CapDecryptFailed;
                    const frame = Cap.decrypt(&deriveKey(self.secret, self.id), m.frame) catch return error.CapDecryptFailed;
                    if (frame.tag != .mem) return error.CapDecryptFailed;
                    try self.service.ptnode_put_range(self.id, node.target.ptnode, m.index, m.slot, frame.target.shared.prefix, m.frame_off, m.count, m.prot);
                    return .{ .ptnode_put_range = .{ .payload = {}, .err = .OK } };
                },
                .ptnode_put_block => {
                    const m = req.data.ptnode_put_block;
                    const node = Cap.decrypt(&deriveKey(self.secret, self.id), m.node) catch return error.CapDecryptFailed;
                    if (node.tag != .ptnode) return error.CapDecryptFailed;
                    const frame = Cap.decrypt(&deriveKey(self.secret, self.id), m.frame) catch return error.CapDecryptFailed;
                    if (frame.tag != .mem) return error.CapDecryptFailed;
                    try self.service.ptnode_put_block(self.id, node.target.ptnode, m.index, m.slot, frame.target.shared.prefix, m.frame_off, m.level, m.prot);
                    return .{ .ptnode_put_block = .{ .payload = {}, .err = .OK } };
                },
                .ptnode_put_index => {
                    const m = req.data.ptnode_put_index;
                    const node = Cap.decrypt(&deriveKey(self.secret, self.id), m.node) catch return error.CapDecryptFailed;
                    if (node.tag != .ptnode) return error.CapDecryptFailed;
                    const child = Cap.decrypt(&deriveKey(self.secret, self.id), m.child) catch return error.CapDecryptFailed;
                    if (child.tag != .ptnode) return error.CapDecryptFailed;
                    try self.service.ptnode_put_index(self.id, node.target.ptnode, m.index, m.slot, child.target.ptnode, m.child_index);
                    return .{ .ptnode_put_index = .{ .payload = {}, .err = .OK } };
                },
                .ptnode_get => {
                    const m = req.data.ptnode_get;
                    const node = Cap.decrypt(&deriveKey(self.secret, self.id), m.node) catch return error.CapDecryptFailed;
                    if (node.tag != .ptnode) return error.CapDecryptFailed;
                    const info = try self.service.ptnode_get(self.id, node.target.ptnode, m.index, m.slot);
                    const cap: Cap = switch (info.kind) {
                        .frame => blk: {
                            const block_log: u6 = @intCast(9 * @as(u32, info.level));
                            break :blk .{ .target = .{ .shared = .{
                                .prefix = .{ .start = @intCast(info.phys), .log_size = Space.PAGE_LOG_BYTES + block_log },
                                .read = info.read,
                                .write = info.write,
                                .execute = info.execute,
                            } }, .tag = .mem };
                        },
                        else => .{ .target = .{ .ptnode = .{
                            .base = @intCast(info.phys),
                            .count = info.count,
                            .level = @intCast(info.level),
                            .read = info.read,
                            .write = info.write,
                            .execute = info.execute,
                        } }, .tag = .ptnode },
                    };
                    const entry = Entry{ .token = cap.encrypt(&deriveKey(self.secret, self.id)), .info = info };
                    return .{ .ptnode_get = .{ .payload = entry, .err = .OK } };
                },
                .ptnode_list => {
                    const m = req.data.ptnode_list;
                    const node = Cap.decrypt(&deriveKey(self.secret, self.id), m.node) catch return error.CapDecryptFailed;
                    if (node.tag != .ptnode) return error.CapDecryptFailed;
                    const result = try self.service.ptnode_list(self.id, node.target.ptnode, m.index, m.offset, m.count);
                    return .{ .ptnode_list = .{ .payload = result, .err = .OK } };
                },
                .ptnode_delete => {
                    const m = req.data.ptnode_delete;
                    const node = Cap.decrypt(&deriveKey(self.secret, self.id), m.node) catch return error.CapDecryptFailed;
                    if (node.tag != .ptnode) return error.CapDecryptFailed;
                    try self.service.ptnode_delete(self.id, node.target.ptnode, m.index, m.slot);
                    return .{ .ptnode_delete = .{ .payload = {}, .err = .OK } };
                },
                .ptnode_delete_range => {
                    const m = req.data.ptnode_delete_range;
                    const node = Cap.decrypt(&deriveKey(self.secret, self.id), m.node) catch return error.CapDecryptFailed;
                    if (node.tag != .ptnode) return error.CapDecryptFailed;
                    try self.service.ptnode_delete_range(self.id, node.target.ptnode, m.index, m.slot, m.count);
                    return .{ .ptnode_delete_range = .{ .payload = {}, .err = .OK } };
                },
                .tlb_flush => {
                    const m = req.data.tlb_flush;
                    try self.service.tlb_flush(self.id, m.addr, m.len);
                    return .{ .tlb_flush = .{ .payload = {}, .err = .OK } };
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
                .transfer => .{ .transfer = .{ .payload = @splat(0), .err = wire } },
                .create => .{ .create = .{ .payload = .{ .id = 0, .cap = @splat(0) }, .err = wire } },
                .destroy => .{ .destroy = .{ .payload = @splat(0), .err = wire } },
                .space_refcount => .{ .space_refcount = .{ .payload = 0, .err = wire } },
                .irq_bind => .{ .irq_bind = .{ .payload = {}, .err = wire } },
                .get_root => .{ .get_root = .{ .payload = @splat(0), .err = wire } },
                .set_root => .{ .set_root = .{ .payload = {}, .err = wire } },
                .mem_size => .{ .mem_size = .{ .payload = 0, .err = wire } },
                .setState => .{ .setState = .{ .payload = {}, .err = wire } },
                .sched_set => .{ .sched_set = .{ .payload = {}, .err = wire } },
                .sched_get => .{ .sched_get = .{ .payload = 0, .err = wire } },
                .sched_unset => .{ .sched_unset = .{ .payload = @splat(0), .err = wire } },
                .getState => .{ .getState = .{ .payload = std.mem.zeroes(Thread), .err = wire } },
                .waitFor => .{ .waitFor = .{ .payload = .{}, .err = wire } },
                .ptnode_create => .{ .ptnode_create = .{ .payload = @splat(0), .err = wire } },
                .ptnode_destroy => .{ .ptnode_destroy = .{ .payload = @splat(0), .err = wire } },
                .ptnode_put_entry => .{ .ptnode_put_entry = .{ .payload = {}, .err = wire } },
                .ptnode_put_range => .{ .ptnode_put_range = .{ .payload = {}, .err = wire } },
                .ptnode_put_block => .{ .ptnode_put_block = .{ .payload = {}, .err = wire } },
                .ptnode_put_index => .{ .ptnode_put_index = .{ .payload = {}, .err = wire } },
                .ptnode_get => .{ .ptnode_get = .{ .payload = .{}, .err = wire } },
                .ptnode_list => .{ .ptnode_list = .{ .payload = .{}, .err = wire } },
                .ptnode_delete => .{ .ptnode_delete = .{ .payload = {}, .err = wire } },
                .ptnode_delete_range => .{ .ptnode_delete_range = .{ .payload = {}, .err = wire } },
                else => .{ .space_refcount = .{ .payload = 0, .err = wire } },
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
