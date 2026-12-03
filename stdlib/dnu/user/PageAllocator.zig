//! PageAllocator is a `std.mem.Allocator` backed by the DynMem and capability
//! services.
//!
//! `alloc` asks DynMem for a capability over the pages it needs and mounts
//! that capability into this address space at a bump pointer; `free` unmounts
//! the pages and hands the capability back, so the host buffer behind it is
//! released too.
//!
//! Every live block is recorded. Neither the page run nor the capability can be
//! recovered from the address alone, and both are needed to release the
//! allocation, so the table is what makes `free` exact.
//!
//! A block is one or more *chunks*, each a DynMem capability over a contiguous
//! page run. The first chunk comes from `alloc`; further chunks come from
//! growing the block, because the DynMem service cannot extend an allocation.
//! `resize` and `remap` grow the block that sits at the bump pointer, and
//! `remap` may first relocate a block there -- which moves no bytes, since the
//! same host pages are simply mounted at a new address.
//!
//! This file is the type: `PageAllocator` is the file struct itself.
const std = @import("std");
const svc = @import("dnu/svc");
const Space = @import("dnu/mach").Space;

const mem = svc.mem;
const caps = svc.caps;

const PageAllocator = @This();

/// page_size is the granularity the capability server maps at.
pub const page_size: u64 = Space.PAGE_BYTES;

/// max_blocks is how many allocations may be live at once. The table is fixed,
/// so the allocator needs no allocator of its own -- and since the table sits
/// inside the allocator, its size is also the allocator's footprint in the
/// caller's frame.
pub const max_blocks = 64;

/// max_chunks is how many DynMem allocations one block may be built from. A
/// growth appends one; when a block is out of chunks it stops growing and the
/// caller falls back to alloc + copy + free, which consolidates it again.
pub const max_chunks = 4;

/// Chunk is one contiguous DynMem allocation: its length in pages and the
/// capability naming it.
const Chunk = struct {
    pages: u64 = 0,
    tok: caps.Cap.Token = @splat(0),
};

/// Block is one live allocation: where it starts, how many pages it covers, and
/// the chunks that back those pages, in address order.
const Block = struct {
    addr: u64 = 0,
    pages: u64 = 0,
    chunk_count: u8 = 0,
    chunks: [max_chunks]Chunk = @splat(.{}),

    /// empty reports whether the slot holds no allocation. Addresses start at
    /// `base`, so a zero address marks a free slot.
    fn empty(self: Block) bool {
        return self.addr == 0;
    }
};

caps_client: *caps.Client,
mem_client: *mem.Client,
io: std.Io,
/// local is the identity capability `whoami` handed out, cached so a local
/// mount can name the caller's own identity.
local: ?caps.Cap.Token = null,
/// next is where the next block starts. It begins at the base the caller chose
/// and only moves forward, so freed pages are unmapped but not handed out again.
next: u64,
/// blocks records every live allocation, so `free` knows its page run and can
/// return its capability. It belongs to the allocator, not the address space,
/// so the state lives wherever the allocator does.
blocks: [max_blocks]Block = @splat(.{}),

/// init fills in `self` as an allocator that hands out pages starting at
/// `base`. It takes the storage rather than returning it because the block table
/// beside it is several kilobytes, and a by-value constructor would copy that
/// through the stack on the way in.
///
/// `base` is the caller's choice: it has to sit above whatever the guest
/// already maps (code, data, stack, devices), because every allocation is
/// mounted there.
pub fn init(self: *PageAllocator, caps_client: *caps.Client, mem_client: *mem.Client, io: std.Io, base: u64) void {
    self.* = .{
        .caps_client = caps_client,
        .mem_client = mem_client,
        .io = io,
        .local = null,
        .next = base,
    };
}

/// allocator returns the `std.mem.Allocator` interface over this state.
pub fn allocator(self: *PageAllocator) std.mem.Allocator {
    return .{ .ptr = self, .vtable = &vtable };
}

