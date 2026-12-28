//! Launcher is the userspace adapter: it presents a `*svc.kernel.Client` as the
//! `svc.kernel.Service` and `launch.Config` callbacks the generic launcher
//! needs, so `user.spawn` launches a child the same way the boot does.
//!
//! A userspace launcher cannot see capability plaintext, so this adapter keeps
//! a small shadow of the child's page table: `ptnode_create` records the token
//! the page-table service gave back against the address the launcher named, and
//! `ptnode_get` answers from that shadow. Everything the launcher does is
//! expressed through the service and the `encrypt`/`decrypt` callbacks.

const std = @import("std");
const mach = @import("dnu/mach");
const svc = @import("dnu/svc");
const launcher = @import("dnu/launch");
const cap = svc.cap;
const pagetable = svc.pagetable;
const kernel = svc.kernel;
const devio = svc.devio;

/// ID identifies an environment.
pub const ID = cap.Identity;

/// prefix names the span `[start, start + bytes)`.
pub fn prefix(start: u64, bytes: u64) cap.MemPrefix {
    const log_size: u6 = @intCast(std.math.log2_int_ceil(u64, bytes));
    return .{ .start = @intCast(start), .log_size = log_size };
}

/// max_nodes and max_entries bound the adapter's shadow page table. The
/// launcher builds one child whose bootstrap pools are a handful of nodes and
/// whose mounts touch a few hundred entries, so fixed buffers are enough.
const max_nodes = 64;
const max_entries = 512;
const max_idens = 16;

