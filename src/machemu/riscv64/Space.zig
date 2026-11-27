//! Space is the address space of a RISC-V hart running in user mode.
//!
//! There is no MMU: the hart sees the pages the embedder maps, and `ecall` is
//! the only way out of the machine. The address space is a real Sv48 page
//! table, so the structure is what the hardware walks: a leaf entry names a
//! frame in the Space's frame table and carries the hardware's permission
//! bits.
//!
//! A `Space` never creates memory. Every page it maps comes from elsewhere:
//! `mapPageAt`/`mapPagesAt` map pages the caller owns, and `mount` maps a
//! capability's pages. The extent lives in the `Region` the caller passes, so
//! `unmount` drops the whole thing from the region alone and the Space keeps no
//! mount registry. Whoever supplies a page owns it and must keep it alive while
//! it is mapped; `deinit` only releases the page tables and the frame table.
//!
//! The frame table is the one piece the hardware does not have. The emulator
//! has no single physical address space for a PPN to name, so a page-table
//! entry's PPN is the index of the host memory in the frame table; the table
//! layout and the PTE bit layout are otherwise the hardware's.
const std = @import("std");
const mach = @import("mach");

/// Space is the address space of a RISC-V hart running in user mode.
///
/// This file is the type: `Space` is the file struct itself, so importing
/// `Space.zig` yields the type directly.
const Space = @This();

pub const Addr = u64;
/// Word is the machine word: 64 bits on riscv64.
pub const Word = u64;
pub const Page = [PAGE_BYTES]u8;
pub const PAGE_LOG_BYTES = 12;
pub const PAGE_BYTES: Addr = 1 << PAGE_LOG_BYTES;

pub const Error = error{
    /// The address is not backed by a mapped page.
    PageNotMapped,
    /// The address plus the access width is not entirely mapped.
    OutOfBounds,
    /// The address is outside the 48-bit user address space.
    BadAddress,
    /// A mount was asked for over pages that are already mapped.
    PageAlreadyMapped,
    /// `unmount` was asked for a region whose first page is not mapped.
    NotMounted,
};

/// Region names a page-aligned span of the virtual address space: a base page
/// number, exactly the PPN a page-table entry names, and a page count. It is a
/// single 64-bit word, so `mount` and `unmount` can pass one around (and store
/// it) without the Space keeping a registry of mount extents.
///
/// A page-table superpage encodes its extent in the level, which is always a
/// power of two; this keeps a count instead, because a capability or a DynMem
/// pool names any number of pages.
pub const Region = packed struct(u64) {
    /// base is the first page number: the virtual address shifted down by the
    /// page shift. Sv48 makes at most 36 of the 44 bits meaningful.
    base: u44,
    /// pages is how many contiguous 4 KiB pages the span covers.
    pages: u20,

    /// init builds a region for `pages` pages starting at `addr`, rejecting a
    /// span that leaves the Sv48 address space or that does not fit the word.
    pub fn init(addr: Addr, pages: u64) Error!Region {
        const base = addr >> PAGE_LOG_BYTES;
        if (base > std.math.maxInt(u44)) return error.BadAddress;
        if (pages > std.math.maxInt(u20)) return error.BadAddress;
        const reg: Region = .{ .base = @intCast(base), .pages = @intCast(pages) };
        if (reg.end() > (@as(u64, 1) << va_bits)) return error.BadAddress;
        return reg;
    }

    /// start is the region's first byte address.
    pub fn start(self: Region) Addr {
        return @as(Addr, self.base) << PAGE_LOG_BYTES;
    }

    /// bytes is the region's size.
    pub fn bytes(self: Region) u64 {
        return @as(u64, self.pages) << PAGE_LOG_BYTES;
    }

    /// end is one past the region's last byte address.
    pub fn end(self: Region) Addr {
        return self.start() + self.bytes();
    }
};

/// root is the level-3 table an Sv48 walk starts from, or null before the
/// first mapping.
root: ?*Table,
/// frames turns a page number in a PTE into host memory. A leaf's PPN indexes
/// a caller-owned page; a non-leaf's indexes a `Table` this Space allocated,
/// so one list holds both. A frame is never removed, even when its page is
/// unmapped, because a page may be mapped at more than one address; the list
/// only grows.
frames: std.ArrayListUnmanaged(*anyopaque),
/// alloc backs the page tables and the frame table. A mount carries its own
/// extent (a `Region`), so there is no third list to keep.
alloc: std.heap.ArenaAllocator,

pub fn init(a: std.heap.ArenaAllocator) Space {
    // Nothing is allocated until the first mapping, and the arena allocator is
    // taken from `self` at every use, so a `Space` may be moved by value.
    return .{
        .root = null,
        .frames = .empty,
        .alloc = a,
    };
}