const vtable = std.mem.Allocator.VTable{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

/// alloc gets a capability over `len` bytes worth of pages and mounts it at the
/// bump address.
fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    _ = ret_addr;
    const self: *PageAllocator = @ptrCast(@alignCast(ctx));

    const align_bytes: u64 = alignment.toByteUnits();
    const addr = std.mem.alignForward(u64, self.next, @max(align_bytes, page_size));
    // A zero-length allocation takes no pages and is not recorded; it only has
    // to return an aligned pointer.
    if (len == 0) return @ptrFromInt(addr);

    const slot = self.freeSlot() orelse return null;
    const pages = pageCount(len);

    const tok = self.mem_client.alloc(self.io, pages) catch return null;
    const local = self.localIdentity() orelse {
        self.mem_client.free(self.io, tok) catch {};
        return null;
    };
    _ = self.caps_client.mount(self.io, local, .{ .start = @intCast(addr), .log_size = 0 }, tok, pages * page_size) catch {
        // The host buffer exists but could not be mapped: hand it back instead
        // of leaking it.
        self.mem_client.free(self.io, tok) catch {};
        return null;
    };

    var block = Block{ .addr = addr, .pages = pages, .chunk_count = 1 };
    block.chunks[0] = .{ .pages = pages, .tok = tok };
    self.blocks[slot] = block;
    self.next = addr + pages * page_size;
    return @ptrFromInt(addr);
}

/// resize changes the block's size at the same address.
///
/// Shrinking always works: the pages stay mapped, they are just no longer part
/// of the slice. Growing works only for the block at the bump pointer, whose
/// tail is known to be unmapped; anything else is left to the caller, which
/// can allocate, copy, and free.
fn resize(
    ctx: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    ret_addr: usize,
) bool {
    _ = alignment;
    _ = ret_addr;
    const self: *PageAllocator = @ptrCast(@alignCast(ctx));
    if (new_len == 0) return false;

    const slot = self.find(@intFromPtr(memory.ptr)) orelse return false;
    const want = pageCount(new_len);
    if (want <= self.blocks[slot].pages) return true;
    return grow(self, slot, want - self.blocks[slot].pages);
}

/// remap changes the block's size, relocating it if that is what it takes.
///
/// Shrinking keeps the address. Growing first tries the same in-place path as
/// `resize`; when the block is not at the bump pointer, it is relocated to the
/// end of the bump and grown there. The relocation copies nothing: the block's
/// pages are mounted at the new address while the old mapping still exists, and
/// only then is the old one dropped.
fn remap(
    ctx: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    ret_addr: usize,
) ?[*]u8 {
    _ = ret_addr;
    const self: *PageAllocator = @ptrCast(@alignCast(ctx));
    if (new_len == 0) return null;

    const slot = self.find(@intFromPtr(memory.ptr)) orelse return null;
    const want = pageCount(new_len);
    if (want <= self.blocks[slot].pages) return @ptrFromInt(@intFromPtr(memory.ptr));
    if (grow(self, slot, want - self.blocks[slot].pages)) return @ptrFromInt(@intFromPtr(memory.ptr));

    const at = relocate(self, slot, want - self.blocks[slot].pages, alignment.toByteUnits()) orelse return null;
    return @ptrFromInt(at);
}

/// free unmounts the block's pages and returns every chunk's capability.
fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    _ = alignment;
    _ = ret_addr;
    const self: *PageAllocator = @ptrCast(@alignCast(ctx));

    const slot = self.find(@intFromPtr(memory.ptr)) orelse return;
    const block = self.blocks[slot];
    self.blocks[slot] = .{};

    // The recorded chunk extents are the block's real extent, not whatever
    // slice the caller hands back. A chunk whose mount cannot be dropped keeps
    // its capability, so a live mapping never points at freed memory.
    var at = block.addr;
    for (block.chunks[0..block.chunk_count]) |chunk| {
        if (unmount(self, at, chunk.pages)) self.mem_client.free(self.io, chunk.tok) catch {};
        at += chunk.pages * page_size;
    }
}

