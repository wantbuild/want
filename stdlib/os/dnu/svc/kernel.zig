//! kernel is the guest-side aggregate of the kernel's service protocols: the
//! capability service (`cap`), the page-table service (`pagetable`), the
//! many-address watch service (`watch`), and the kernel's own asynchronous
//! wait/notify API.
//!
//! Each sub-service owns its own `Service`, `Client`, and `Server`; this module
//! composes them so a caller holds one handle for all of them and a kernel
//! holds one handler for all of them. `waitFor` and `notify` are defined
//! directly on the kernel service rather than in a sub-service: they are the
//! kernel's own async primitive, not a capability a peer mints.
//!
//! The services share one `dev.Pipe`: each protocol's lanes are laid out in
//! sequence and every server is told where its lanes start.

const std = @import("std");
const dev = @import("dnu/dev");
const svc = @import("root.zig");
const mach = @import("dnu/mach");

const cap = @import("cap.zig");
const pagetable = @import("pagetable.zig");
const watch = @import("watch.zig");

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

/// Notify is one message on the kernel wait service's one-way notify lane: an
/// address and how many waiters to wake there.
pub const Notify = extern struct {
    addr: u64,
    num_waiter: u32,
};

/// IdentityCap is an identity and a capability that names it, carrying every
/// identity permission. `whoami` and `create` both return one: a caller mounts
/// and unmounts into its own space by naming the identity from `whoami`.
pub const IdentityCap = extern struct {
    id: cap.Identity,
    cap: cap.Cap.Token,
};

