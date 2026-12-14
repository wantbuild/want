//! kernel is the launcher's view of an environment manager: the erased
//! `KernelAPI` table the launcher drives, and `KernelClient`, an
//! implementation of it over the capability service for a userspace parent.
//! The machine-mode kernel's implementation lives in `boot/launch.zig`.

const std = @import("std");
const mach = @import("dnu/mach");
const svc = @import("dnu/svc");
const cap = svc.cap;

/// ID identifies an environment.
pub const ID = cap.Identity;

/// API is the launcher's view of an environment manager: an erased
/// `userdata` pointer and the table of operations that act on it.
pub const API = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// create makes a new environment under `parent`. `control_block` is
        /// the address of the page set aside for its state: a hardware address
        /// for the machine kernel, a virtual address for a userspace caller.
        /// The implementation owns reserving or minting that page.
        create: *const fn (userdata: ?*anyopaque, parent: ID, control_block: u64, config: ?cap.ECallConfig) anyerror!ID,
        /// mount maps `bytes` starting at `hw` at `at` in `id`'s space.
        mount: *const fn (userdata: ?*anyopaque, id: ID, at: u64, hw: u64, bytes: u64) anyerror!void,
        /// attachCapServer gives `id` its capability service at `addr`.
        attachCapServer: *const fn (userdata: ?*anyopaque, id: ID, addr: u64) anyerror!void,
        /// getState reads `id`'s hart state.
        getState: *const fn (userdata: ?*anyopaque, id: ID) anyerror!mach.Thread,
        /// setState installs `id`'s hart state.
        setState: *const fn (userdata: ?*anyopaque, id: ID, state: mach.Thread) anyerror!void,
        /// schedSet puts `id` in `slice`.
        schedSet: *const fn (userdata: ?*anyopaque, slice: cap.ComputeSlice, id: ID) anyerror!void,
        /// run hands control to the implementation until `id` finishes. The
        /// kernel runs its scheduler; a userspace parent waits for the child.
        run: *const fn (userdata: ?*anyopaque, id: ID) anyerror!void,
        /// mint seals `c` for `id`.
        mint: *const fn (userdata: ?*anyopaque, c: cap.Cap, id: ID) anyerror!cap.Cap.Token,
        /// random fills `buf` from the implementation's entropy source.
        random: *const fn (userdata: ?*anyopaque, buf: []u8) anyerror!void,
    };

    pub fn create(self: API, parent: ID, control_block: u64, config: ?cap.ECallConfig) anyerror!ID {
        return self.vtable.create(self.userdata, parent, control_block, config);
    }

    pub fn mount(self: API, id: ID, at: u64, hw: u64, bytes: u64) anyerror!void {
        return self.vtable.mount(self.userdata, id, at, hw, bytes);
    }

    pub fn attachCapServer(self: API, id: ID, addr: u64) anyerror!void {
        return self.vtable.attachCapServer(self.userdata, id, addr);
    }

    pub fn getState(self: API, id: ID) anyerror!mach.Thread {
        return self.vtable.getState(self.userdata, id);
    }

    pub fn setState(self: API, id: ID, state: mach.Thread) anyerror!void {
        return self.vtable.setState(self.userdata, id, state);
    }

    pub fn schedSet(self: API, slice: cap.ComputeSlice, id: ID) anyerror!void {
        return self.vtable.schedSet(self.userdata, slice, id);
    }

    pub fn run(self: API, id: ID) anyerror!void {
        return self.vtable.run(self.userdata, id);
    }

    pub fn mint(self: API, c: cap.Cap, id: ID) anyerror!cap.Cap.Token {
        return self.vtable.mint(self.userdata, c, id);
    }

    pub fn random(self: API, buf: []u8) anyerror!void {
        return self.vtable.random(self.userdata, buf);
    }
};

/// prefix names the span `[start, start + bytes)`. `log_size` is rounded up to
/// a power of two, so `mount` may map a few trailing pages of the region.
pub fn prefix(start: u64, bytes: u64) cap.MemPrefix {
    const log_size: u6 = @intCast(std.math.log2_int_ceil(u64, bytes));
    return .{ .start = @intCast(start), .log_size = log_size };
}

