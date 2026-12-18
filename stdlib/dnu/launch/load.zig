//! load restores an `Image` into a freshly created identity through the
//! launcher's `KernelAPI`.
//!
//! It is the inverse of `save`: it allocates fresh local pages for the child's
//! page tables and mount contents, gets frame capabilities from the
//! `KernelAPI`, builds a caller-owned page table for the child, copies the
//! saved bytes, installs the hart state, and returns the new identity
//! unscheduled for the caller to schedule.

const std = @import("std");
const mach = @import("dnu/mach");
const svc = @import("dnu/svc");
const cap = svc.cap;
const image = @import("image.zig");
const kernel_mod = @import("kernel.zig");

const Space = mach.Space;
const page_bytes: u64 = Space.PAGE_BYTES;
const KernelAPI = kernel_mod.API;
const ID = kernel_mod.ID;
const Resolve = kernel_mod.Resolve;

/// Loader is the context `load` needs: the launcher API that creates the
/// environment, an allocator that keeps the restored identity's pages alive,
/// and the address resolver the API uses. Pages from `a` are assumed to be
/// page-aligned and nameable through `mintLocal` after `resolve`.
pub const Loader = struct {
    api: KernelAPI,
    a: std.mem.Allocator,
    /// resolve maps a pointer from `a` into the address space `api` names
    /// memory with. It defaults to the identity for a userspace launcher.
    resolve: Resolve = kernel_mod.identityResolve,
    resolve_ctx: ?*anyopaque = null,

    /// load restores `img` into a new unscheduled identity; see the free
    /// function `load`.
    pub fn load(self: Loader, img: image.Image) !ID {
        return loadImpl(self, img);
    }
};

/// load creates a new identity from `img` and returns its id. The identity is
/// not scheduled; the caller owns scheduling and execution.
pub fn loadImpl(l: Loader, img: image.Image) !ID {
    if (img.thread.len != @sizeOf(mach.Thread)) return error.InvalidImage;
    var state: mach.Thread = undefined;
    @memcpy(std.mem.asBytes(&state), img.thread[0..@sizeOf(mach.Thread)]);

    var builder = try Builder.init(l);
    defer builder.deinit();

    for (img.mounts) |m| {
        if (m.len == 0) continue;
        if (m.dst & (page_bytes - 1) != 0) return error.InvalidImage;
        const bytes_u64 = std.math.mul(u64, m.len, page_bytes) catch return error.InvalidImage;
        const bytes: usize = std.math.cast(usize, bytes_u64) orelse return error.InvalidImage;
        const backing = try l.a.alignedAlloc(u8, .fromByteUnits(page_bytes), bytes);
        switch (m.src) {
            .seeded => |s| {
                if (s.data.len > bytes) return error.InvalidImage;
                @memset(backing, 0);
                @memcpy(backing[0..s.data.len], s.data);
            },
            .fill => |f| @memset(backing, f.byte),
            else => return error.Unsupported,
        }
        try builder.mapLocal(m.dst, @intFromPtr(backing.ptr), bytes_u64, m.protect);
    }

    const block = try l.a.alignedAlloc(u8, .fromByteUnits(page_bytes), @intCast(page_bytes));
    const id = try builder.create(@intFromPtr(block.ptr));
    try l.api.setState(id, state);
    return id;
}

/// load is the free-function form of `Loader.load`.
pub const load = loadImpl;

/// Builder constructs an identity's caller-owned page table through a
/// `KernelAPI`. It is shared by `load` and `launch`: callers map concrete
/// memory ranges and create the identity when ready.
pub const Builder = struct {
    l: Loader,
    root: cap.Cap.Token,
    nodes: std.ArrayListUnmanaged(Node) = .empty,

    const Node = struct { token: cap.Cap.Token, level: u8 };

    /// init allocates a root page and turns it into a level-3 page-table node.
    pub fn init(l: Loader) !Builder {
        return .{ .l = l, .root = try createNode(l, Space.radix_levels - 1) };
    }

    /// deinit releases the builder's bookkeeping. The node pages belong to
    /// the child tree (or the caller's arena) after init.
    pub fn deinit(self: *Builder) void {
        self.nodes.deinit(self.l.a);
    }

    /// ensureLeaf returns the level-0 node token covering `va`, creating any
    /// missing interior nodes with the API.
    pub fn ensureLeaf(self: *Builder, va: u64) !cap.Cap.Token {
        var node = self.root;
        var level: u4 = Space.radix_levels - 1;
        while (level > 0) : (level -= 1) {
            const slot = cap.vpn(va, @intCast(level));
            const existing = self.l.api.ptnodeGet(node, 0, slot) catch |err| switch (err) {
                error.NotMounted => null,
                else => return err,
            };
            if (existing) |child| {
                node = child;
            } else {
                const fresh = try createNode(self.l, level - 1);
                try self.nodes.append(self.l.a, .{ .token = fresh, .level = level - 1 });
                try self.l.api.ptnodePutIndex(node, 0, slot, fresh, 0);
                node = fresh;
            }
        }
        return node;
    }

    /// ensurePath creates the empty leaf-table path for every page in
    /// `[at, at + bytes)`, so another mapping path (such as the kernel's
    /// capability pipe) can write leaves into it later.
    pub fn ensurePath(self: *Builder, at: u64, bytes: u64) !void {
        var off: u64 = 0;
        while (off < bytes) : (off += page_bytes) _ = try self.ensureLeaf(at + off);
    }

    /// mapMemory maps `bytes` at `dst` from `addr`, an address already in the
    /// `KernelAPI`'s naming (hardware for the boot kernel, local for a
    /// userspace launcher).
    pub fn mapMemory(self: *Builder, dst: u64, addr: u64, bytes: u64, protect: image.Protect) !void {
        if (bytes & (page_bytes - 1) != 0) return error.InvalidMapping;
        if (dst & (page_bytes - 1) != 0 or addr & (page_bytes - 1) != 0) return error.InvalidMapping;
        const prot: cap.Prot = .{ .read = protect.read, .write = protect.write, .execute = protect.execute };
        var off: u64 = 0;
        while (off < bytes) : (off += page_bytes) {
            const va = dst + off;
            const leaf = try self.ensureLeaf(va);
            const frame = try self.l.api.mintLocal(addr + off);
            try self.l.api.ptnodePutEntry(leaf, 0, cap.vpn(va, 0), frame, 0, prot);
        }
    }

    /// mapLocal resolves a launcher-local address and maps it at `dst`.
    pub fn mapLocal(self: *Builder, dst: u64, local_addr: u64, bytes: u64, protect: image.Protect) !void {
        const addr = self.l.resolve(self.l.resolve_ctx, local_addr);
        return self.mapMemory(dst, addr, bytes, protect);
    }

    /// create makes the child under parent 0 with this builder's root and the
    /// control block at `local_addr`, returning the new identity id.
    pub fn create(self: *Builder, local_addr: u64) !ID {
        const addr = self.l.resolve(self.l.resolve_ctx, local_addr);
        return self.l.api.create(0, addr, self.root, null);
    }
};

/// createNode allocates one page from the loader and turns it into a
/// page-table node at `level` through the API.
fn createNode(l: Loader, level: u8) !cap.Cap.Token {
    const mem = try l.a.alignedAlloc(u8, .fromByteUnits(page_bytes), @intCast(page_bytes));
    @memset(mem, 0);
    const addr = l.resolve(l.resolve_ctx, @intFromPtr(mem.ptr));
    return l.api.ptnodeCreate(0, addr, 1, level);
}