/// ComputeFound is what `getComputeByCore` answers with: the plaintext slice an
/// identity owns inside the requested window, and a capability naming it. The
/// slice is carried alongside the cap so the caller can schedule or compare
/// without opening the sealed token.
pub const ComputeFound = extern struct {
    /// core is the core the span runs on.
    core: u32 = 0,
    /// slice is the span itself, in round units.
    slice: cap.ThreadSlice = .{},
    /// cap is the sealed capability naming the span.
    cap: cap.Cap.Token,

    /// computeSlice reassembles the packed `ComputeSlice` the two fields spell.
    pub fn computeSlice(self: ComputeFound) cap.ComputeSlice {
        return .{ .core = self.core, .slice = self.slice };
    }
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

/// Tag names the kernel operation a request asks for.
pub const Tag = enum(u32) {
    /// whoami reports the server's identity.
    whoami,
    /// create makes a new identity and returns a capability to it.
    create,
    /// setState installs the hart state of an identity's thread.
    setState,
    /// getState reads the hart state of an identity's thread.
    getState,
    /// destroy removes an identity.
    destroy,
    /// irq_bind routes a device interrupt capability to a futex word.
    irq_bind,
    /// get_root reads an identity's page-table root as a ptnode capability.
    get_root,
    /// set_root installs an identity's page-table root from a ptnode capability.
    set_root,
    /// current_compute reports the caller's current timeslice itself.
    current_compute,
    /// split_compute splits a timeslice capability in two.
    split_compute,
    /// sched_set puts an identity's thread in a timeslice.
    sched_set,
    /// sched_get reads the identity scheduled at a timeslice.
    sched_get,
    /// sched_unset removes an identity from a timeslice.
    sched_unset,
    /// getComputeByCore reads where an identity is scheduled on a core and
    /// returns a capability for the part inside a window.
    getComputeByCore,
    /// waitFor blocks until an identity's thread exits, then answers with its
    /// status.
    waitFor,
    /// A tag the peer invented: the server rejects it rather than trapping.
    _,
};

/// WaitProtocol builds the wire types for the kernel's own operations and the
/// one-way notify lane that wakes waiters beside them.
fn WaitProtocol() type {
    return struct {
        pub const ReqBody = svc.WireUnion(extern union {
            whoami: void,
            /// create carries the child's ecall queues as `ECallConfig`; its
            /// `addr` is the discriminator and 0 means inherit.
            create: extern struct {
                /// control_block is a single page the kernel keeps the new
                /// environment's state in.
                control_block: cap.Cap.Token,
                /// control_block_off is how many pages into the control block's
                /// frame the page starts.
                control_block_off: u32 = 0,
                /// root names the new environment's page-table root. An
                /// all-zero token means the kernel owns the page tables.
                root: cap.Cap.Token = @splat(0),
                ecall: ECallConfig,
            },
            setState: extern struct {
                /// iden names the identity whose thread state is set.
                iden: cap.Cap.Token,
                /// state is the hart state to install.
                state: mach.Thread,
            },
            getState: extern struct {
                /// iden names the identity whose thread state is read.
                iden: cap.Cap.Token,
            },
            destroy: extern struct {
                /// iden names the identity to destroy.
                iden: cap.Cap.Token,
            },
            /// irq_bind names the interrupt capability and the futex word an
            /// interrupt on its line should wake.
            irq_bind: extern struct {
                token: cap.Cap.Token,
                word: u64,
            },
            /// get_root names the identity whose page-table root is read.
            get_root: extern struct {
                iden: cap.Cap.Token,
            },
            /// set_root names the identity and the ptnode to install as its root.
            set_root: extern struct {
                iden: cap.Cap.Token,
                root: cap.Cap.Token,
            },
            current_compute: extern struct {},
            split_compute: extern struct {
                /// slice names the timeslice to split.
                slice: cap.Cap.Token,
                /// offset is how many units from the slice's start the split is.
                offset: u32,
            },
            sched_set: extern struct {
                /// slice names the timeslice to run the identity in.
                slice: cap.Cap.Token,
                /// iden names the identity to schedule.
                iden: cap.Cap.Token,
            },
            sched_get: extern struct {
                /// slice names the timeslice to read.
                slice: cap.Cap.Token,
            },
            sched_unset: extern struct {
                /// iden names the identity to unschedule.
                iden: cap.Cap.Token,
                /// slice names the timeslice to remove the identity from.
                slice: cap.Cap.Token,
            },
            /// getComputeByCore names the identity, the core to read, and the
            /// window `[offset, offset + len)` of timeslot units to search.
            getComputeByCore: extern struct {
                iden: cap.Cap.Token,
                core: u32,
                offset: u32,
                len: u32,
            },
            waitFor: extern struct {
                /// iden names the identity whose thread is awaited.
                iden: cap.Cap.Token,
            },
        }, Tag);

        pub const RespBody = extern union {
            pub const Create = svc.Fallible(IdentityCap, cap.WireError);
            pub const SetState = svc.Fallible(void, cap.WireError);
            pub const GetState = svc.Fallible(mach.Thread, cap.WireError);
            pub const Destroy = svc.Fallible(cap.Cap.Token, cap.WireError);
            pub const IrqBind = svc.Fallible(void, cap.WireError);
            pub const GetRoot = svc.Fallible(cap.Cap.Token, cap.WireError);
            pub const SetRoot = svc.Fallible(void, cap.WireError);
            pub const CurrentCompute = svc.Fallible(u64, cap.WireError);
            pub const SplitCompute = svc.Fallible([2]cap.Cap.Token, cap.WireError);
            pub const SchedSet = svc.Fallible(void, cap.WireError);
            pub const SchedGet = svc.Fallible(cap.Identity, cap.WireError);
            /// SchedUnset returns a fresh capability naming the timeslice the
            /// identity was removed from.
            pub const SchedUnset = svc.Fallible(cap.Cap.Token, cap.WireError);
            /// GetComputeByCore returns the identity's scheduled span inside
            /// the requested window, with a capability naming it.
            pub const GetComputeByCore = svc.Fallible(ComputeFound, cap.WireError);
            pub const WaitFor = svc.Fallible(Stop, cap.WireError);

            whoami: IdentityCap,
            create: Create,
            setState: SetState,
            getState: GetState,
            destroy: Destroy,
            irq_bind: IrqBind,
            get_root: GetRoot,
            set_root: SetRoot,
            current_compute: CurrentCompute,
            split_compute: SplitCompute,
            sched_set: SchedSet,
            sched_get: SchedGet,
            sched_unset: SchedUnset,
            getComputeByCore: GetComputeByCore,
            waitFor: WaitFor,
        };

        pub const proto = svc.AskProtocol(@This().ReqBody, @This().RespBody, false);
        pub const Request = @This().proto.Request;
        pub const Response = @This().proto.Response;

        /// notify_lane sits ahead of the request and reply lanes; ask_base is
        /// where the Ask protocol's own lanes start.
        pub const notify_lane = 0;
        pub const ask_base = 1;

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

        pub const client_lanes = [1]dev.Pipe.LaneSpec{notify_client_lane} ++ @This().proto.client_lanes;
        pub const server_lanes = [1]dev.Pipe.LaneSpec{notify_server_lane} ++ @This().proto.server_lanes;
        pub const client_config = dev.Pipe.Config{ .lanes = &@This().client_lanes };
        pub const server_config = dev.Pipe.Config{ .lanes = &@This().server_lanes };
        pub const pipe_size = @This().client_config.size();
    };
}

/// The kernel's wait protocol, and the lane indexes and layout of its pipe.
pub const wait_proto = WaitProtocol().proto;
pub const wait_lanes = WaitProtocol().client_lanes;
pub const wait_server_lanes = WaitProtocol().server_lanes;
pub const wait_notify_lane = WaitProtocol().notify_lane;
pub const wait_ask_base = WaitProtocol().ask_base;
pub const wait_pipe_size = WaitProtocol().pipe_size;

/// WaitSendError is what a wait/notify call can report.
pub const WaitSendError = wait_proto.Error || cap.Error;

/// client_inflight_capacity bounds the fixed in-flight request table user
/// programs build over the kernel wait pipe. Linuxemu keeps one asynchronous
/// waitFor request per live guest task, so this needs enough headroom for a
/// multi-threaded toolchain plus a few synchronous calls.
pub const client_inflight_capacity = 512;

/// AsyncService is the kernel's handler for its own `waitFor` and `notify`
/// operations. It is part of the kernel service, not a sub-service a peer
/// speaks to.
pub const AsyncService = struct {
    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// waitFor reports the stop event of `target`'s thread if it has
        /// stopped, or null to ask the server to hold the request until it
        /// does.
        waitFor: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity) cap.Error!?Stop,
        /// notify wakes `num_waiter` waiters at `addr`.
        notify: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, addr: u64, num_waiter: u32) cap.Error!void,
    };

    pub fn init(ctx: ?*anyopaque, vtable: *const VTable) AsyncService {
        return .{ .ctx = ctx, .vtable = vtable };
    }

    pub fn waitFor(self: AsyncService, caller_id: cap.Identity, target: cap.Identity) cap.Error!?Stop {
        return self.vtable.waitFor(self.ctx, caller_id, target);
    }

    pub fn notify(self: AsyncService, caller_id: cap.Identity, addr: u64, num_waiter: u32) cap.Error!void {
        return self.vtable.notify(self.ctx, caller_id, addr, num_waiter);
    }
};