pub fn deinit(self: *Space) void {
    // Every page table, the frame table, and the mounts list live in the arena;
    // caller-owned data pages do not.
    self.alloc.deinit();
}

/// isMapped reports whether the page containing `addr` has a page behind it.
pub fn isMapped(self: *Space, addr: Addr) bool {
    _ = self.walk(addr) catch return false;
    return true;
}

/// mapPageAt maps a page owned by the caller at the page containing `addr`.
/// The Space does not own the page: `deinit` does not free it, and the same
/// page can be mapped into more than one `Space` to share it. An existing
/// mapping is replaced.
pub fn mapPageAt(self: *Space, addr: Addr, page: *Page) !void {
    const table = try self.walkTable(addr);
    const ppn = try self.addFrame(@ptrCast(page));
    table[vpn(addr, 0)] = .{
        .v = 1,
        .r = 1,
        .w = 1,
        .x = 1,
        .u = 1,
        .a = 1,
        .d = 1,
        .ppn = ppn,
    };
}

/// mapPagesAt maps a caller-owned run of pages starting at `addr`.
pub fn mapPagesAt(self: *Space, addr: Addr, pages: []Page) !void {
    for (pages, 0..) |*page, i| {
        try self.mapPageAt(addr + i * PAGE_BYTES, page);
    }
}

/// mount maps the `pages` of `reg` at the region's start. The slice must hold
/// exactly the region's pages: the caller owns them (the Space never creates
/// memory), and any bytes past their contents are the caller's to zero.
///
/// The range must be entirely unmapped: a mount replaces nothing, because a
/// page that is already in use belongs to someone else. The extent lives in
/// `reg`, so `unmount` needs nothing else.
pub fn mount(self: *Space, reg: Region, pages: []Page) !void {
    if (reg.pages == 0) return;
    std.debug.assert(reg.pages == pages.len);
    if (reg.end() > (@as(u64, 1) << va_bits)) return error.BadAddress;

    var p = reg.start();
    while (p < reg.end()) : (p += PAGE_BYTES) {
        if (self.isMapped(p)) return error.PageAlreadyMapped;
    }
    try self.mapPagesAt(reg.start(), pages);
}

/// unmount drops every page of `reg`. Pages dropped individually are already
/// gone; only a region with nothing mapped at all is `NotMounted`.
pub fn unmount(self: *Space, reg: Region) !void {
    if (reg.pages == 0) return;
    var any = false;
    var p = reg.start();
    while (p < reg.end()) : (p += PAGE_BYTES) {
        if (self.isMapped(p)) any = true;
    }
    if (!any) return error.NotMounted;
    try self.unmapRegion(reg.start(), reg.bytes());
}

/// loadPage returns the already-mapped page containing `addr`.
pub fn loadPage(self: *Space, addr: Addr) !*Page {
    const pte = try self.walk(addr);
    return self.pageFrame(pte.ppn);
}

/// unmap removes the page containing `addr`.
pub fn unmap(self: *Space, addr: Addr) !void {
    const pte = try self.walk(addr);
    pte.* = .{};
}

/// unmapRegion removes every page covering `[addr, addr + len)`.
pub fn unmapRegion(self: *Space, addr: Addr, len: u64) !void {
    if (len == 0) return;
    const end = std.math.add(u64, addr, len) catch return error.BadAddress;
    var at = std.mem.alignBackward(u64, addr, PAGE_BYTES);
    while (at < end) : (at += PAGE_BYTES) self.unmap(at) catch |err| switch (err) {
        error.PageNotMapped => {},
        else => return err,
    };
}

pub fn loadB(self: *Space, addr: Addr) !u8 {
    const page = try self.loadPage(addr);
    return page[@intCast(addr & (PAGE_BYTES - 1))];
}

pub fn storeB(self: *Space, addr: Addr, b: u8) !void {
    const page = try self.loadPage(addr);
    page[@intCast(addr & (PAGE_BYTES - 1))] = b;
}

pub fn loadH(self: *Space, addr: Addr) !u16 {
    var v: u16 = 0;
    for (0..2) |i| v |= @as(u16, try self.loadB(addr + i)) << @intCast(8 * i);
    return v;
}

pub fn storeH(self: *Space, addr: Addr, h: u16) !void {
    for (0..2) |i| try self.storeB(addr + i, @truncate(h >> @intCast(8 * i)));
}

/// loadW reads a 64-bit little-endian machine word. It works across page
/// boundaries, faulting if any byte is unmapped.
pub fn loadW(self: *Space, addr: Addr) !Word {
    var v: Word = 0;
    for (0..8) |i| v |= @as(Word, try self.loadB(addr + i)) << @intCast(8 * i);
    return v;
}