/// Client is the userspace launcher: a kernel client plus the shadow page
/// table and identity map it needs to speak the plaintext service API.
pub const Client = struct {
    client: *kernel.Client,
    io: std.Io,
    me: kernel.IdentityCap,
    own_root: cap.Cap.Token,
    /// last_child is the identity most recently created through this launcher,
    /// including the capability token naming it.
    last_child: ?kernel.IdentityCap = null,

    nodes: [max_nodes]NodeReg = @splat(.{}),
    node_count: usize = 0,
    entries: [max_entries]Entry = @splat(.{}),
    entry_count: usize = 0,
    idens: [max_idens]IdenReg = @splat(.{}),
    iden_count: usize = 0,

    const NodeReg = struct { base: u64 = 0, count: u16 = 0, level: u8 = 0, tok: cap.Cap.Token = @splat(0), used: bool = false };
    const Entry = struct { base: u64 = 0, index: u16 = 0, slot: u16 = 0, info: pagetable.EntryInfo = .{}, used: bool = false };
    const IdenReg = struct { id: ID = 0, tok: cap.Cap.Token = @splat(0), used: bool = false };

    /// init asks the kernel who the launcher is and caches its own page-table
    /// root, so a mint from the launcher's own space neither allocates nor
    /// blocks on the parent's behalf.
    pub fn fromClient(client: *kernel.Client, io: std.Io) !Client {
        const me = try client.whoami(io);
        const root = try client.getRoot(io, me.cap);
        return .{ .client = client, .io = io, .me = me, .own_root = root };
    }

    /// service erases the adapter as the aggregate kernel service the launcher
    /// drives.
    pub fn service(self: *Client) svc.kernel.Service {
        return .{
            .cap = svc.cap.Service.init(self, &cap_vtable),
            .page_table = pagetable.Service.init(self, &pt_vtable),
            .watch = svc.watch.Handler.init(self, &watch_vtable),
            .devio = devio.Service.init(self, &devio_vtable),
            .async = kernel.AsyncService.init(self, &async_vtable),
            .ctx = self,
            .vtable = &kernel_vtable,
        };
    }

    /// launchConfig copies `base` and installs the sealing and run callbacks
    /// `launch.Config` asks for.
    pub fn launchConfig(self: *Client, base: launcher.Config) launcher.Config {
        var cfg = base;
        // A userspace launcher cannot promise its arena is zeroed; boot RAM is
        // the only caller that can, and it calls the generic launcher directly.
        cfg.arena_zeroed = false;
        cfg.encrypt = seal;
        cfg.encrypt_ctx = self;
        cfg.decrypt = open;
        cfg.decrypt_ctx = self;
        cfg.run = run;
        cfg.run_ctx = self;
        cfg.random = random;
        cfg.random_ctx = self;
        cfg.attach_cap_server = attach;
        cfg.attach_cap_server_ctx = self;
        return cfg;
    }

    fn selfOf(ctx: ?*anyopaque) *Client {
        return @ptrCast(@alignCast(ctx.?));
    }

    /// mintRun names the pages covering `[addr, addr + bytes)` in the
    /// launcher's own space, through its own page table.
    fn mintRun(self: *Client, addr: u64, bytes: u64) !pagetable.PageTable.Run {
        var table = pagetable.PageTable.init(&self.client.page_table, self.io, self.own_root, 4);
        return table.mintRun(addr, bytes);
    }

    fn regNode(self: *Client, base: u64, count: u16, level: u8, tok: cap.Cap.Token) void {
        for (&self.nodes) |*n| {
            if (!n.used) {
                n.* = .{ .base = base, .count = count, .level = level, .tok = tok, .used = true };
                return;
            }
        }
    }

    fn nodeTok(self: *Client, node: cap.PttNode) ?cap.Cap.Token {
        for (self.nodes) |n| {
            if (n.used and n.base == node.base and n.count == node.count and n.level == node.level) return n.tok;
        }
        return null;
    }

    fn regEntry(self: *Client, base: u64, index: u16, slot: u16, info: pagetable.EntryInfo) void {
        for (&self.entries) |*e| {
            if (e.used and e.base == base and e.index == index and e.slot == slot) {
                e.info = info;
                return;
            }
        }
        for (&self.entries) |*e| {
            if (!e.used) {
                e.* = .{ .base = base, .index = index, .slot = slot, .info = info, .used = true };
                return;
            }
        }
    }

    // -- sealing callbacks -------------------------------------------------

    fn seal(ctx: ?*anyopaque, c: cap.Cap, id: ID) anyerror!cap.Cap.Token {
        const self = selfOf(ctx);
        switch (c.tag) {
            .mem => {
                const minted = try self.mintRun(c.target.frames.prefix.start, c.target.frames.prefix.bytes());
                return self.client.cap.transfer(self.io, minted.tok, id);
            },
            // The launcher only ever passes a ptnode it already created, so
            // the adapter holds the token: reseal it with `transfer`.
            .ptnode => {
                const tok = self.nodeTok(c.target.ptnode) orelse return error.NotAvailable;
                return self.client.cap.transfer(self.io, tok, id);
            },
            // A compute capability the launcher hands down must be one it owns
            // itself, so it is read back from the launcher's own schedule.
            .time => {
                const slice = c.target.time.slice;
                const found = self.client.getComputeByCore(self.io, self.me.cap, slice.core, slice.slice.phase, slice.slice.len) catch return error.NotAvailable;
                return self.client.cap.transfer(self.io, found.cap, id);
            },
            else => return error.NotAvailable,
        }
    }

    fn open(ctx: ?*anyopaque, tok: cap.Cap.Token) anyerror!cap.Cap {
        _ = ctx;
        _ = tok;
        // The kernel does not expose a decrypt, so a userspace launcher cannot
        // open a token it holds. The launcher never asks it to.
        return error.NotAvailable;
    }

    fn run(ctx: ?*anyopaque, id: ID) anyerror!void {
        const self = selfOf(ctx);
        const tok = self.idenTok(id) orelse return error.NotAvailable;
        _ = self.client.waitFor(self.io, tok) catch return error.NotAvailable;
    }

    fn random(_: ?*anyopaque, buf: []u8) anyerror!void {
        @memset(buf, 0);
    }

    fn attach(_: ?*anyopaque, id: ID, addr: u64) anyerror!void {
        _ = id;
        _ = addr;
    }

    fn idenTok(self: *Client, id: ID) ?cap.Cap.Token {
        for (self.idens) |r| if (r.used and r.id == id) return r.tok;
        return null;
    }

    fn regIden(self: *Client, id: ID, tok: cap.Cap.Token) void {
        for (&self.idens) |*r| {
            if (!r.used) {
                r.* = .{ .id = id, .tok = tok, .used = true };
                return;
            }
        }
    }

    // -- kernel service ----------------------------------------------------

    const cap_vtable: svc.cap.Service.VTable = .{};

    const kernel_vtable: svc.kernel.Service.VTable = .{
        .whoami = whoami,
        .create = create,
        .destroy = notAvailDestroy,
        .setState = setState,
        .getState = getState,
        .get_root = notAvailNode,
        .set_root = notAvailSetRoot,
        .currentSlice = notAvailSlice,
        .schedSet = schedSet,
        .schedGet = notAvailIden,
        .schedUnset = notAvailSchedUnset,
        .getComputeByCore = getComputeByCore,
    };

    fn whoami(ctx: ?*anyopaque, caller_id: ID) cap.Error!kernel.IdentityCap {
        _ = caller_id;
        return selfOf(ctx).me;
    }

    fn unmapOwn(self: *Client, addr: u64, bytes: u64) void {
        var table = pagetable.PageTable.init(&self.client.page_table, self.io, self.own_root, 4);
        table.unmapLeavesRange(addr, bytes) catch {};
    }

    fn create(ctx: ?*anyopaque, parent: ID, control_block: cap.MemPrefix, control_block_off: u32, root: ?cap.PttNode, econfig: ?kernel.ECallConfig) cap.Error!ID {
        const self = selfOf(ctx);
        const page_bytes: u64 = 4096;
        const at = @as(u64, control_block.start) + @as(u64, control_block_off) * page_bytes;
        const bytes = control_block.bytes();
        const block = self.mintRun(at, bytes) catch return error.NotMapped;
        // The kernel takes the control block away from the launcher, so drop
        // the launcher's own mapping first.
        self.unmapOwn(at, bytes);
        const root_tok = if (root) |r| (self.nodeTok(r) orelse return error.NotMapped) else @as(cap.Cap.Token, @splat(0));
        const made = self.client.create(self.io, block.tok, block.off, root_tok, econfig) catch return error.NotMapped;
        self.regIden(made.id, made.cap);
        self.last_child = made;
        _ = parent;
        return made.id;
    }

    fn setState(ctx: ?*anyopaque, caller_id: ID, target: ID, state: mach.Thread) cap.Error!void {
        _ = caller_id;
        const self = selfOf(ctx);
        const tok = self.idenTok(target) orelse return error.NotMapped;
        self.client.setState(self.io, tok, state) catch return error.NotMapped;
    }

    fn getState(ctx: ?*anyopaque, caller_id: ID, target: ID) cap.Error!mach.Thread {
        _ = caller_id;
        const self = selfOf(ctx);
        const tok = self.idenTok(target) orelse return error.NotMapped;
        return self.client.getState(self.io, tok) catch return error.NotMapped;
    }

    fn schedSet(ctx: ?*anyopaque, caller_id: ID, target: ID, slice: cap.ComputeSlice) cap.Error!void {
        _ = caller_id;
        const self = selfOf(ctx);
        const iden = self.idenTok(target) orelse return error.NotMapped;
        const found = self.client.getComputeByCore(self.io, self.me.cap, slice.core, slice.slice.phase, slice.slice.len) catch return error.NotScheduled;
        self.client.schedSet(self.io, found.cap, iden) catch return error.NotScheduled;
    }

    fn getComputeByCore(ctx: ?*anyopaque, caller_id: ID, target: ID, core: u32, offset: u32, len: u32) cap.Error!cap.ComputeSlice {
        _ = caller_id;
        const self = selfOf(ctx);
        const tok = self.idenTok(target) orelse return error.NotMapped;
        const found = self.client.getComputeByCore(self.io, tok, core, offset, len) catch return error.NoComputeFound;
        return found.computeSlice();
    }

    fn notAvailDestroy(_: ?*anyopaque, _: ID, _: ID) cap.Error!cap.MemPrefix {
        return error.NotAvailable;
    }
    const devio_vtable: devio.Service.VTable = .{
        .bind = notAvailDevioBind,
        .unbind = notAvailDevioUnbind,
        .notify = notAvailDevioNotify,
    };
    fn notAvailDevioBind(_: ?*anyopaque, _: ID, _: devio.Line, _: u64) cap.Error!void {
        return error.NotAvailable;
    }
    fn notAvailDevioUnbind(_: ?*anyopaque, _: ID, _: devio.Line) cap.Error!void {
        return error.NotAvailable;
    }
    fn notAvailDevioNotify(_: ?*anyopaque, _: ID, _: devio.Line, _: u32) cap.Error!void {
        return error.NotAvailable;
    }
    fn notAvailSetRoot(_: ?*anyopaque, _: ID, _: ID, _: cap.PttNode) cap.Error!void {
        return error.NotAvailable;
    }
    fn notAvailSchedUnset(_: ?*anyopaque, _: ID, _: ID, _: cap.ComputeSlice) cap.Error!void {
        return error.NotAvailable;
    }
    fn notAvailNode(_: ?*anyopaque, _: ID, _: ID) cap.Error!pagetable.NodeInfo {
        return error.NotAvailable;
    }
    fn notAvailSlice(_: ?*anyopaque, _: ID) cap.Error!cap.ComputeSlice {
        return error.NotAvailable;
    }
    fn notAvailIden(_: ?*anyopaque, _: ID, _: cap.ComputeSlice) cap.Error!?ID {
        return error.NotAvailable;
    }

    // -- page-table service ------------------------------------------------

    const pt_vtable: pagetable.Service.VTable = .{
        .ptnode_create = ptCreate,
        .ptnode_destroy = ptDestroy,
        .ptnode_put_entry = ptPutEntry,
        .ptnode_put_range = ptPutRange,
        .ptnode_put_block = ptPutBlock,
        .ptnode_put_index = ptPutIndex,
        .ptnode_get = ptGet,
        .ptnode_list = ptList,
        .ptnode_delete = ptDelete,
        .ptnode_delete_range = ptDeleteRange,
        .tlb_flush = ptFlush,
        .refcount = ptRefcount,
        .getSpan = ptGetSpan,
    };

    fn ptCreate(ctx: ?*anyopaque, mem: cap.MemPrefix, count: u16, level: u8, frame_off: u32) pagetable.Error!pagetable.NodeInfo {
        const self = selfOf(ctx);
        const page_bytes: u64 = 4096;
        const at = @as(u64, mem.start) + @as(u64, frame_off) * page_bytes;
        const want = @as(u64, count) * page_bytes;
        const minted = self.mintRun(at, want) catch return error.NotMapped;
        // Page-table nodes are kernel-owned; the launcher must drop its own
        // mapping before the kernel can claim the frames.
        self.unmapOwn(at, want);
        const tok = self.client.page_table.ptnodeCreate(self.io, minted.tok, count, level, minted.off) catch return error.NotMapped;
        self.regNode(at, count, level, tok);
        return .{ .base = at, .count = count, .level = level };
    }

    fn ptGet(ctx: ?*anyopaque, node: cap.PttNode, index: u16, slot: u16) pagetable.Error!pagetable.EntryInfo {
        const self = selfOf(ctx);
        for (self.entries) |e| {
            if (e.used and e.base == node.base and e.index == index and e.slot == slot) return e.info;
        }
        return error.NotMounted;
    }

    fn ptPutEntry(ctx: ?*anyopaque, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, prot: pagetable.Prot) pagetable.Error!void {
        const self = selfOf(ctx);
        const node_tok = self.nodeTok(node) orelse return error.NotMapped;
        const minted = self.mintRun(frame.start, (@as(u64, frame_off) + 1) * frame.bytes()) catch return error.NotMapped;
        self.client.page_table.ptnodePutEntry(self.io, node_tok, index, slot, minted.tok, frame_off, prot) catch return error.NotMapped;
        self.regEntry(node.base, index, slot, .{ .kind = .frame, .phys = frame.start + @as(u64, frame_off) * frame.bytes(), .read = prot.read, .write = prot.write, .execute = prot.execute });
    }

    fn ptPutRange(ctx: ?*anyopaque, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, count: u16, prot: pagetable.Prot) pagetable.Error!void {
        const self = selfOf(ctx);
        const node_tok = self.nodeTok(node) orelse return error.NotMapped;
        const minted = self.mintRun(frame.start, (@as(u64, frame_off) + count) * frame.bytes()) catch return error.NotMapped;
        self.client.page_table.ptnodePutRange(self.io, node_tok, index, slot, minted.tok, frame_off, count, prot) catch return error.NotMapped;
        var i: u16 = 0;
        while (i < count) : (i += 1) {
            self.regEntry(node.base, index, slot + i, .{ .kind = .frame, .phys = frame.start + @as(u64, frame_off + i) * frame.bytes(), .read = prot.read, .write = prot.write, .execute = prot.execute });
        }
    }

    fn ptPutBlock(ctx: ?*anyopaque, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, level: u8, prot: pagetable.Prot) pagetable.Error!void {
        const self = selfOf(ctx);
        const node_tok = self.nodeTok(node) orelse return error.NotMapped;
        const minted = self.mintRun(frame.start, frame.bytes()) catch return error.NotMapped;
        self.client.page_table.ptnodePutBlock(self.io, node_tok, index, slot, minted.tok, frame_off, level, prot) catch return error.NotMapped;
    }

    fn ptPutIndex(ctx: ?*anyopaque, node: cap.PttNode, index: u16, slot: u16, child: cap.PttNode, child_index: u16) pagetable.Error!void {
        const self = selfOf(ctx);
        const node_tok = self.nodeTok(node) orelse return error.NotMapped;
        const child_tok = self.nodeTok(child) orelse return error.NotMapped;
        self.client.page_table.ptnodePutIndex(self.io, node_tok, index, slot, child_tok, child_index) catch return error.NotMapped;
        self.regEntry(node.base, index, slot, .{ .kind = .node, .phys = child.base, .count = child.count, .level = child.level, .read = true, .write = true, .execute = true });
    }

    fn ptDestroy(_: ?*anyopaque, _: cap.PttNode) pagetable.Error!cap.MemPrefix {
        return error.NotAvailable;
    }
    fn ptList(_: ?*anyopaque, _: cap.PttNode, _: u16, _: u16, _: u16) pagetable.Error!pagetable.ListResult {
        return error.NotAvailable;
    }
    fn ptDelete(_: ?*anyopaque, _: cap.PttNode, _: u16, _: u16) pagetable.Error!void {
        return error.NotAvailable;
    }
    fn ptDeleteRange(_: ?*anyopaque, _: cap.PttNode, _: u16, _: u16, _: u16) pagetable.Error!void {
        return error.NotAvailable;
    }
    fn ptFlush(ctx: ?*anyopaque, addr: u64, len: u64) pagetable.Error!void {
        const self = selfOf(ctx);
        self.client.page_table.tlbFlush(self.io, addr, len) catch return error.NotMapped;
    }
    fn ptRefcount(_: ?*anyopaque, _: cap.MemPrefix) pagetable.Error!i64 {
        return error.NotAvailable;
    }
    fn ptGetSpan(_: ?*anyopaque, _: cap.PttNode, _: u64, _: u64) pagetable.Error!cap.MemPrefix {
        return error.NotAvailable;
    }

    // -- watch and async ---------------------------------------------------

    const watch_vtable: svc.watch.Handler.VTable = .{
        .watch = watchRefuse,
        .subscribe = watchRefuse,
        .unsubscribe = watchIgnore,
        .give = giveRefuse,
        .take = watchTake,
        .reset = resetIgnore,
    };
    fn watchRefuse(_: ?*anyopaque, _: ID, _: svc.watch.WatchAny) anyerror!void {
        return error.NotAvailable;
    }
    fn watchIgnore(_: ?*anyopaque, _: ID, _: svc.watch.WatchAny) anyerror!void {}
    fn giveRefuse(_: ?*anyopaque, _: ID, _: cap.MemPrefix) anyerror!u64 {
        return error.NotAvailable;
    }
    fn watchTake(_: ?*anyopaque, _: ID, _: u32) anyerror!cap.MemPrefix {
        return error.NotAvailable;
    }
    fn resetIgnore(_: ?*anyopaque, _: ID) anyerror!void {}

    const async_vtable: kernel.AsyncService.VTable = .{
        .waitFor = waitFor,
        .notify = notify,
    };
    fn waitFor(_: ?*anyopaque, _: ID, _: ID) cap.Error!?kernel.Stop {
        return error.NotAvailable;
    }
    fn notify(_: ?*anyopaque, _: ID, _: u64, _: u32) cap.Error!void {
        return error.NotAvailable;
    }
};