/// Service is the kernel's handler side: one handler interface per sub-service,
/// plus the kernel's own identity and async operations.
pub const Service = struct {
    /// cap answers memory, compute, and transfer requests.
    cap: cap.Service,
    /// page_table answers ptnode requests.
    page_table: pagetable.Service,
    /// watch installs many-address watches.
    watch: watch.Handler,
    /// async answers the kernel's own waitFor and notify operations.
    async: AsyncService,

    /// ctx and vtable answer the kernel's own identity operations. They are
    /// methods on the kernel service rather than a sub-service: the kernel is
    /// what mints identities, so there is no capability to delegate to.
    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// whoami reports the kernel's own identity and a capability naming it.
        whoami: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity) cap.Error!IdentityCap,
        /// create makes one new identity for `caller_id`.
        create: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, control_block: cap.MemPrefix, control_block_off: u32, root: ?cap.PttNode, config: ?ECallConfig) cap.Error!cap.Identity,
        /// destroy removes `target` and everything it names, returning the page
        /// that held its state.
        destroy: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity) cap.Error!cap.MemPrefix,
        /// setState installs the hart state of `target`'s thread.
        setState: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, state: mach.Thread) cap.Error!void,
        /// getState reads the hart state of `target`'s thread.
        getState: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity) cap.Error!mach.Thread,
        /// irq_bind routes the device interrupt named by `irq` to wake waiters
        /// on the word at `word` in the caller's space.
        irq_bind: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, irq: u32, word: u64) cap.Error!void,
        /// get_root reads `target`'s page-table root.
        get_root: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity) cap.Error!pagetable.NodeInfo,
        /// set_root installs `root` as `target`'s page-table root.
        set_root: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, root: cap.PttNode) cap.Error!void,
        /// currentSlice reports the timeslice the caller is currently
        /// scheduled in, or `NotScheduled` when it is not scheduled.
        currentSlice: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity) cap.Error!cap.ComputeSlice,
        /// schedSet puts `target`'s thread in `slice`.
        schedSet: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, slice: cap.ComputeSlice) cap.Error!void,
        /// schedGet reads the identity scheduled at `slice`, or null when
        /// nothing is.
        schedGet: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, slice: cap.ComputeSlice) cap.Error!?cap.Identity,
        /// schedUnset removes `target`'s thread from `slice`, reporting
        /// `NotScheduled` when it is not there.
        schedUnset: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, slice: cap.ComputeSlice) cap.Error!void,
        /// getComputeByCore returns the part of `target`'s schedule on `core`
        /// that lies inside `[offset, offset + len)`, or `NoComputeFound`.
        getComputeByCore: *const fn (ctx: ?*anyopaque, caller_id: cap.Identity, target: cap.Identity, core: u32, offset: u32, len: u32) cap.Error!cap.ComputeSlice,
    };

    pub fn whoami(self: Service, caller_id: cap.Identity) cap.Error!IdentityCap {
        return self.vtable.whoami(self.ctx, caller_id);
    }
    pub fn create(self: Service, caller_id: cap.Identity, control_block: cap.MemPrefix, control_block_off: u32, root: ?cap.PttNode, config: ?ECallConfig) cap.Error!cap.Identity {
        return self.vtable.create(self.ctx, caller_id, control_block, control_block_off, root, config);
    }
    pub fn destroy(self: Service, caller_id: cap.Identity, target: cap.Identity) cap.Error!cap.MemPrefix {
        return self.vtable.destroy(self.ctx, caller_id, target);
    }
    pub fn setState(self: Service, caller_id: cap.Identity, target: cap.Identity, state: mach.Thread) cap.Error!void {
        return self.vtable.setState(self.ctx, caller_id, target, state);
    }
    pub fn getState(self: Service, caller_id: cap.Identity, target: cap.Identity) cap.Error!mach.Thread {
        return self.vtable.getState(self.ctx, caller_id, target);
    }
    pub fn irq_bind(self: Service, caller_id: cap.Identity, irq: u32, word: u64) cap.Error!void {
        return self.vtable.irq_bind(self.ctx, caller_id, irq, word);
    }
    pub fn get_root(self: Service, caller_id: cap.Identity, target: cap.Identity) cap.Error!pagetable.NodeInfo {
        return self.vtable.get_root(self.ctx, caller_id, target);
    }
    pub fn set_root(self: Service, caller_id: cap.Identity, target: cap.Identity, root: cap.PttNode) cap.Error!void {
        return self.vtable.set_root(self.ctx, caller_id, target, root);
    }
    pub fn currentSlice(self: Service, caller_id: cap.Identity) cap.Error!cap.ComputeSlice {
        return self.vtable.currentSlice(self.ctx, caller_id);
    }
    pub fn schedSet(self: Service, caller_id: cap.Identity, target: cap.Identity, slice: cap.ComputeSlice) cap.Error!void {
        return self.vtable.schedSet(self.ctx, caller_id, target, slice);
    }
    pub fn schedGet(self: Service, caller_id: cap.Identity, slice: cap.ComputeSlice) cap.Error!?cap.Identity {
        return self.vtable.schedGet(self.ctx, caller_id, slice);
    }
    pub fn schedUnset(self: Service, caller_id: cap.Identity, target: cap.Identity, slice: cap.ComputeSlice) cap.Error!void {
        return self.vtable.schedUnset(self.ctx, caller_id, target, slice);
    }
    pub fn getComputeByCore(self: Service, caller_id: cap.Identity, target: cap.Identity, core: u32, offset: u32, len: u32) cap.Error!cap.ComputeSlice {
        return self.vtable.getComputeByCore(self.ctx, caller_id, target, core, offset, len);
    }
};