/// storeW writes a 64-bit little-endian machine word. It works across page
/// boundaries, faulting if any byte is unmapped.
pub fn storeW(self: *Space, addr: Addr, w: Word) !void {
    for (0..8) |i| try self.storeB(addr + i, @truncate(w >> @intCast(8 * i)));
}

/// copyIn writes `bytes` at `addr`, faulting if any page they cover is not
/// mapped. The pages must already be there: a `Space` never creates memory.
pub fn copyIn(self: *Space, addr: Addr, bytes: []const u8) !void {
    for (bytes, 0..) |b, i| try self.storeB(addr + i, b);
}

/// copyOut reads `len` bytes starting at `addr`.
pub fn copyOut(self: *Space, buf: []u8, addr: Addr) !void {
    for (buf, 0..) |*b, i| b.* = try self.loadB(addr + i);
}

// --- Page tables (Sv48) ----------------------------------------------------
//
// `Pte` (in `mach/riscv64.zig`) is the 64-bit layout the privileged spec
// defines, and `Table` is the 4 KiB, 512-entry page a walk reads. They sit in a
// `Space`'s memory; the frame table above is the only part the hardware does
// not have.

/// va_bits is the virtual address width Sv48 defines: the low 48 bits, with
/// the upper bits required to be zero.
pub const va_bits = 48;
/// table_levels is the depth of an Sv48 walk: level 3 down to level 0.
pub const table_levels = 4;
/// vpn_bits is the width of one page-table index.
pub const vpn_bits = 9;
/// pte_count is how many entries a 4 KiB page table holds.
pub const pte_count = 512;
const vpn_mask: u64 = (1 << vpn_bits) - 1;

/// Table is one page table: 512 8-byte entries.
pub const Table = [pte_count]Pte;

/// vpn is the page-table index for `addr` at `level`, where level 0 is the
/// lowest (the page itself).
inline fn vpn(addr: Addr, level: usize) usize {
    const shift: u6 = @intCast(PAGE_LOG_BYTES + vpn_bits * level);
    return @intCast((addr >> shift) & vpn_mask);
}

/// walk returns the leaf entry covering `addr`, or `PageNotMapped` when the
/// walk stops before reaching one.
fn walk(self: *Space, addr: Addr) Error!*Pte {
    if (addr >> va_bits != 0) return error.BadAddress;
    const root = self.root orelse return error.PageNotMapped;
    var table = root;
    var level: usize = table_levels - 1;
    while (true) {
        const pte = &table[vpn(addr, level)];
        if (pte.v == 0) return error.PageNotMapped;
        if (pte.leaf()) return pte;
        if (level == 0) return error.PageNotMapped;
        table = self.tableFrame(pte.ppn);
        level -= 1;
    }
}

/// walkTable returns the level-0 table covering `addr`, allocating the missing
/// levels. It is `walk` for a caller that is about to install a leaf.
fn walkTable(self: *Space, addr: Addr) !*Table {
    if (addr >> va_bits != 0) return error.BadAddress;
    var table = try self.rootTable();
    var level: usize = table_levels - 1;
    while (level > 0) : (level -= 1) {
        const pte = &table[vpn(addr, level)];
        if (pte.v == 0) {
            const next = try self.newTable();
            pte.* = .{ .v = 1, .ppn = try self.addFrame(@ptrCast(next)) };
        }
        table = self.tableFrame(pte.ppn);
    }
    return table;
}

/// rootTable returns the root, allocating a zeroed one on first use.
fn rootTable(self: *Space) !*Table {
    return self.root orelse blk: {
        const t = try self.newTable();
        self.root = t;
        break :blk t;
    };
}

/// newTable allocates a zeroed page table from the arena.
fn newTable(self: *Space) !*Table {
    const t = try self.alloc.allocator().create(Table);
    t.* = std.mem.zeroes(Table);
    return t;
}

/// addFrame records host memory in the frame table and returns its page number.
fn addFrame(self: *Space, p: *anyopaque) !u44 {
    const ppn: u44 = @intCast(self.frames.items.len);
    try self.frames.append(self.alloc.allocator(), p);
    return ppn;
}

/// tableFrame reads a page number that names a lower page table.
fn tableFrame(self: *Space, ppn: u44) *Table {
    return @ptrCast(@alignCast(self.frames.items[ppn]));
}

/// pageFrame reads a page number that names a data page.
fn pageFrame(self: *Space, ppn: u44) *Page {
    return @ptrCast(self.frames.items[ppn]);
}

/// Pte is the RISC-V Sv48 page-table entry, defined with the machine in
/// `mach/riscv64.zig` so the layout lives beside the hart it belongs to.
pub const Pte = mach.riscv64.Pte;

comptime {
    // `Pte`'s own layout is pinned with the machine; a table is one page of
    // them.
    std.debug.assert(@sizeOf(Table) == PAGE_BYTES);
}