/// grow appends `extra` pages to the block in `slot`.
///
/// Only the block that ends at the bump pointer may grow: the addresses past it
/// are the only ones known to be unmapped, so nothing can be mounted over. The
/// extension is a fresh DynMem allocation, because the service cannot extend one.
fn grow(self: *PageAllocator, slot: usize, extra: u64) bool {
    const block = &self.blocks[slot];
    if (block.addr + block.pages * page_size != self.next) return false;
    if (block.chunk_count == max_chunks) return false;

    const tok = self.mem_client.alloc(self.io, extra) catch return false;
    const local = self.localIdentity() orelse {
        self.mem_client.free(self.io, tok) catch {};
        return false;
    };
    _ = self.caps_client.mount(self.io, local, .{ .start = @intCast(self.next), .log_size = 0 }, tok, extra * page_size) catch {
        self.mem_client.free(self.io, tok) catch {};
        return false;
    };

    block.chunks[block.chunk_count] = .{ .pages = extra, .tok = tok };
    block.chunk_count += 1;
    block.pages += extra;
    self.next += extra * page_size;
    return true;
}

/// relocate moves the block in `slot` to the end of the bump, extends it by
/// `extra` pages, and returns the new address (or null, leaving the block where
/// it was).
///
/// Moving a block is free -- the same host pages are mounted at the new address
/// -- but it only makes sense for a block with one chunk. A block with more
/// chunks is refused: undoing a half-finished multi-chunk move is not worth the
/// risk, and the caller's alloc + copy + free handles it.
fn relocate(self: *PageAllocator, slot: usize, extra: u64, alignment: u64) ?u64 {
    const block = &self.blocks[slot];
    if (block.chunk_count != 1) return null;

    const old_addr = block.addr;
    const pages = block.pages;
    const at = std.mem.alignForward(u64, self.next, @max(alignment, page_size));

    // The extension first, then the block's own pages. Both new mappings are
    // established before the old one is touched, so the data never becomes
    // unreachable.
    const local = self.localIdentity() orelse return null;
    const tok = self.mem_client.alloc(self.io, extra) catch return null;
    _ = self.caps_client.mount(self.io, local, .{ .start = @intCast(at + pages * page_size), .log_size = 0 }, tok, extra * page_size) catch {
        self.mem_client.free(self.io, tok) catch {};
        return null;
    };
    _ = self.caps_client.mount(self.io, local, .{ .start = @intCast(at), .log_size = 0 }, block.chunks[0].tok, pages * page_size) catch {
        _ = unmount(self, at + pages * page_size, extra);
        self.mem_client.free(self.io, tok) catch {};
        return null;
    };
    // If the old mapping cannot be dropped the block is merely aliased: it still
    // names live pages, so the move is committed either way.
    _ = unmount(self, old_addr, pages);

    block.addr = at;
    block.chunks[1] = .{ .pages = extra, .tok = tok };
    block.chunk_count = 2;
    block.pages += extra;
    self.next = at + block.pages * page_size;
    return at;
}

/// unmount drops the mount of `pages` pages starting at `addr` and reports
/// whether it worked. The region names the whole chunk, so one request releases
/// every page of it.
fn unmount(self: *PageAllocator, addr: u64, pages: u64) bool {
    const local = self.localIdentity() orelse return false;
    const dst: caps.MemPrefix = .{
        .start = @intCast(addr),
        .log_size = @intCast(std.math.log2_int(u64, pages * page_size)),
    };
    self.caps_client.unmount(self.io, local, dst) catch return false;
    return true;
}

/// localIdentity returns the cached identity capability, asking `whoami` once.
fn localIdentity(self: *PageAllocator) ?caps.Cap.Token {
    if (self.local) |t| return t;
    const who = self.caps_client.whoami(self.io) catch return null;
    self.local = who.cap;
    return self.local.?;
}

/// freeSlot returns an unused table slot.
fn freeSlot(self: *PageAllocator) ?usize {
    for (&self.blocks, 0..) |block, i| {
        if (block.empty()) return i;
    }
    return null;
}

/// find returns the slot holding the block that starts at `addr`.
fn find(self: *PageAllocator, addr: u64) ?usize {
    for (self.blocks, 0..) |block, i| {
        if (!block.empty() and block.addr == addr) return i;
    }
    return null;
}

/// pageCount is the number of pages that hold `len` bytes.
fn pageCount(len: usize) u64 {
    return (@as(u64, @intCast(len)) + page_size - 1) / page_size;
}