/// Client is a `KernelAPI` over the capability service. The launcher's
/// arena is in the caller's own address space, so the control block and
/// mapping addresses are virtual: a caller must leave `Config.phys_offset`
/// zero. `root` is the child the launcher creates; subsequent operations name
/// it with the capability `create` returned.
pub const Client = struct {
    client: *svc.CapClient,
    io: std.Io,
    me: cap.IdentityCap,
    root: ?cap.IdentityCap = null,

    const Error = error{ UnknownIdentity, Unsupported };

    const vtable: API.VTable = .{
        .create = create,
        .mount = mount,
        .attachCapServer = attachCapServer,
        .getState = getState,
        .setState = setState,
        .schedSet = schedSet,
        .run = run,
        .mint = mint,
        .random = random,
    };

    /// init wraps a capability client and the identity it was issued.
    pub fn init(client: *svc.CapClient, io: std.Io, me: cap.IdentityCap) Client {
        return .{ .client = client, .io = io, .me = me };
    }

    /// fromClient asks the service who the caller is, then wraps it.
    pub fn fromClient(client: *svc.CapClient, io: std.Io) !Client {
        return init(client, io, try client.whoami(io));
    }

    /// kernelAPI erases this adapter for `launch`.
    pub fn kernelAPI(self: *Client) API {
        return .{ .userdata = self, .vtable = &vtable };
    }

    /// api is an alias for `kernelAPI`.
    pub fn api(self: *Client) API {
        return self.kernelAPI();
    }

    fn selfOf(ctx: ?*anyopaque) *Client {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn rootOf(self: *Client) !cap.IdentityCap {
        return self.root orelse error.UnknownIdentity;
    }

    fn create(ctx: ?*anyopaque, _: ID, control_block: u64, config: ?cap.ECallConfig) anyerror!ID {
        const self = selfOf(ctx);
        const block = try self.client.mint_space(self.io, control_block, mach.Space.PAGE_BYTES);
        // The kernel owns the control block after create, so the caller must
        // not keep it mapped in its own space.
        const block_prefix: cap.MemPrefix = .{ .start = @intCast(control_block), .log_size = 12 };
        self.client.unmount(self.io, self.me.cap, block_prefix) catch {};
        const child = try self.client.create(self.io, block, config);
        self.root = child;
        return child.id;
    }

    fn mount(ctx: ?*anyopaque, id: ID, at: u64, hw: u64, bytes: u64) anyerror!void {
        const self = selfOf(ctx);
        const root = try self.rootOf();
        if (id != root.id) return error.UnknownIdentity;
        const contents = try self.client.mint_space(self.io, hw, bytes);
        const dst = prefix(at, bytes);
        _ = try self.client.mount(self.io, root.cap, dst, contents, bytes);
    }

    fn attachCapServer(ctx: ?*anyopaque, _: ID, _: u64) anyerror!void {
        // The capability server attaches the child's service at create time.
        _ = ctx;
    }

    fn getState(ctx: ?*anyopaque, id: ID) anyerror!mach.Thread {
        const self = selfOf(ctx);
        const root = try self.rootOf();
        if (id != root.id) return error.UnknownIdentity;
        return self.client.getState(self.io, root.cap);
    }

    fn setState(ctx: ?*anyopaque, id: ID, state: mach.Thread) anyerror!void {
        const self = selfOf(ctx);
        const root = try self.rootOf();
        if (id != root.id) return error.UnknownIdentity;
        try self.client.setState(self.io, root.cap, state);
    }

    fn schedSet(ctx: ?*anyopaque, slice: cap.ComputeSlice, id: ID) anyerror!void {
        const self = selfOf(ctx);
        const root = try self.rootOf();
        if (id != root.id) return error.UnknownIdentity;
        _ = slice;
        const compute = try self.client.mint_compute(self.io);
        try self.client.schedSet(self.io, compute, root.cap);
    }

    fn run(ctx: ?*anyopaque, id: ID) anyerror!void {
        const self = selfOf(ctx);
        const root = try self.rootOf();
        if (id != root.id) return error.UnknownIdentity;
        _ = try self.client.waitFor(self.io, root.cap);
    }

    fn mint(ctx: ?*anyopaque, c: cap.Cap, _: ID) anyerror!cap.Cap.Token {
        const self = selfOf(ctx);
        return switch (c.tag) {
            .mem => try self.client.mint_space(self.io, c.target.shared.prefix.start, c.target.shared.prefix.bytes()),
            .time => try self.client.mint_compute(self.io),
            else => error.Unsupported,
        };
    }

    fn random(ctx: ?*anyopaque, _: []u8) anyerror!void {
        _ = ctx;
        return error.Unsupported;
    }
};