/// Client is the guest side of the kernel service: one client per sub-service,
/// all sharing a single pipe.
pub const Client = struct {
    cap: cap.Client,
    page_table: pagetable.Client,
    watch: watch.Client,
    /// wait is the transport the kernel's waitFor/notify protocol asks over.
    wait: wait_proto.Service,
    /// wait_lane is the one-way notify lane that sits beside the wait ask lanes.
    wait_lane: dev.Pipe.Lane,

    /// init composes the clients over one shared pipe. `cap_transport`,
    /// `page_table_transport`, and `wait_transport` are the ask transports for
    /// each request/response protocol; `watch` is the two-lane watch view.
    pub fn init(
        cap_transport: cap.proto.Service,
        page_table_transport: pagetable.proto.Service,
        wait_transport: wait_proto.Service,
        wait_lane: dev.Pipe.Lane,
        watch_view: dev.PipeView,
    ) Client {
        return .{
            .cap = cap.Client.init(cap_transport),
            .page_table = pagetable.Client.init(page_table_transport),
            .wait = wait_transport,
            .wait_lane = wait_lane,
            .watch = watch.Client.init(watch_view),
        };
    }

    /// notify wakes `num_waiter` of the waiters at `addr`. It is one-way and
    /// never blocks: a full lane is reported as `WouldBlock`.
    pub fn notify(self: *Client, io: std.Io, addr: u64, num_waiter: u32) error{WouldBlock}!void {
        _ = io;
        const n: Notify = .{ .addr = addr, .num_waiter = num_waiter };
        if (!self.wait_lane.tryProduce(std.mem.asBytes(&n))) return error.WouldBlock;
    }

    /// waitFor blocks until the thread named by `iden` stops (exits or
    /// faults), then returns the stop event.
    pub fn waitFor(self: *Client, io: std.Io, iden: cap.Cap.Token) WaitSendError!Stop {
        const r = try self.wait.ask(io, .{
            .tag = .waitFor,
            .data = .{ .waitFor = .{ .iden = iden } },
        });
        try r.waitFor.err.asError();
        return r.waitFor.payload;
    }

    /// submitWaitFor starts a `waitFor` without waiting and returns its request
    /// id, so a caller can await several children at once.
    pub fn submitWaitFor(self: *Client, io: std.Io, iden: cap.Cap.Token) WaitSendError!u64 {
        return self.wait.submit(io, .{ .tag = .waitFor, .data = .{ .waitFor = .{ .iden = iden } } });
    }

    /// tryWaitFor returns the stop of a `submitWaitFor` that has already
    /// answered, and null otherwise, without blocking.
    pub fn tryWaitFor(self: *Client, id: u64) ?Stop {
        const r = self.wait.tryAwait(id) orelse return null;
        r.waitFor.err.asError() catch return null;
        return r.waitFor.payload;
    }

    /// forgetWaitFor drops an outstanding `submitWaitFor` from the client's
    /// in-flight table without waiting for its reply.
    pub fn forgetWaitFor(self: *Client, id: u64) void {
        self.wait.forget(id);
    }

    /// WaitPoll is the result of polling one outstanding `submitWaitFor`.
    pub const WaitPoll = union(enum) {
        pending,
        stopped: Stop,
        failed: cap.Error,
    };

    /// pollWaitFor is `tryWaitFor` with an explicit distinction between a
    /// request still pending and one answered with an error.
    pub fn pollWaitFor(self: *Client, id: u64) WaitPoll {
        const r = self.wait.tryAwait(id) orelse return .pending;
        r.waitFor.err.asError() catch |e| return .{ .failed = e };
        return .{ .stopped = r.waitFor.payload };
    }

    /// replyWake is the wait reply lane's head cursor, the word that changes
    /// when a reply arrives.
    pub fn replyWake(self: *Client) *const u64 {
        return self.wait.wakeWord();
    }

    /// whoami returns the identity the kernel associates with this client, and
    /// a capability that names it.
    pub fn whoami(self: *Client, io: std.Io) WaitSendError!IdentityCap {
        const r = try self.wait.ask(io, .{ .tag = .whoami, .data = .{ .whoami = {} } });
        return r.whoami;
    }

    /// create asks the kernel for a new identity and returns its id together
    /// with a capability to it.
    pub fn create(self: *Client, io: std.Io, control_block: cap.Cap.Token, control_block_off: u32, root: cap.Cap.Token, config: ?ECallConfig) WaitSendError!IdentityCap {
        const r = try self.wait.ask(io, .{ .tag = .create, .data = .{ .create = .{
            .control_block = control_block,
            .control_block_off = control_block_off,
            .root = root,
            .ecall = config orelse .{},
        } } });
        try r.create.err.asError();
        return r.create.payload;
    }

    /// destroy removes the identity named by `iden` and everything it names,
    /// and returns a capability naming the page that held its state.
    pub fn destroy(self: *Client, io: std.Io, iden: cap.Cap.Token) WaitSendError!cap.Cap.Token {
        const r = try self.wait.ask(io, .{ .tag = .destroy, .data = .{ .destroy = .{ .iden = iden } } });
        try r.destroy.err.asError();
        return r.destroy.payload;
    }

    /// setState installs `state` as the hart state of the thread named by
    /// `iden`.
    pub fn setState(self: *Client, io: std.Io, iden: cap.Cap.Token, state: mach.Thread) WaitSendError!void {
        const r = try self.wait.ask(io, .{ .tag = .setState, .data = .{ .setState = .{ .iden = iden, .state = state } } });
        try r.setState.err.asError();
    }

    /// getState reads the hart state of the thread named by `iden`.
    pub fn getState(self: *Client, io: std.Io, iden: cap.Cap.Token) WaitSendError!mach.Thread {
        const r = try self.wait.ask(io, .{ .tag = .getState, .data = .{ .getState = .{ .iden = iden } } });
        try r.getState.err.asError();
        return r.getState.payload;
    }

    /// bindIrq routes the device interrupt named by `token` to wake waiters on
    /// the futex word at `word`.
    pub fn bindIrq(self: *Client, io: std.Io, token: cap.Cap.Token, word: u64) WaitSendError!void {
        const r = try self.wait.ask(io, .{ .tag = .irq_bind, .data = .{ .irq_bind = .{ .token = token, .word = word } } });
        try r.irq_bind.err.asError();
    }

    /// getRoot returns the ptnode capability naming `iden`'s page-table root.
    pub fn getRoot(self: *Client, io: std.Io, iden: cap.Cap.Token) WaitSendError!cap.Cap.Token {
        const r = try self.wait.ask(io, .{ .tag = .get_root, .data = .{ .get_root = .{ .iden = iden } } });
        try r.get_root.err.asError();
        return r.get_root.payload;
    }

    /// setRoot installs `root` as `iden`'s page-table root. It is how a parent
    /// hands a child the tree it built.
    pub fn setRoot(self: *Client, io: std.Io, iden: cap.Cap.Token, root: cap.Cap.Token) WaitSendError!void {
        const r = try self.wait.ask(io, .{ .tag = .set_root, .data = .{ .set_root = .{ .iden = iden, .root = root } } });
        try r.set_root.err.asError();
    }

    /// currentCompute reads the caller's current timeslice. A caller that wants
    /// to split its slice into shares needs its length and the capability is
    /// sealed, so it is read here instead.
    pub fn currentCompute(self: *Client, io: std.Io) WaitSendError!u64 {
        const r = try self.wait.ask(io, .{ .tag = .current_compute, .data = .{ .current_compute = .{} } });
        try r.current_compute.err.asError();
        return r.current_compute.payload;
    }

    /// split_compute splits the timeslice named by `tok` at `offset` units from
    /// its start and returns capabilities for the two disjoint parts. The first
    /// part is `offset` units long; the second is the rest.
    pub fn split_compute(self: *Client, io: std.Io, tok: cap.Cap.Token, offset: u32) WaitSendError![2]cap.Cap.Token {
        const r = try self.wait.ask(io, .{ .tag = .split_compute, .data = .{ .split_compute = .{ .slice = tok, .offset = offset } } });
        try r.split_compute.err.asError();
        return r.split_compute.payload;
    }

    /// schedSet puts the thread named by `iden` into the timeslice named by
    /// `slice`. Both are capabilities sealed for the server.
    pub fn schedSet(self: *Client, io: std.Io, slice: cap.Cap.Token, iden: cap.Cap.Token) WaitSendError!void {
        const r = try self.wait.ask(io, .{ .tag = .sched_set, .data = .{ .sched_set = .{ .slice = slice, .iden = iden } } });
        try r.sched_set.err.asError();
    }

    /// schedGet reads the identity scheduled at `slice`. It returns the bare
    /// identity, not a capability: reading the schedule grants no authority
    /// over whoever is in it. The slice capability must carry `read`.
    pub fn schedGet(self: *Client, io: std.Io, slice: cap.Cap.Token) WaitSendError!cap.Identity {
        const r = try self.wait.ask(io, .{ .tag = .sched_get, .data = .{ .sched_get = .{ .slice = slice } } });
        try r.sched_get.err.asError();
        return r.sched_get.payload;
    }

    /// schedUnset removes the thread named by `iden` from `slice` and returns a
    /// capability naming that timeslice again. It is an error when the identity
    /// is not scheduled at `slice`.
    pub fn schedUnset(self: *Client, io: std.Io, iden: cap.Cap.Token, slice: cap.Cap.Token) WaitSendError!cap.Cap.Token {
        const r = try self.wait.ask(io, .{ .tag = .sched_unset, .data = .{ .sched_unset = .{ .iden = iden, .slice = slice } } });
        try r.sched_unset.err.asError();
        return r.sched_unset.payload;
    }

    /// getComputeByCore reads where `iden` is scheduled on `core` and returns
    /// the part of that span inside `[offset, offset + len)`, both as plaintext
    /// and as a capability naming it. The identity capability must grant
    /// `get_state`, and the span is always one the identity currently owns.
    pub fn getComputeByCore(self: *Client, io: std.Io, iden: cap.Cap.Token, core: u32, offset: u32, len: u32) WaitSendError!ComputeFound {
        const r = try self.wait.ask(io, .{ .tag = .getComputeByCore, .data = .{ .getComputeByCore = .{ .iden = iden, .core = core, .offset = offset, .len = len } } });
        try r.getComputeByCore.err.asError();
        return r.getComputeByCore.payload;
    }
};

