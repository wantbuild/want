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

/// Resolve maps an address in the launcher's own address space to the address
/// the `KernelAPI` names memory with.
pub const Resolve = *const fn (ctx: ?*anyopaque, addr: u64) u64;

/// identityResolve leaves an address unchanged: the launcher and the target
/// share an address space, so a pointer is already the hardware address.
pub fn identityResolve(_: ?*anyopaque, addr: u64) u64 {
    return addr;
}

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
        create: *const fn (userdata: ?*anyopaque, parent: ID, control_block: u64, root: ?cap.Cap.Token, config: ?cap.ECallConfig) anyerror!ID,
        /// ptnodeCreate reinterprets `pages` at `mem` as page-table nodes at `level`.
        ptnodeCreate: *const fn (userdata: ?*anyopaque, caller: ID, mem: u64, pages: u16, level: u8) anyerror!cap.Cap.Token,
        /// mintLocal returns a capability to the frames (or devices) backing
        /// `addr` in the caller's own address space. It is how the launcher
        /// turns a resource it can name into one it can pass on.
        mintLocal: *const fn (userdata: ?*anyopaque, addr: u64) anyerror!cap.Cap.Token,
        /// pass re-seals `token` (held by the launcher) for `id`, so the child
        /// can hold it too.
        pass: *const fn (userdata: ?*anyopaque, token: cap.Cap.Token, id: ID) anyerror!cap.Cap.Token,
        /// ptnodeGet reads the capability at `slot` in `node`, or NotMounted.
        ptnodeGet: *const fn (userdata: ?*anyopaque, node: cap.Cap.Token, index: u16, slot: u16) anyerror!cap.Cap.Token,
        /// ptnodePutIndex links `child` into `node`'s `slot`.
        ptnodePutIndex: *const fn (userdata: ?*anyopaque, node: cap.Cap.Token, index: u16, slot: u16, child: cap.Cap.Token, child_index: u16) anyerror!void,
        /// ptnodePutEntry installs `frame` as a leaf at `node`'s `slot`.
        ptnodePutEntry: *const fn (userdata: ?*anyopaque, node: cap.Cap.Token, index: u16, slot: u16, frame: cap.Cap.Token, frame_off: u32, prot: cap.Prot) anyerror!void,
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

    pub fn create(self: API, parent: ID, control_block: u64, root: ?cap.Cap.Token, config: ?cap.ECallConfig) anyerror!ID {
        return self.vtable.create(self.userdata, parent, control_block, root, config);
    }

    pub fn ptnodeCreate(self: API, caller: ID, mem: u64, pages: u16, level: u8) anyerror!cap.Cap.Token {
        return self.vtable.ptnodeCreate(self.userdata, caller, mem, pages, level);
    }

    pub fn pass(self: API, token: cap.Cap.Token, id: ID) anyerror!cap.Cap.Token {
        return self.vtable.pass(self.userdata, token, id);
    }

    pub fn ptnodeGet(self: API, node: cap.Cap.Token, index: u16, slot: u16) anyerror!cap.Cap.Token {
        return self.vtable.ptnodeGet(self.userdata, node, index, slot);
    }

    pub fn ptnodePutIndex(self: API, node: cap.Cap.Token, index: u16, slot: u16, child: cap.Cap.Token, child_index: u16) anyerror!void {
        return self.vtable.ptnodePutIndex(self.userdata, node, index, slot, child, child_index);
    }

    pub fn ptnodePutEntry(self: API, node: cap.Cap.Token, index: u16, slot: u16, frame: cap.Cap.Token, frame_off: u32, prot: cap.Prot) anyerror!void {
        return self.vtable.ptnodePutEntry(self.userdata, node, index, slot, frame, frame_off, prot);
    }

    pub fn mintLocal(self: API, addr: u64) anyerror!cap.Cap.Token {
        return self.vtable.mintLocal(self.userdata, addr);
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

/// Client implements the launcher's `API` over the capability service, for a
/// userspace parent that launches a child. The launcher's own arena is in the
/// caller's address space, so `Config.resolve` must be identity and
/// `phys_offset` semantics do not apply. It names resources by capability: a
/// local address becomes a capability with `mintLocal`, and capabilities are
/// mapped into the child's page table with the ptnode primitives.
pub const Client = struct {
    client: *svc.cap.Client,
    io: std.Io,
    me: cap.IdentityCap,
    /// child is the identity the launcher created, once `create` runs.
    child: ?cap.IdentityCap = null,
    /// table is the child's page table, built in `create` from the root and
    /// pools `ptnodeCreate` handed out.
    table: ?cap.PageTable = null,
    /// pools[level] records the node run `ptnodeCreate` returned at `level`.
    pools: [4]?Pool = @splat(null),

    const Pool = struct { tok: cap.Cap.Token, count: u16 };
    const Error = error{ UnknownIdentity, Unsupported };

    const vtable: API.VTable = .{
        .create = create,
        .ptnodeCreate = ptnodeCreate,
        .mintLocal = mintLocal,
        .pass = pass,
        .ptnodeGet = ptnodeGet,
        .ptnodePutIndex = ptnodePutIndex,
        .ptnodePutEntry = ptnodePutEntry,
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
    pub fn init(client: *svc.cap.Client, io: std.Io, me: cap.IdentityCap) Client {
        return .{ .client = client, .io = io, .me = me };
    }

    /// fromClient asks the service who the caller is, then wraps it.
    pub fn fromClient(client: *svc.cap.Client, io: std.Io) !Client {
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

    fn childOf(self: *Client) !cap.IdentityCap {
        return self.child orelse error.UnknownIdentity;
    }

    fn ownTable(self: *Client) !cap.PageTable {
        return cap.PageTable.init(self.client, self.io, try self.client.getRoot(self.io, self.me.cap), 4);
    }

    /// frameTokenFor returns a frame capability for `pages` contiguous pages
    /// at `addr` in this launcher's own space. It prefers walking the
    /// launcher's own page table with `ptnodeGet` and falls back to the
    /// deprecated `mint_space` only when the range is not a single matching
    /// entry (for example a multi-page run mapped as leaves).
    fn frameTokenFor(self: *Client, addr: u64, pages: u16) !cap.Cap.Token {
        if (self.ownFrameToken(addr, pages) catch null) |tok| return tok;
        return self.client.mint_space(self.io, addr, @as(u64, pages) * mach.Space.PAGE_BYTES);
    }

    fn ownFrameToken(self: *Client, addr: u64, pages: u16) !?cap.Cap.Token {
        const root = try self.client.getRoot(self.io, self.me.cap);
        const frame = try cap.frameAt(self.client, self.io, root, addr, 4);
        if (frame.frame_off != 0 or frame.pages != pages) return null;
        return frame.token;
    }

    fn create(ctx: ?*anyopaque, _: ID, control_block: u64, root_tok: ?cap.Cap.Token, config: ?cap.ECallConfig) anyerror!ID {
        const self = selfOf(ctx);
        const block = try self.frameTokenFor(control_block, 1);
        // The kernel owns the control block after create, so drop our mapping.
        var own = try self.ownTable();
        own.unmapLeavesRange(control_block, mach.Space.PAGE_BYTES) catch {};
        const child = try self.client.create(self.io, block, root_tok orelse return error.UnknownIdentity, config);
        self.child = child;
        var t = cap.PageTable.init(self.client, self.io, root_tok.?, 4);
        for (self.pools, 0..) |pool, lvl| {
            if (pool) |pool_| t.setPool(@intCast(lvl), pool_.tok, pool_.count);
        }
        self.table = t;
        return child.id;
    }

    fn ptnodeCreate(ctx: ?*anyopaque, _: ID, mem: u64, pages: u16, level: u8) anyerror!cap.Cap.Token {
        const self = selfOf(ctx);
        const bytes = @as(u64, pages) * mach.Space.PAGE_BYTES;
        const mem_cap = try self.frameTokenFor(mem, pages);
        var own = try self.ownTable();
        own.unmapLeavesRange(mem, bytes) catch {};
        const tok = try self.client.ptnodeCreate(self.io, mem_cap, pages, level);
        if (level < self.pools.len) self.pools[level] = .{ .tok = tok, .count = pages };
        return tok;
    }

    fn ptnodeGet(ctx: ?*anyopaque, node: cap.Cap.Token, index: u16, slot: u16) anyerror!cap.Cap.Token {
        const self = selfOf(ctx);
        return (try self.client.ptnodeGet(self.io, node, index, slot)).token;
    }

    fn ptnodePutIndex(ctx: ?*anyopaque, node: cap.Cap.Token, index: u16, slot: u16, child: cap.Cap.Token, child_index: u16) anyerror!void {
        const self = selfOf(ctx);
        try self.client.ptnodePutIndex(self.io, node, index, slot, child, child_index);
    }

    fn ptnodePutEntry(ctx: ?*anyopaque, node: cap.Cap.Token, index: u16, slot: u16, frame: cap.Cap.Token, frame_off: u32, prot: cap.Prot) anyerror!void {
        const self = selfOf(ctx);
        try self.client.ptnodePutEntry(self.io, node, index, slot, frame, frame_off, prot);
    }

    fn mintLocal(ctx: ?*anyopaque, addr: u64) anyerror!cap.Cap.Token {
        const self = selfOf(ctx);
        return self.frameTokenFor(addr, 1);
    }

    fn pass(ctx: ?*anyopaque, token: cap.Cap.Token, id: ID) anyerror!cap.Cap.Token {
        const self = selfOf(ctx);
        return self.client.transfer(self.io, token, id);
    }

    fn mount(ctx: ?*anyopaque, id: ID, at: u64, hw: u64, bytes: u64) anyerror!void {
        const self = selfOf(ctx);
        const child = try self.childOf();
        if (id != child.id) return error.UnknownIdentity;
        const frame = try self.client.mint_space(self.io, hw, bytes);
        const t = self.table orelse return error.Unsupported;
        var t_mut = t;
        try t_mut.mapLeaves(at, frame, 0, bytes / mach.Space.PAGE_BYTES, .{ .read = true, .write = true, .execute = true });
        self.table = t_mut;
    }

    fn attachCapServer(_: ?*anyopaque, _: ID, _: u64) anyerror!void {}

    fn getState(ctx: ?*anyopaque, id: ID) anyerror!mach.Thread {
        const self = selfOf(ctx);
        const child = try self.childOf();
        if (id != child.id) return error.UnknownIdentity;
        return self.client.getState(self.io, child.cap);
    }

    fn setState(ctx: ?*anyopaque, id: ID, state: mach.Thread) anyerror!void {
        const self = selfOf(ctx);
        const child = try self.childOf();
        if (id != child.id) return error.UnknownIdentity;
        try self.client.setState(self.io, child.cap, state);
    }

    fn schedSet(ctx: ?*anyopaque, _: cap.ComputeSlice, id: ID) anyerror!void {
        const self = selfOf(ctx);
        const child = try self.childOf();
        if (id != child.id) return error.UnknownIdentity;
        const compute = try self.client.mint_compute(self.io);
        try self.client.schedSet(self.io, compute, child.cap);
    }

    fn run(ctx: ?*anyopaque, id: ID) anyerror!void {
        const self = selfOf(ctx);
        const child = try self.childOf();
        if (id != child.id) return error.UnknownIdentity;
        _ = try self.client.waitFor(self.io, child.cap);
    }

    fn mint(ctx: ?*anyopaque, c: cap.Cap, _: ID) anyerror!cap.Cap.Token {
        const self = selfOf(ctx);
        return switch (c.tag) {
            .mem => {
                const mem_prefix = c.target.shared.prefix;
                const pages = mem_prefix.bytes() / mach.Space.PAGE_BYTES;
                if (pages == 0 or pages > std.math.maxInt(u16)) return error.Unsupported;
                return self.frameTokenFor(mem_prefix.start, @intCast(pages));
            },
            .time => self.client.mint_compute(self.io),
            else => error.Unsupported,
        };
    }

    fn random(_: ?*anyopaque, _: []u8) anyerror!void {
        return error.Unsupported;
    }
};