/// Server is the trusted side of the kernel service: one server per
/// sub-service, plus the kernel's own async server.
pub const Server = struct {
    /// Handler is the backend implementing this Server.
    pub const Handler = Service;
    /// pipe_config describes the queue memory the whole kernel pipe needs.
    pub const pipe_config = server_config;

    /// pipe is the shared pipe every sub-server views at its own offset.
    pipe: dev.Pipe,
    cap: cap.Server,
    page_table: pagetable.Server,
    watch: watch.Server,
    async: AsyncServer,

    /// serveOneNB serves one pending request or control message from any
    /// sub-server without blocking, returning whether it made progress.
    pub fn serveOneNB(self: *Server) bool {
        var worked = false;
        if (self.cap.serveOneNB()) worked = true;
        if (self.page_table.serveOneNB()) worked = true;
        if (self.async.serveOneNB()) worked = true;
        if (self.watch.tryServeControlOne()) worked = true;
        if (self.watch.tryServeOne() catch false) worked = true;
        return worked;
    }

    /// initOn builds the aggregate server over `pipe` (which must be
    /// `server_lanes`-sized), wiring each sub-server to its lane group.
    pub fn initOn(secret: *[32]u8, id: cap.Identity, pipe: dev.Pipe, service: Service) Server {
        return .{
            .pipe = pipe,
            .cap = cap.Server.initOn(secret, id, pipe, cap_base, service.cap),
            .page_table = pagetable.Server.initOn(secret, id, pipe, page_table_base, service.page_table),
            .watch = watch.Server.init(.{ .pipe = pipe, .lane_offset = watch_base }, secret, id, service.watch),
            .async = AsyncServer.initOn(secret, id, pipe, async_base + WaitProtocol().ask_base, service),
        };
    }

    /// init builds the aggregate server over `queue_mem`.
    pub fn init(secret: *[32]u8, id: cap.Identity, queue_mem: []const u8, service: Service) dev.Pipe.InitError!Server {
        const pipe = try dev.Pipe.init(queue_mem, &server_lanes);
        return initOn(secret, id, pipe, service);
    }

    /// initWithAllocator is `init` with a backing allocator for the async
    /// server's pending-wait list, so a server can hold one waitFor per live
    /// environment.
    pub fn initWithAllocator(secret: *[32]u8, id: cap.Identity, queue_mem: []const u8, service: Service, alloc: std.mem.Allocator) (dev.Pipe.InitError || std.mem.Allocator.Error)!Server {
        var s = try init(secret, id, queue_mem, service);
        s.async.pending_alloc = alloc;
        return s;
    }
};

/// The shared pipe lays the services out in sequence: capability ask lanes,
/// page-table ask lanes, watch's four lanes, then the kernel's notify and ask
/// lanes. The bases are public so a guest side can build one transport per
/// protocol over the same pipe.
const cap_base = 0;
const page_table_base = cap_base + cap.client_lanes.len;
const watch_base = page_table_base + pagetable.client_lanes.len;
const async_base = watch_base + watch.client_lanes.len;

pub const cap_ask_base = cap_base;
pub const page_table_ask_base = page_table_base;
/// watch_lane_offset is where the watch service's four lanes start.
pub const watch_lane_offset = watch_base;
/// wait_pipe_base is where the kernel's own notify and ask lanes start; add
/// `wait_notify_lane`/`wait_ask_base` for their absolute indexes.
pub const wait_pipe_base = async_base;

/// client_lanes and server_lanes describe the whole kernel pipe.
pub const client_lanes = cap.client_lanes ++ pagetable.client_lanes ++ watch.client_lanes ++ WaitProtocol().client_lanes;
pub const server_lanes = cap.server_lanes ++ pagetable.server_lanes ++ watch.server_lanes ++ WaitProtocol().server_lanes;
pub const client_config = dev.Pipe.Config{ .lanes = &client_lanes };
pub const server_config = dev.Pipe.Config{ .lanes = &server_lanes };

/// pipe_size is the byte footprint the whole kernel pipe needs.
pub const pipe_size = server_config.size();

/// AsyncServer holds kernel `waitFor`s that arrived before their target halted,
/// so `halted` can answer the ones that match, and drains the one-way notify
/// lane.
pub const AsyncServer = struct {
    const P = WaitProtocol();

    /// Request and Response are this server's wire messages.
    pub const Request = wait_proto.Request;
    pub const Response = wait_proto.Response;

    pipe: dev.Pipe,
    secret: *[32]u8,
    id: cap.Identity,
    service: Service,
    /// mu serializes `pending_wait` and the reply lane: the owner serves
    /// requests on its core while another core's `exit`/`stop` calls `halted`.
    mu: std.atomic.Mutex = .unlocked,
    /// asker runs the waitFor request/reply lanes.
    asker: P.proto.Server,
    /// pending_wait holds `waitFor`s that arrived before their target halted.
    pending_wait: []PendingWait = &.{},
    pending_wait_len: usize = 0,
    /// pending_alloc, when set, lets the wait list grow past its initial
    /// capacity instead of silently dropping waiter requests.
    pending_alloc: ?std.mem.Allocator = null,

    const PendingWait = struct {
        target: cap.Identity = 0,
        req_id: u64 = 0,
        /// ready marks a stop or error whose reply could not be posted yet
        /// because the reply lane was full. `drainWaitRepliesLocked` retries
        /// these before serving new requests.
        ready: bool = false,
        stop: Stop = .{},
        wait_err: cap.WireError = .OK,
    };

    fn ensurePendingSlot(self: *AsyncServer) cap.Error!void {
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
    /// pending-wait list.
    pub fn initWithAllocator(
        secret: *[32]u8,
        id: cap.Identity,
        pipe: dev.Pipe,
        service: Service,
        alloc: std.mem.Allocator,
    ) (dev.Pipe.InitError || std.mem.Allocator.Error)!AsyncServer {
        var s = initOn(secret, id, pipe, WaitProtocol().ask_base, service);
        s.pending_alloc = alloc;
        return s;
    }

    /// deinitPending releases the grown wait list.
    pub fn deinitPending(self: *AsyncServer) void {
        if (self.pending_alloc) |alloc| {
            if (self.pending_wait.len != 0) alloc.free(self.pending_wait);
        }
        self.pending_wait = &.{};
        self.pending_wait_len = 0;
    }

    /// initOn builds the async server over the wait lanes of `pipe`.
    pub fn initOn(secret: *[32]u8, id: cap.Identity, pipe: dev.Pipe, base: usize, service: Service) AsyncServer {
        return .{ .secret = secret, .id = id, .service = service, .pipe = pipe, .asker = P.proto.Server.initOn(pipe, base) };
    }

    /// serveOne drains pending notify messages, then blocks for one waitFor
    /// request and applies it.
    pub fn serveOne(self: *AsyncServer, io: std.Io) !void {
        _ = self.drainNotify();
        return self.asker.serveOne(io, self, serveHandle);
    }

    fn tryReplyWaitLocked(self: *AsyncServer, pending: *const PendingWait) bool {
        const body: P.Response = if (pending.wait_err != .OK)
            .{ .req_id = pending.req_id, .body = .{ .waitFor = .{ .payload = .{}, .err = pending.wait_err } } }
        else
            .{ .req_id = pending.req_id, .body = .{ .waitFor = .{ .payload = pending.stop, .err = .OK } } };
        return self.pipe.lane(self.asker.base + 1).tryProduce(std.mem.asBytes(&body));
    }

    /// drainWaitRepliesLocked posts replies for stopped or destroyed targets
    /// whose reply could not fit when the event arrived.
    fn drainWaitRepliesLocked(self: *AsyncServer) bool {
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

    fn lock(self: *AsyncServer) void {
        while (!self.mu.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *AsyncServer) void {
        self.mu.unlock();
    }

    /// serveOneNB drains pending notifications and ready replies, then serves
    /// one pending request without blocking, returning whether it progressed.
    pub fn serveOneNB(self: *AsyncServer) bool {
        self.lock();
        defer self.unlock();
        const notified = self.drainNotify();
        const sent_wait = self.drainWaitRepliesLocked();
        const progress = notified != 0 or sent_wait;
        if (!self.pipe.lane(self.asker.base + 1).hasRoom(@sizeOf(P.Response))) return progress;
        var request: P.Request = undefined;
        if (self.pipe.lane(self.asker.base).tryConsume(std.mem.asBytes(&request)) == null) return progress;
        const body = serveHandle(self, request.req_id, request.body) orelse return true;
        const response = P.Response{ .req_id = request.req_id, .body = body };
        _ = self.pipe.lane(self.asker.base + 1).tryProduce(std.mem.asBytes(&response));
        return true;
    }

    /// halted records a stop for every `waitFor` held for `target` and reports
    /// whether it posted a reply.
    pub fn halted(self: *AsyncServer, target: cap.Identity, stop: Stop) bool {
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

    /// failWaiters answers every pending `waitFor` for `target` with an error.
    pub fn failWaiters(self: *AsyncServer, target: cap.Identity, err: cap.WireError) bool {
        self.lock();
        defer self.unlock();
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

    /// drainNotify applies every pending one-way notification without blocking.
    pub fn drainNotify(self: *AsyncServer) usize {
        var n: usize = 0;
        var note: Notify = undefined;
        // The notify lane sits immediately before the ask lanes, so it is at
        // `asker.base - 1` whatever offset the shared pipe placed them at.
        while (self.pipe.lane(self.asker.base - 1).tryConsume(std.mem.asBytes(&note)) != null) {
            self.service.async.notify(self.id, note.addr, note.num_waiter) catch {};
            n += 1;
        }
        return n;
    }

    /// identityCap seals a capability that names `id` with every identity
    /// permission, under this server's own identity. The server that asks
    /// `whoami` or `create` is the one that later opens it.
    fn identityCap(self: *const AsyncServer, id: cap.Identity) cap.Cap.Token {
        const c: cap.Cap = .{ .target = .{ .iden = .{
            .id = id,
            .exec = true,
            .mount = true,
            .unmount = true,
            .get_state = true,
            .set_state = true,
            .destroy = true,
            .root = true,
        } }, .tag = .iden };
        return c.encrypt(&cap.deriveKey(self.secret, self.id));
    }

    /// sealPttNode seals `info` as a ptnode capability.
    fn sealPttNode(self: *const AsyncServer, info: pagetable.NodeInfo) cap.Cap.Token {
        const c: cap.Cap = .{ .target = .{ .ptnode = .{
            .base = @intCast(info.base),
            .count = info.count,
            .level = @intCast(info.level),
            .read = true,
            .write = true,
            .execute = true,
        } }, .tag = .ptnode };
        return c.encrypt(&cap.deriveKey(self.secret, self.id));
    }

    /// handle answers one request, deferring waitFor replies that are not ready.
    fn handle(self: *AsyncServer, req_id: u64, req: WaitProtocol().ReqBody) cap.Error!?WaitProtocol().RespBody {
        switch (req.tag) {
            .whoami => return .{ .whoami = try self.service.whoami(self.id) },
            .create => {
                // The control block is the page the kernel keeps the new
                // environment in. It is sealed for this server's identity, so
                // the server opens it and speaks in hardware addresses.
                const c = req.data.create;
                const block = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), c.control_block) catch return error.CapDecryptFailed;
                if (block.tag != .mem) return error.CapDecryptFailed;
                // An all-zero root token means the kernel owns the page tables;
                // a ptnode token installs a caller-built tree.
                const root: ?cap.PttNode = if (std.mem.allEqual(u8, c.root[0..], 0)) null else blk: {
                    const r = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), c.root) catch return error.CapDecryptFailed;
                    if (r.tag != .ptnode) return error.CapDecryptFailed;
                    break :blk r.target.ptnode;
                };
                // The wire has no tag: a zero `addr` is what "inherit" looks
                // like, so the service only sees the override.
                const config: ?ECallConfig = if (c.ecall.addr == 0) null else c.ecall;
                const new_id = try self.service.create(self.id, block.target.shared.prefix, c.control_block_off, root, config);
                return .{ .create = .{ .payload = .{
                    .id = new_id,
                    .cap = self.identityCap(new_id),
                }, .err = .OK } };
            },
            .getState => {
                const m = req.data.getState;
                const iden = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                if (iden.tag != .iden) return error.CapDecryptFailed;
                if (!iden.target.iden.get_state) return error.PermissionDenied;
                const state = try self.service.getState(self.id, iden.target.iden.id);
                return .{ .getState = .{ .payload = state, .err = .OK } };
            },
            .setState => {
                const m = req.data.setState;
                const iden = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                if (iden.tag != .iden) return error.CapDecryptFailed;
                if (!iden.target.iden.set_state) return error.PermissionDenied;
                try self.service.setState(self.id, iden.target.iden.id, m.state);
                return .{ .setState = .{ .payload = {}, .err = .OK } };
            },
            .destroy => {
                const m = req.data.destroy;
                const iden = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                if (iden.tag != .iden) return error.CapDecryptFailed;
                if (!iden.target.iden.destroy) return error.PermissionDenied;
                // The kernel returns the page the environment lived in; the
                // server reseals it as a memory capability for the caller.
                const prefix = try self.service.destroy(self.id, iden.target.iden.id);
                const c: cap.Cap = .{ .target = .{ .shared = .{
                    .prefix = prefix,
                    .read = true,
                    .write = true,
                    .execute = false,
                    .refcount = true,
                } }, .tag = .mem };
                return .{ .destroy = .{ .payload = c.encrypt(&cap.deriveKey(self.secret, self.id)), .err = .OK } };
            },
            .irq_bind => {
                const m = req.data.irq_bind;
                const irq_cap = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.token) catch return error.CapDecryptFailed;
                if (irq_cap.tag != .irq) return error.CapDecryptFailed;
                try self.service.irq_bind(self.id, irq_cap.target.irq.irq, m.word);
                return .{ .irq_bind = .{ .payload = {}, .err = .OK } };
            },
            .get_root => {
                const m = req.data.get_root;
                const iden = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                if (iden.tag != .iden) return error.CapDecryptFailed;
                if (!iden.target.iden.root) return error.PermissionDenied;
                const info = try self.service.get_root(self.id, iden.target.iden.id);
                return .{ .get_root = .{ .payload = self.sealPttNode(info), .err = .OK } };
            },
            .set_root => {
                const m = req.data.set_root;
                const iden = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                if (iden.tag != .iden) return error.CapDecryptFailed;
                if (!iden.target.iden.root) return error.PermissionDenied;
                const root = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.root) catch return error.CapDecryptFailed;
                if (root.tag != .ptnode) return error.CapDecryptFailed;
                try self.service.set_root(self.id, iden.target.iden.id, root.target.ptnode);
                return .{ .set_root = .{ .payload = {}, .err = .OK } };
            },
            .current_compute => {
                const slice = try self.service.currentSlice(self.id);
                return .{ .current_compute = .{ .payload = slice.slice.len, .err = .OK } };
            },
            .split_compute => {
                const m = req.data.split_compute;
                const parent = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.slice) catch return error.CapDecryptFailed;
                if (parent.tag != .time) return error.CapDecryptFailed;
                if (!parent.target.time.write) return error.PermissionDenied;
                const cs = parent.target.time.slice;
                if (m.offset == 0 or m.offset >= cs.slice.len) return error.BadSlice;
                const first: cap.ComputeSlice = .{ .core = cs.core, .slice = .{ .phase = cs.slice.phase, .len = m.offset } };
                const second: cap.ComputeSlice = .{ .core = cs.core, .slice = .{ .phase = cs.slice.phase +% m.offset, .len = cs.slice.len - m.offset } };
                const cap_a: cap.Cap = .{ .target = .{ .time = .{ .slice = first, .read = parent.target.time.read, .write = parent.target.time.write } }, .tag = .time };
                const cap_b: cap.Cap = .{ .target = .{ .time = .{ .slice = second, .read = parent.target.time.read, .write = parent.target.time.write } }, .tag = .time };
                return .{ .split_compute = .{ .payload = .{
                    cap_a.encrypt(&cap.deriveKey(self.secret, self.id)),
                    cap_b.encrypt(&cap.deriveKey(self.secret, self.id)),
                }, .err = .OK } };
            },
            .sched_set => {
                const m = req.data.sched_set;
                const slice = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.slice) catch return error.CapDecryptFailed;
                if (slice.tag != .time) return error.CapDecryptFailed;
                if (!slice.target.time.write) return error.PermissionDenied;
                const iden = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                if (iden.tag != .iden) return error.CapDecryptFailed;
                try self.service.schedSet(self.id, iden.target.iden.id, slice.target.time.slice);
                return .{ .sched_set = .{ .payload = {}, .err = .OK } };
            },
            .sched_get => {
                const m = req.data.sched_get;
                const slice = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.slice) catch return error.CapDecryptFailed;
                if (slice.tag != .time) return error.CapDecryptFailed;
                if (!slice.target.time.read) return error.PermissionDenied;
                const scheduled = try self.service.schedGet(self.id, slice.target.time.slice);
                const id = scheduled orelse return error.NotScheduled;
                return .{ .sched_get = .{ .payload = id, .err = .OK } };
            },
            .sched_unset => {
                const m = req.data.sched_unset;
                const slice = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.slice) catch return error.CapDecryptFailed;
                if (slice.tag != .time) return error.CapDecryptFailed;
                if (!slice.target.time.write) return error.PermissionDenied;
                const iden = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                if (iden.tag != .iden) return error.CapDecryptFailed;
                try self.service.schedUnset(self.id, iden.target.iden.id, slice.target.time.slice);
                const c: cap.Cap = .{ .target = .{ .time = .{ .slice = slice.target.time.slice, .read = true, .write = true } }, .tag = .time };
                return .{ .sched_unset = .{ .payload = c.encrypt(&cap.deriveKey(self.secret, self.id)), .err = .OK } };
            },
            .getComputeByCore => {
                const m = req.data.getComputeByCore;
                const iden = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                if (iden.tag != .iden) return error.CapDecryptFailed;
                if (!iden.target.iden.get_state) return error.PermissionDenied;
                const slice = try self.service.getComputeByCore(self.id, iden.target.iden.id, m.core, m.offset, m.len);
                const c: cap.Cap = .{ .target = .{ .time = .{ .slice = slice, .read = true, .write = true } }, .tag = .time };
                const found: ComputeFound = .{ .core = slice.core, .slice = slice.slice, .cap = c.encrypt(&cap.deriveKey(self.secret, self.id)) };
                return .{ .getComputeByCore = .{ .payload = found, .err = .OK } };
            },
            .waitFor => {
                const m = req.data.waitFor;
                const iden = cap.Cap.decrypt(&cap.deriveKey(self.secret, self.id), m.iden) catch return error.CapDecryptFailed;
                if (iden.tag != .iden) return error.CapDecryptFailed;
                if (try self.service.async.waitFor(self.id, iden.target.iden.id)) |stop| {
                    return .{ .waitFor = .{ .payload = stop, .err = .OK } };
                }
                try self.ensurePendingSlot();
                self.pending_wait[self.pending_wait_len] = .{ .target = iden.target.iden.id, .req_id = req_id };
                self.pending_wait_len += 1;
                return null;
            },
            else => return error.CapDecryptFailed,
        }
    }

    fn errorBody(tag: Tag, err: cap.Error) WaitProtocol().RespBody {
        const wire_err: cap.WireError = cap.WireError.init(err);
        return switch (tag) {
            .whoami => .{ .whoami = .{ .id = 0, .cap = @splat(0) } },
            .create => .{ .create = .{ .payload = .{ .id = 0, .cap = @splat(0) }, .err = wire_err } },
            .destroy => .{ .destroy = .{ .payload = @splat(0), .err = wire_err } },
            .setState => .{ .setState = .{ .payload = {}, .err = wire_err } },
            .getState => .{ .getState = .{ .payload = std.mem.zeroes(mach.Thread), .err = wire_err } },
            .irq_bind => .{ .irq_bind = .{ .payload = {}, .err = wire_err } },
            .get_root => .{ .get_root = .{ .payload = @splat(0), .err = wire_err } },
            .set_root => .{ .set_root = .{ .payload = {}, .err = wire_err } },
            .current_compute => .{ .current_compute = .{ .payload = 0, .err = wire_err } },
            .split_compute => .{ .split_compute = .{ .payload = std.mem.zeroes([2]cap.Cap.Token), .err = wire_err } },
            .sched_set => .{ .sched_set = .{ .payload = {}, .err = wire_err } },
            .sched_get => .{ .sched_get = .{ .payload = 0, .err = wire_err } },
            .sched_unset => .{ .sched_unset = .{ .payload = @splat(0), .err = wire_err } },
            .getComputeByCore => .{ .getComputeByCore = .{ .payload = .{ .cap = @splat(0) }, .err = wire_err } },
            else => .{ .waitFor = .{ .payload = .{}, .err = wire_err } },
        };
    }

    fn serveHandle(ctx: *anyopaque, req_id: u64, req: WaitProtocol().ReqBody) ?WaitProtocol().RespBody {
        const self: *AsyncServer = @ptrCast(@alignCast(ctx));
        return self.handle(req_id, req) catch |err| errorBody(req.tag, err);
    }
};
