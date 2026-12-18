const std = @import("std");
const builtin = @import("builtin");

/// Thread is usermode visible HART state
pub const Thread = extern struct {
    /// pc is the program counter.
    pc: u64 = 0,
    /// regs is x0..x31. x0 is hard-wired to zero; go through `x`/`setX`.
    regs: [32]u64 = @splat(0),
    /// cycle and instret back the read-only counters of the same name.
    cycle: u64 = 0,
    instret: u64 = 0,
    ext_A: ExtA = .{},
    ext_F: ExtF = .{},

    pub const nregs = 32;

    /// ecall_len is the size in bytes of the `ecall` instruction `incrPC`
    /// steps over.
    pub const ecall_len: u64 = 4;

    /// ExtA is the A extension's state: the load-reserved address, or `none`
    /// when the reservation is not armed.
    pub const ExtA = extern struct {
        reservation: u64 = none,

        /// none marks an unarmed reservation (`?u64` is not extern-compatible).
        pub const none = std.math.maxInt(u64);

        pub fn reserve(self: *ExtA, addr: u64) void {
            self.reservation = addr;
        }
        pub fn clear(self: *ExtA) void {
            self.reservation = none;
        }
        pub fn matches(self: *const ExtA, addr: u64) bool {
            return self.reservation != none and self.reservation == addr;
        }
    };

    /// ExtF is the F and D extensions' shared register file and control word.
    pub const ExtF = extern struct {
        regs: [32]u64 = @splat(0),
        fcsr: u32 = 0,
    };

    pub fn x(self: *const Thread, i: usize) u64 {
        return if (i == 0) 0 else self.regs[i];
    }

    pub fn setX(self: *Thread, i: usize, v: u64) void {
        if (i != 0) self.regs[i] = v;
    }

    pub fn reset(self: *Thread) void {
        self.* = .{};
    }

    /// getPC and setPC name the program counter through methods, so a kernel
    /// that is generic over the machine never spells the field itself.
    pub fn getPC(self: *const Thread) u64 {
        return self.pc;
    }

    pub fn setPC(self: *Thread, new_pc: u64) void {
        self.pc = new_pc;
    }

    /// incrPC steps past the trap instruction that just ran. The riscv call
    /// trap, `ecall`, is four bytes.
    pub fn incrPC(self: *Thread) void {
        self.pc += ecall_len;
    }

    /// ecallNo is the signed call number the trap carried: the count in `a7`.
    pub fn ecallNo(self: *const Thread) i64 {
        return @bitCast(self.regs[17]);
    }

    /// setEcallNo writes the signed call number the trap carries.
    pub fn setEcallNo(self: *Thread, v: i64) void {
        self.regs[17] = @bitCast(v);
    }

    /// arg is ecall argument `i`; the ABI puts the arguments in `a0..a5`.
    pub fn arg(self: *const Thread, i: usize) u64 {
        return self.regs[10 + i];
    }

    /// setArg writes ecall argument `i`.
    pub fn setArg(self: *Thread, i: usize, v: u64) void {
        self.regs[10 + i] = v;
    }

    /// ret is the value the ecall returns to the guest, in `a0`.
    pub fn ret(self: *const Thread) u64 {
        return self.regs[10];
    }

    /// setRet writes the value the ecall returns to the guest.
    pub fn setRet(self: *Thread, v: u64) void {
        self.regs[10] = v;
    }

    /// sp and setSP name the stack pointer, which the ABI keeps in x2.
    pub fn sp(self: *const Thread) u64 {
        return self.regs[2];
    }

    pub fn setSP(self: *Thread, v: u64) void {
        self.regs[2] = v;
    }

    /// setTLS installs the thread pointer (x4) the TLS lives behind.
    pub fn setTLS(self: *Thread, v: u64) void {
        self.regs[4] = v;
    }
};

/// UThread is the usermode-visible thread state. Every field of `Thread` is
/// architectural state an unprivileged program can observe: the integer
/// registers, `pc`, the read-only `cycle`/`instret` counters, the A
/// extension's load reservation (observable through `sc`), and the F/D
/// registers and `fcsr`. The kernel's own per-hart state lives in `Hart`, so
/// the usermode thread is the thread.
pub const UThread = Thread;

/// Pte is one RISC-V Sv48 page-table entry. Bits 0-7 are the flags, bits 8-9
/// are reserved for supervisor software, bits 10-53 are the physical page
/// number, and bits 54-63 are reserved. A non-leaf entry names the next level
/// and needs only V; a `Space` only makes 4 KiB leaves, so a higher-level leaf
/// (a megapage or gigapage) never appears.
pub const Pte = packed struct(u64) {
    /// V: the entry is present.
    v: u1 = 0,
    /// R: readable.
    r: u1 = 0,
    /// W: writable.
    w: u1 = 0,
    /// X: executable.
    x: u1 = 0,
    /// U: accessible from user mode.
    u: u1 = 0,
    /// G: global, not flushed on an address-space switch.
    g: u1 = 0,
    /// A: accessed (hardware sets this on a read, write, or execute).
    a: u1 = 0,
    /// D: dirty (hardware sets this on a write).
    d: u1 = 0,
    /// RSW: reserved for supervisor software.
    rsw: u2 = 0,
    /// PPN: the physical page number.
    ppn: u44 = 0,
    /// Reserved for future standard use.
    reserved: u10 = 0,

    /// leaf reports whether the entry names a page rather than a lower table:
    /// the spec makes any of R/W/X set the leaf case.
    pub fn leaf(self: Pte) bool {
        return self.r == 1 or self.w == 1 or self.x == 1;
    }

    /// paddr is the page-aligned address the entry names, for a PPN that is a
    /// real physical page number. A `Space` that stores a host frame index in
    /// `ppn` instead must translate it itself.
    pub fn paddr(self: Pte) u64 {
        return @as(u64, self.ppn) << page_log_bytes;
    }
};

/// page_log_bytes is the log2 of the page size a `Pte`'s PPN counts.
pub const page_log_bytes = 12;

comptime {
    // The point is the layout; pin every field's offset.
    std.debug.assert(@sizeOf(Pte) == 8);
    std.debug.assert(@bitOffsetOf(Pte, "v") == 0);
    std.debug.assert(@bitOffsetOf(Pte, "r") == 1);
    std.debug.assert(@bitOffsetOf(Pte, "w") == 2);
    std.debug.assert(@bitOffsetOf(Pte, "x") == 3);
    std.debug.assert(@bitOffsetOf(Pte, "u") == 4);
    std.debug.assert(@bitOffsetOf(Pte, "a") == 6);
    std.debug.assert(@bitOffsetOf(Pte, "d") == 7);
    std.debug.assert(@bitOffsetOf(Pte, "rsw") == 8);
    std.debug.assert(@bitOffsetOf(Pte, "ppn") == 10);
    std.debug.assert(@bitOffsetOf(Pte, "reserved") == 54);
}

/// vpn_bits is the width of one page-table index.
pub const vpn_bits = 9;
/// pte_count is how many entries a page table holds.
pub const pte_count = 512;
const vpn_mask: u64 = pte_count - 1;

/// Table is one page table: 512 8-byte entries.
pub const Table = [pte_count]Pte;

/// Mode is a riscv64 page-table format: the virtual-address width Sv39 or Sv48
/// defines. Both use 512-entry, 9-bit-indexed tables; they differ in how many
/// levels a walk visits.
pub const Mode = enum {
    sv39,
    sv48,

    /// vaBits is how many low virtual-address bits the format defines.
    pub fn vaBits(self: Mode) u6 {
        return switch (self) {
            .sv39 => 39,
            .sv48 => 48,
        };
    }

    /// levels is how many page-table levels a walk visits.
    pub fn levels(self: Mode) usize {
        return switch (self) {
            .sv39 => 3,
            .sv48 => 4,
        };
    }

    /// satp is the format's numeric code, for the `satp` MODE field.
    pub fn satp(self: Mode) u64 {
        return switch (self) {
            .sv39 => 8,
            .sv48 => 9,
        };
    }
};

/// vpn is the page-table index for `addr` at `level`, where level 0 is the
/// lowest (the page itself).
inline fn vpn(addr: u64, level: usize) usize {
    const shift: u6 = @intCast(page_log_bytes + vpn_bits * level);
    return @intCast((addr >> shift) & vpn_mask);
}

/// Fault is what a `Space` rejects an operation with.
pub const Fault = error{
    /// The address is not backed by a mapped page.
    PageNotMapped,
    /// The address plus the access width is not entirely mapped.
    OutOfBounds,
    /// The address is outside the format's virtual address space.
    BadAddress,
    /// A mapping was asked for where pages are already mapped.
    PageAlreadyMapped,
    /// `unmount` was asked for a region whose first page is not mapped.
    NotMounted,
    /// A page table could not be allocated.
    OutOfMemory,
};

/// Space is a riscv64 page table of `mode`'s format. `root` is the top-level
/// table a walk starts from, or null before the first mapping; it is exactly
/// the pointer `enterUser` installs (as a physical page number) in `satp`.
///
/// A `Space` maps memory, it never creates it: the pages come from the caller,
/// and the page tables themselves come from `alloc`. The PTE a mapping installs
/// names a real physical page, so the table is one the hardware can walk.
pub fn Space(comptime mode: Mode) type {
    return struct {
        /// Addr is a virtual or physical address.
        pub const Addr = u64;
        /// Word is the machine word: 64 bits.
        pub const Word = u64;
        /// Page is one 4 KiB page of physical memory.
        pub const Page = [PAGE_BYTES]u8;
        /// PAGE_LOG_BYTES is the log2 of the page size.
        pub const PAGE_LOG_BYTES = 12;
        /// PAGE_BYTES is the page size.
        pub const PAGE_BYTES: u64 = 1 << PAGE_LOG_BYTES;
        /// Error is what a `Space` rejects an operation with.
        pub const Error = Fault;
        /// va_bits is how many low virtual-address bits this format defines.
        pub const va_bits = mode.vaBits();
        /// format is the page-table format this `Space` uses.
        pub const format = mode;
        /// Root is the page-table root a runner installs in `satp`.
        pub const Root = Table;

        /// Entry is one raw 64-bit page-table word.
        pub const Entry = u64;
        /// EntryProt is the access a leaf entry grants.
        pub const EntryProt = struct { read: bool = false, write: bool = false, execute: bool = false };

        /// encodeLeaf builds a leaf entry naming physical page `phys`.
        pub fn encodeLeaf(phys: u64, prot: EntryProt) Entry {
            const pte: Pte = .{
                .v = 1,
                .r = @intFromBool(prot.read or prot.write),
                .w = @intFromBool(prot.write),
                .x = @intFromBool(prot.execute),
                .u = 1,
                .a = 1,
                .d = 1,
                .ppn = @intCast(phys >> page_log_bytes),
            };
            return @bitCast(pte);
        }
        /// encodeIndex builds an index entry naming the child table at `phys`.
        pub fn encodeIndex(phys: u64) Entry {
            const pte: Pte = .{ .v = 1, .ppn = @intCast(phys >> page_log_bytes) };
            return @bitCast(pte);
        }
        /// max_block_level is the highest level that may hold a leaf. Sv48 has
        /// megapages (level 1), gigapages (level 2), and terapages (level 3).
        pub const max_block_level = 3;

        /// encodeBlock builds a block entry at `level` naming physical page
        /// `phys`, which must be aligned to the block's size.
        pub fn encodeBlock(phys: u64, level: u4, prot: EntryProt) Entry {
            _ = level;
            const pte: Pte = .{
                .v = 1,
                .r = @intFromBool(prot.read or prot.write),
                .w = @intFromBool(prot.write),
                .x = @intFromBool(prot.execute),
                .u = 1,
                .a = 1,
                .d = 1,
                .ppn = @intCast(phys >> page_log_bytes),
            };
            return @bitCast(pte);
        }

        /// entryIsBlock reports whether a present entry at `level` is a leaf
        /// (level > 0) rather than a pointer to a lower table.
        pub fn entryIsBlock(e: Entry, level: u4) bool {
            if (level == 0) return true;
            const pte: Pte = @bitCast(e);
            return pte.r == 1 or pte.w == 1 or pte.x == 1;
        }

        /// entryPresent reports whether `e` names anything.
        pub fn entryPresent(e: Entry) bool {
            return @as(Pte, @bitCast(e)).v == 1;
        }
        /// entryPaddr is the physical page `e` names.
        pub fn entryPaddr(e: Entry) u64 {
            return @as(Pte, @bitCast(e)).paddr();
        }
        /// entryProt is the access a leaf entry grants.
        pub fn entryProt(e: Entry) EntryProt {
            const pte: Pte = @bitCast(e);
            return .{ .read = pte.r == 1, .write = pte.w == 1, .execute = pte.x == 1 };
        }

        /// Region names a page-aligned span of the virtual address space: a
        /// base page number and a page count. It is a single 64-bit word, so
        /// `mount` and `unmount` pass one around without the Space keeping a
        /// registry of mount extents.
        pub const Region = packed struct(u64) {
            /// base is the first page number: the address shifted down by the
            /// page shift.
            base: u44,
            /// pages is how many contiguous pages the span covers.
            pages: u20,

            /// init builds a region for `pages` pages starting at `addr`.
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

        /// root is the top-level table a walk starts from, or null before the
        /// first mapping; it is exactly the pointer `enterUser` installs (as a
        /// physical page number) in `satp`.
        root: ?*Table = null,
        /// alloc backs the page tables. It is an arena because unmapping never
        /// frees a table a later mapping could need again.
        alloc: ?std.heap.ArenaAllocator = null,
        /// external marks a space whose page tables are caller-provided; the
        /// kernel never allocates tables for it.
        external: bool = false,

        const Self = @This();
        const table_levels = mode.levels();

        /// radix_levels is the number of radix levels in this page-table format.
        pub const radix_levels = table_levels;

        /// isKernelEntry reports whether an entry belongs to the kernel half of
        /// the address space rather than a user mapping.
        pub fn isKernelEntry(_: u4, va: u64, _: Entry) bool {
            return (va >> 47) != 0;
        }

        /// init returns an empty space whose page tables come from `a`.
        pub fn init(a: std.mem.Allocator) Self {
            return .{ .alloc = std.heap.ArenaAllocator.init(a) };
        }

        /// initRoot returns a space rooted at the caller-provided table at
        /// `root_kva`. The kernel never allocates tables for it.
        pub fn initRoot(root_kva: u64, a: std.mem.Allocator) Self {
            return .{ .root = @ptrFromInt(root_kva), .external = true, .alloc = std.heap.ArenaAllocator.init(a) };
        }

        /// deinit drops every page table. The mapped pages are caller-owned and
        /// are not freed.
        pub fn deinit(self: *Self) void {
            if (self.alloc) |*arena| arena.deinit();
            self.root = null;
        }

        /// isMapped reports whether the page containing `addr` has a mapping.
        pub fn isMapped(self: *Self, addr: Addr) bool {
            _ = self.walk(addr) catch return false;
            return true;
        }

        /// mapPageAt maps the caller-owned `page` at the page containing
        /// `addr`. The page must stay alive while it is mapped. An existing
        /// mapping is replaced.
        pub fn mapPageAt(self: *Self, addr: Addr, page: *const Page) Error!void {
            const table = try self.walkTable(addr);
            table[vpn(addr, 0)] = .{
                .v = 1,
                .r = 1,
                .w = 1,
                .x = 1,
                .u = 1,
                .a = 1,
                .d = 1,
                .ppn = @intCast(@intFromPtr(page) >> PAGE_LOG_BYTES),
            };
        }

        /// mapPagesAt maps a caller-owned run of pages starting at `addr`.
        pub fn mapPagesAt(self: *Self, addr: Addr, pages: []Page) Error!void {
            for (pages, 0..) |*page, i| {
                try self.mapPageAt(addr + i * PAGE_BYTES, page);
            }
        }

        /// mount maps `bytes` of memory starting at the hardware address `hw`
        /// at the virtual address `at`. It is how the kernel gives an
        /// environment memory: the pages are the caller's and must stay alive
        /// while mapped. A range that is already mapped is refused.
        pub fn mount(self: *Self, at: Addr, hw: u64, bytes: u64) Error!void {
            const count = bytes >> PAGE_LOG_BYTES;
            const reg = try Region.init(at, count);
            var p = reg.start();
            while (p < reg.end()) : (p += PAGE_BYTES) {
                if (self.isMapped(p)) return error.PageAlreadyMapped;
            }
            var i: u64 = 0;
            while (i < count) : (i += 1) {
                const page: *const Page = @ptrFromInt(hw + i * PAGE_BYTES);
                try self.mapPageAt(reg.start() + i * PAGE_BYTES, page);
            }
        }

        /// unmount drops the mappings for `[at, at + len)`. The key is the
        /// virtual address, not a hardware one; a region with nothing mapped
        /// is `NotMounted`.
        pub fn unmount(self: *Self, at: Addr, len: u64) Error!void {
            const count = len >> PAGE_LOG_BYTES;
            const reg = try Region.init(at, count);
            if (reg.pages == 0) return;
            var any = false;
            var p = reg.start();
            while (p < reg.end()) : (p += PAGE_BYTES) {
                if (self.isMapped(p)) any = true;
            }
            if (!any) return error.NotMounted;
            try self.unmapRegion(reg.start(), reg.bytes());
        }

        /// resolve returns the hardware address of the guest word at `va`.
        pub fn resolve(self: *Self, va: Addr) Error!u64 {
            const mask = PAGE_BYTES - 1;
            const page = try self.loadPage(va & ~mask);
            return @intFromPtr(page) + (va & mask);
        }

        /// unmapAll drops every mapping at once: the root is forgotten, so
        /// every address faults and the next mapping starts a fresh tree. The
        /// host pages behind the mappings are caller-owned and are not freed.
        pub fn unmapAll(self: *Self) void {
            self.root = null;
        }

        /// forEachPage calls `visit(ctx, va, hw)` for every mapped page. It
        /// reads the page table the Space already holds, so a caller can act on
        /// each mapping without keeping a parallel list of mounts.
        pub fn forEachPage(self: *Self, ctx: anytype, comptime visit: fn (@TypeOf(ctx), Addr, u64) void) void {
            const root = self.root orelse return;
            self.walkPages(root, table_levels - 1, 0, ctx, visit);
        }

        /// forEachTable calls `visit(ctx, hw, level)` for every intermediate
        /// page-table page below the root, reporting the page's hardware
        /// address and its radix level.
        pub fn forEachTable(self: *Self, ctx: anytype, comptime visit: fn (@TypeOf(ctx), u64, u4) void) void {
            const root = self.root orelse return;
            self.walkTables(root, table_levels - 1, ctx, visit);
        }

        fn walkTables(self: *Self, table: *const Table, level: usize, ctx: anytype, comptime visit: fn (@TypeOf(ctx), u64, u4) void) void {
            if (level == 0) return;
            for (table, 0..) |pte, i| {
                // The top-level entries above 255 are the kernel half of the
                // address space, not the user tree the caller owns.
                if (level == table_levels - 1 and i >= 256) continue;
                if (pte.v == 0 or pte.leaf()) continue;
                const phys = pte.paddr();
                visit(ctx, phys, @intCast(level - 1));
                self.walkTables(@ptrFromInt(phys), level - 1, ctx, visit);
            }
        }

        /// walkPages visits the leaf entries of `table`, which covers virtual
        /// addresses starting at `base` at page-table `level`.
        fn walkPages(self: *Self, table: *const Table, level: usize, base: Addr, ctx: anytype, comptime visit: fn (@TypeOf(ctx), Addr, u64) void) void {
            for (table, 0..) |pte, i| {
                if (pte.v == 0) continue;
                const shift: u6 = @intCast(page_log_bytes + vpn_bits * level);
                const addr = base + (@as(Addr, i) << shift);
                if (pte.leaf()) {
                    visit(ctx, addr, pte.paddr());
                } else if (level > 0) {
                    self.walkPages(@ptrFromInt(pte.paddr()), level - 1, addr, ctx, visit);
                }
            }
        }

        /// loadPage returns the already-mapped page containing `addr`.
        pub fn loadPage(self: *Self, addr: Addr) Error!*Page {
            const pte = try self.walk(addr);
            return @ptrFromInt(pte.paddr());
        }

        /// unmap removes the page containing `addr`.
        pub fn unmap(self: *Self, addr: Addr) Error!void {
            const pte = try self.walk(addr);
            pte.* = .{};
        }

        /// unmapRegion removes every page covering `[addr, addr + len)`.
        pub fn unmapRegion(self: *Self, addr: Addr, len: u64) Error!void {
            if (len == 0) return;
            const end = std.math.add(u64, addr, len) catch return error.BadAddress;
            var at = std.mem.alignBackward(u64, addr, PAGE_BYTES);
            while (at < end) : (at += PAGE_BYTES) self.unmap(at) catch |err| switch (err) {
                error.PageNotMapped => {},
                else => return err,
            };
        }

        pub fn loadB(self: *Self, addr: Addr) Error!u8 {
            const page = try self.loadPage(addr);
            return page[@intCast(addr & (PAGE_BYTES - 1))];
        }

        pub fn storeB(self: *Self, addr: Addr, b: u8) Error!void {
            const page = try self.loadPage(addr);
            page[@intCast(addr & (PAGE_BYTES - 1))] = b;
        }

        pub fn loadH(self: *Self, addr: Addr) Error!u16 {
            var v: u16 = 0;
            for (0..2) |i| v |= @as(u16, try self.loadB(addr + i)) << @intCast(8 * i);
            return v;
        }

        pub fn storeH(self: *Self, addr: Addr, h: u16) Error!void {
            for (0..2) |i| try self.storeB(addr + i, @truncate(h >> @intCast(8 * i)));
        }

        /// loadW reads a 64-bit little-endian word, across page boundaries,
        /// faulting if any byte is unmapped.
        pub fn loadW(self: *Self, addr: Addr) Error!Word {
            var v: Word = 0;
            for (0..8) |i| v |= @as(Word, try self.loadB(addr + i)) << @intCast(8 * i);
            return v;
        }

        /// storeW writes a 64-bit little-endian word, across page boundaries,
        /// faulting if any byte is unmapped.
        pub fn storeW(self: *Self, addr: Addr, w: Word) Error!void {
            for (0..8) |i| try self.storeB(addr + i, @truncate(w >> @intCast(8 * i)));
        }

        /// copyIn writes `bytes` at `addr`, faulting if any page they cover is
        /// not mapped.
        pub fn copyIn(self: *Self, addr: Addr, bytes: []const u8) Error!void {
            for (bytes, 0..) |b, i| try self.storeB(addr + i, b);
        }

        /// copyOut reads `len` bytes starting at `addr`.
        pub fn copyOut(self: *Self, buf: []u8, addr: Addr) Error!void {
            for (buf, 0..) |*b, i| b.* = try self.loadB(addr + i);
        }

        /// walk returns the leaf entry covering `addr`.
        fn walk(self: *Self, addr: u64) Error!*Pte {
            if (addr >> va_bits != 0) return error.BadAddress;
            const root = self.root orelse return error.PageNotMapped;
            var table = root;
            var level: usize = table_levels - 1;
            while (true) {
                const pte = &table[vpn(addr, level)];
                if (pte.v == 0) return error.PageNotMapped;
                if (pte.leaf()) return pte;
                if (level == 0) return error.PageNotMapped;
                table = @ptrFromInt(pte.paddr());
                level -= 1;
            }
        }

        /// walkTable returns the level-0 table covering `addr`, allocating the
        /// missing levels.
        fn walkTable(self: *Self, addr: u64) !*Table {
            if (addr >> va_bits != 0) return error.BadAddress;
            var table = try self.rootTable();
            var level: usize = table_levels - 1;
            while (level > 0) : (level -= 1) {
                const pte = &table[vpn(addr, level)];
                if (pte.v == 0) {
                    const next = try self.newTable();
                    pte.* = .{ .v = 1, .ppn = @intCast(@intFromPtr(next) >> PAGE_LOG_BYTES) };
                }
                table = @ptrFromInt(pte.paddr());
            }
            return table;
        }

        /// rootTable returns the root, allocating and zeroing one on first use.
        fn rootTable(self: *Self) !*Table {
            return self.root orelse blk: {
                const t = try self.newTable();
                self.root = t;
                break :blk t;
            };
        }

        /// newTable allocates a zeroed, page-aligned page table from the arena.
        fn newTable(self: *Self) !*Table {
            const bytes = try (self.alloc orelse return error.OutOfMemory).allocator().alignedAlloc(u8, .fromByteUnits(PAGE_BYTES), PAGE_BYTES);
            const t: *Table = @ptrCast(@alignCast(bytes.ptr));
            t.* = std.mem.zeroes(Table);
            return t;
        }
    };
}

// ---------------------------------------------------------------------------
// Machine-mode runtime
//
// Everything above defines the riscv64 machine's *state*: the register file,
// the page-table format, and a `Space`. Everything below defines the *runtime*
// an OS drives to use it: the trap vector, the U-mode entry, the per-hart
// bookkeeping, and the timer. None of it is kernel policy: every riscv64 kernel
// would write the same code, so it lives here rather than in the kernel.
// ---------------------------------------------------------------------------

/// TrapHandler handles a non-timer trap at the single machine-mode trap entry:
/// an environment call, a fault, and so on. It runs in machine mode with the
/// trapped thread already saved in `hart.current`.
/// ecall_cause is `mcause` for a user environment call.
pub const ecall_cause: u64 = 8;
/// counter_cause is `mcause` for a user counter read the machine does not
/// expose directly.
pub const counter_cause: u64 = 2;

/// emulateCounter handles a trapped `csrrs rd, <counter>, x0` by writing the
/// machine counter into `rd`. It returns false for anything else, so the caller
/// ends the guest.
pub fn emulateCounter(thread: *Thread, tval: u64) bool {
    const insn: u32 = @truncate(tval);
    // SYSTEM opcode, CSRRS with rs1 == x0: the `rdcycle`/`rdtime`/`rdinstret`
    // pseudo-instructions.
    if ((insn & 0x7f) != 0x73) return false;
    if (((insn >> 12) & 0x7) != 2) return false;
    if (((insn >> 15) & 0x1f) != 0) return false;
    const val: u64 = switch (insn >> 20) {
        0xc00 => asm volatile ("csrr %[v], cycle"
            : [v] "=r" (-> u64),
        ),
        0xc01 => asm volatile ("csrr %[v], time"
            : [v] "=r" (-> u64),
        ),
        0xc02 => asm volatile ("csrr %[v], instret"
            : [v] "=r" (-> u64),
        ),
        else => return false,
    };
    const rd = (insn >> 7) & 0x1f;
    if (rd != 0) thread.regs[rd] = val;
    thread.incrPC();
    return true;
}

/// setEntry points `thread` at `entry` with `sp` and the boot handoff
/// registers: the last register points at the `InitConfig`, `a0` at the
/// scenario virtual address, and `a1` at the scenario size.
pub fn setEntry(thread: *Thread, entry: u64, sp: u64, config: u64, scenario_va: u64, scenario_max: u64) void {
    thread.pc = entry;
    thread.regs[2] = sp;
    thread.regs[31] = config;
    thread.regs[10] = scenario_va;
    thread.regs[11] = scenario_max;
}

pub const TrapHandler = *const fn (hart: *Hart, thread: *Thread, cause: u64, tval: u64) void;

/// timer_irq is `mcause` for a machine timer interrupt: the interrupt bit with
/// exception code 7.
pub const timer_irq: u64 = (1 << 63) | 7;

// ---- external interrupts (PLIC) -------------------------------------------

/// isInterrupt reports whether a trap cause is an asynchronous interrupt rather
/// than an exception. On riscv every interrupt sets `mcause`'s top bit; the
/// timer is handled inside `trapMain`, so the kernel only ever sees an external
/// (or software) interrupt this way.
pub fn isInterrupt(cause: u64) bool {
    return cause >> 63 != 0;
}

/// plic_base is the QEMU `virt` machine's platform-level interrupt controller.
const plic_base: usize = 0x0c00_0000;

/// irq_base is the first SPI the `virt` machine wires to virtio-mmio.
pub const irq_base: u32 = 1;

/// irqInit is a no-op on riscv: the PLIC needs no global setup beyond each
/// context's threshold, which `irqEnable` sets.
pub fn irqInit() void {}

/// plicContext is the PLIC context for `core`'s machine-mode hart. QEMU gives
/// each hart a machine context (`2 * hart`) and, when S-mode exists, a
/// supervisor context (`2 * hart + 1`); the kernel is machine mode.
fn plicContext(core: u32) u32 {
    return 2 * core;
}

/// plicPriority is the selected interrupt's priority register.
fn plicPriority(irq: u32) *volatile u32 {
    return @ptrFromInt(plic_base + 4 * @as(usize, irq));
}

/// plicEnable is the enable word for `context` holding `irq`'s bit.
fn plicEnable(context: u32, irq: u32) *volatile u32 {
    return @ptrFromInt(plic_base + 0x2000 + @as(usize, context) * 0x80 + 4 * (irq / 32));
}

/// plicThreshold and plicClaim are the context's threshold and claim/complete
/// registers; they share a stride of 0x1000 with the claim one word in.
fn plicThreshold(context: u32) *volatile u32 {
    return @ptrFromInt(plic_base + 0x20_0000 + @as(usize, context) * 0x1000);
}

fn plicClaim(context: u32) *volatile u32 {
    return @ptrFromInt(plic_base + 0x20_0000 + @as(usize, context) * 0x1000 + 4);
}

/// irqEnable sets `irq`'s priority, unmasks it in `core`'s contexts, and opens
/// the contexts' thresholds. The boot calls it for each device line it wants
/// the kernel to route. Both the machine and supervisor contexts are enabled:
/// which one QEMU wires the device line to is the machine's business, and the
/// kernel only ever reaches the one whose claim reports the interrupt.
pub fn irqEnable(core: u32, irq: u32) void {
    plicPriority(irq).* = 1;
    var k: u32 = 0;
    while (k < 2) : (k += 1) {
        const ctx = plicContext(core) + k;
        maskContext(ctx, irq, false);
        plicThreshold(ctx).* = 0;
    }
}

/// claim_context remembers which context reported the last claim, so
/// `interruptComplete` writes back to the same one.
var claim_context: [max_harts]u32 = @splat(0);

/// interruptClaim takes the highest-priority pending interrupt for `core` from
/// either of its two contexts, or null when none is pending. The caller must
/// `interruptComplete` it.
pub fn interruptClaim(core: u32) ?u32 {
    const base = plicContext(core);
    var k: u32 = 0;
    while (k < 2) : (k += 1) {
        const irq = plicClaim(base + k).*;
        if (irq != 0) {
            if (core < max_harts) claim_context[core] = base + k;
            return irq;
        }
    }
    return null;
}

/// interruptComplete tells the PLIC the interrupt has been serviced, on the
/// context it was claimed from.
pub fn interruptComplete(core: u32, irq: u32) void {
    const ctx = if (core < max_harts) claim_context[core] else plicContext(core);
    plicClaim(ctx).* = irq;
}

/// interruptMask masks or unmasks `irq` in both of `core`'s contexts. Masking on
/// delivery keeps a level-triggered line from storming before its driver acks
/// the device.
pub fn interruptMask(core: u32, irq: u32, masked: bool) void {
    var k: u32 = 0;
    while (k < 2) : (k += 1) maskContext(plicContext(core) + k, irq, masked);
}

fn maskContext(context: u32, irq: u32, masked: bool) void {
    const reg = plicEnable(context, irq);
    const bit = @as(u32, 1) << @intCast(irq % 32);
    if (masked) reg.* &= ~bit else reg.* |= bit;
}

/// clint is the QEMU `virt` machine's timer: `mtime` counts, `mtimecmp` is the
/// per-hart deadline for hart 0.
const clint_mtime: *volatile u64 = @ptrFromInt(0x0200_BFF8);
/// clint_mtimecmp_base is hart 0's `mtimecmp`; hart `i`'s is `base + i*8`.
const clint_mtimecmp_base: usize = 0x0200_4000;
/// clint_msip_base is hart 0's software-interrupt register; hart `i`'s is
/// `base + i*4`. Setting it raises a machine software interrupt, which is how a
/// core wakes a halted peer.
const clint_msip_base: usize = 0x0200_0000;

/// software_irq is `mcause` for a machine software interrupt.
pub const software_irq: u64 = (1 << 63) | 3;

/// setSoftwareInterrupt raises or lowers `hart`'s software interrupt.
pub fn setSoftwareInterrupt(hart: usize, on: bool) void {
    const p: *volatile u32 = @ptrFromInt(clint_msip_base + 4 * hart);
    p.* = @intFromBool(on);
}

/// currentHartId reads the running hart's id.
pub fn currentHartId() usize {
    return hartId();
}

/// mtimecmp returns the running hart's `mtimecmp` register.
fn mtimecmp() *volatile u64 {
    return @ptrFromInt(clint_mtimecmp_base + hartId() * 8);
}

/// Hart is the per-core state the trap path needs. The naked entry and trap
/// functions read it through `active` by fixed offset, so the field order is
/// load-bearing: `resume_pc`, `satp`, `current`, `kernel_ctx[15]`, `handler`,
/// `cause`, `tval`.
pub const Hart = extern struct {
    /// resume_pc is the kernel address the slice trap returns to: the return
    /// address of the call into `enterUser`.
    resume_pc: u64,
    /// satp is the page-table value to install before entering user mode.
    satp: u64,
    /// current is the address of the running `Thread`.
    current: usize,
    /// kernel_ctx parks the kernel's `ra`, `s0`-`s11`, `gp`, and `tp`.
    kernel_ctx: [15]u64,
    /// handler is the non-timer trap handler, or 0 for none.
    handler: usize,
    /// cause and tval are the last trap's `mcause` and `mtval`.
    cause: u64,
    tval: u64,
};

/// max_harts bounds the per-hart trap table. The boot must not start more.
pub const max_harts = 8;

/// trap_harts maps a hart id to its running `Hart`. The naked trap entry reads
/// it by `mhartid` because no register survives `mret`.
export var trap_harts: [max_harts]?*Hart = @splat(null);

/// hartId reads `mhartid`. It is only meaningful on riscv64.
fn hartId() usize {
    return asm volatile ("csrr %[v], mhartid"
        : [v] "=r" (-> usize),
    );
}

/// install programs the per-hart, run-once machine state: the trap vector, the
/// non-timer handler, and a PMP entry that lets user mode reach the whole
/// address space (without one QEMU denies every U-mode access).
pub fn install(hart: *Hart, handler: ?TrapHandler) void {
    hart.handler = if (handler) |h| @intFromPtr(h) else 0;
    const id = hartId();
    if (id < max_harts) trap_harts[id] = hart;
    asm volatile ("csrw mtvec, %[v]"
        :
        : [v] "r" (@intFromPtr(&trapEntry)),
    );
    // Locally enable machine software and external interrupts so a core in
    // WFI wakes on an inter-processor wake or a device line even with the
    // global MIE bit clear (WFI wakes on any locally enabled pending source).
    asm volatile ("csrrs x0, mie, %[bits]"
        :
        : [bits] "r" (@as(u64, (1 << 3) | (1 << 11))),
        : .{ .memory = true });
    // The trap entry swaps sp with mscratch before saving the kernel frame, so
    // a core must have a valid kernel stack pointer there even before its first
    // user-mode entry (for an interrupt taken while it idles).
    asm volatile ("csrw mscratch, sp");
    asm volatile (
        \\ li t0, -1
        \\ csrw pmpaddr0, t0
        \\ li t0, 0x1f
        \\ csrw pmpcfg0, t0
        ::: .{ .t0 = true, .memory = true });
}

/// tlbIpiCause is a sentinel: this machine has no TLB shootdown IPI.
pub const tlbIpiCause: u64 = std.math.maxInt(u64);
pub fn isTlbIpi(cause: u64) bool {
    _ = cause;
    return false;
}
pub fn sendTlbIpi() void {}
pub fn currentCore() u32 {
    return 0;
}

/// invalidateRange invalidates the whole TLB on RISC-V.
pub fn invalidateRange(va: u64, len: u64) void {
    _ = va;
    _ = len;
    asm volatile ("sfence.vma zero, zero" ::: .{ .memory = true });
}

/// flushTlb invalidates every non-global translation.
pub fn flushTlb() void {
    asm volatile ("sfence.vma zero, zero" ::: .{ .memory = true });
}

/// run enters `thread` in user mode with the page table `space`, and returns
/// when the slice's timer fires or `hart.handler` returns. `ticks` is how long
/// the slice runs on the `mtime` clock.
pub fn run(hart: *Hart, thread: *Thread, space: anytype, ticks: u64) void {
    const S = @TypeOf(space.*);
    hart.current = @intFromPtr(thread);
    // satp: the space's format with the root table's physical page number, or
    // bare mode when the space has no root yet.
    hart.satp = if (space.root) |root|
        (S.format.satp() << 60) | (@intFromPtr(root) >> page_log_bytes)
    else
        0;
    // Arm the timer and enable the machine timer, software, and external
    // interrupts before entering user mode.
    mtimecmp().* = clint_mtime.* + ticks;
    asm volatile ("csrs mie, %[bits]"
        :
        : [bits] "r" (@as(u64, (1 << 3) | (1 << 7) | (1 << 11))),
    );
    // Let user mode read `cycle`, `time`, and `instret`: a libc or runtime that
    // reads them (Go's `cputicks` reads `time`) would otherwise trap.
    asm volatile ("csrw mcounteren, %[all]"
        :
        : [all] "r" (@as(u64, 7)),
    );
    // Call the naked entry. Zig refuses to call a `callconv(.naked)` function
    // directly, and the entry replaces the whole register file, so every
    // caller-saved register is declared clobbered.
    asm volatile ("jalr %[f]"
        :
        : [f] "r" (@intFromPtr(&enterUser)),
        : .{
          .memory = true,
          .ra = true,
          .a0 = true,
          .a1 = true,
          .a2 = true,
          .a3 = true,
          .a4 = true,
          .a5 = true,
          .a6 = true,
          .a7 = true,
          .t0 = true,
          .t1 = true,
          .t2 = true,
          .t3 = true,
          .t4 = true,
          .t5 = true,
          .t6 = true,
        });
}

/// enterUser parks the kernel's callee-saved registers, installs the page
/// table, loads the user registers, and `mret`s to user mode. It is naked and
/// never returns to its caller; `trapEntry` restores the parked context and
/// `mret`s to `hart.resume_pc`.
fn enterUser() callconv(.naked) void {
    asm volatile (
        \\ csrr t0, mhartid
        \\ la t1, trap_harts
        \\ slli t0, t0, 3
        \\ add t1, t1, t0
        \\ ld t0, 0(t1)
        \\ sd ra, 0(t0)
        \\ sd ra, 24(t0)
        \\ sd s0, 32(t0)
        \\ sd s1, 40(t0)
        \\ sd s2, 48(t0)
        \\ sd s3, 56(t0)
        \\ sd s4, 64(t0)
        \\ sd s5, 72(t0)
        \\ sd s6, 80(t0)
        \\ sd s7, 88(t0)
        \\ sd s8, 96(t0)
        \\ sd s9, 104(t0)
        \\ sd s10, 112(t0)
        \\ sd s11, 120(t0)
        \\ sd gp, 128(t0)
        \\ sd tp, 136(t0)
        \\ csrw mscratch, sp
        \\ ld t1, 8(t0)
        \\ csrw satp, t1
        \\ sfence.vma zero, zero
        \\ li t1, 0x6088
        \\ csrw mstatus, t1
        \\ li t1, 7
        \\ csrw mcounteren, t1
        \\ ld t0, 16(t0)
        \\ ld t1, 0(t0)
        \\ csrw mepc, t1
        \\ addi t0, t0, 8
        \\ ld x1, 8(t0)
        \\ ld x2, 16(t0)
        \\ ld x3, 24(t0)
        \\ ld x4, 32(t0)
        \\ ld x6, 48(t0)
        \\ ld x7, 56(t0)
        \\ ld x8, 64(t0)
        \\ ld x9, 72(t0)
        \\ ld x10, 80(t0)
        \\ ld x11, 88(t0)
        \\ ld x12, 96(t0)
        \\ ld x13, 104(t0)
        \\ ld x14, 112(t0)
        \\ ld x15, 120(t0)
        \\ ld x16, 128(t0)
        \\ ld x17, 136(t0)
        \\ ld x18, 144(t0)
        \\ ld x19, 152(t0)
        \\ ld x20, 160(t0)
        \\ ld x21, 168(t0)
        \\ ld x22, 176(t0)
        \\ ld x23, 184(t0)
        \\ ld x24, 192(t0)
        \\ ld x25, 200(t0)
        \\ ld x26, 208(t0)
        \\ ld x27, 216(t0)
        \\ ld x28, 224(t0)
        \\ ld x29, 232(t0)
        \\ ld x30, 240(t0)
        \\ ld x31, 248(t0)
        \\ ld x5, 40(t0)
        \\ mret
    );
}

/// trapEntry is the machine trap vector. It saves the user register file on the
/// kernel stack, hands it to `trapMain`, restores the parked kernel context, and
/// `mret`s back to the kernel.
fn trapEntry() align(4) callconv(.naked) noreturn {
    asm volatile (
        \\ csrrw sp, mscratch, sp
        \\ addi sp, sp, -256
        \\ sd zero, 0(sp)
        \\ sd x1, 8(sp)
        \\ sd x3, 24(sp)
        \\ sd x4, 32(sp)
        \\ sd x5, 40(sp)
        \\ sd x6, 48(sp)
        \\ sd x7, 56(sp)
        \\ sd x8, 64(sp)
        \\ sd x9, 72(sp)
        \\ sd x10, 80(sp)
        \\ sd x11, 88(sp)
        \\ sd x12, 96(sp)
        \\ sd x13, 104(sp)
        \\ sd x14, 112(sp)
        \\ sd x15, 120(sp)
        \\ sd x16, 128(sp)
        \\ sd x17, 136(sp)
        \\ sd x18, 144(sp)
        \\ sd x19, 152(sp)
        \\ sd x20, 160(sp)
        \\ sd x21, 168(sp)
        \\ sd x22, 176(sp)
        \\ sd x23, 184(sp)
        \\ sd x24, 192(sp)
        \\ sd x25, 200(sp)
        \\ sd x26, 208(sp)
        \\ sd x27, 216(sp)
        \\ sd x28, 224(sp)
        \\ sd x29, 232(sp)
        \\ sd x30, 240(sp)
        \\ sd x31, 248(sp)
        \\ csrr t0, mscratch
        \\ sd t0, 16(sp)
        \\ csrr t0, mhartid
        \\ la t1, trap_harts
        \\ slli t0, t0, 3
        \\ add t1, t1, t0
        \\ ld t0, 0(t1)
        \\ mv a0, t0
        \\ mv a1, sp
        \\ csrr a2, mcause
        \\ csrr a3, mepc
        \\ csrr a4, mcycle
        \\ csrr a5, minstret
        \\ call trapMain
        \\ addi sp, sp, 256
        \\ csrr t0, mhartid
        \\ la t1, trap_harts
        \\ slli t0, t0, 3
        \\ add t1, t1, t0
        \\ ld t0, 0(t1)
        \\ ld ra, 24(t0)
        \\ ld s0, 32(t0)
        \\ ld s1, 40(t0)
        \\ ld s2, 48(t0)
        \\ ld s3, 56(t0)
        \\ ld s4, 64(t0)
        \\ ld s5, 72(t0)
        \\ ld s6, 80(t0)
        \\ ld s7, 88(t0)
        \\ ld s8, 96(t0)
        \\ ld s9, 104(t0)
        \\ ld s10, 112(t0)
        \\ ld s11, 120(t0)
        \\ ld gp, 128(t0)
        \\ ld tp, 136(t0)
        \\ mret
    );
}

/// trapMain saves the trapped register file into `hart.current`, stops the
/// timer, dispatches a non-timer trap to `hart.handler`, and points `mret` back
/// at the kernel. It is `export`ed because the trap entry's asm calls it by
/// name.
///
/// A trap that arrived from machine mode (a device interrupt taken while the
/// kernel runs or idles) is different: the frame is the kernel's own, so it is
/// not copied into the user thread, and the return goes back to the interrupted
/// kernel instruction instead of `resume_pc`.
fn trapMain(hart: *Hart, frame: *[32]u64, cause: u64, epc: u64, cycle: u64, instret: u64) callconv(.c) void {
    const mstatus = asm volatile ("csrr %[v], mstatus"
        : [v] "=r" (-> u64),
    );
    if (((mstatus >> 11) & 3) == 3) {
        hart.cause = cause;
        hart.tval = asm volatile ("csrr %[v], mtval"
            : [v] "=r" (-> u64),
        );
        // A timer taken while the kernel runs must be disarmed here or it
        // re-fires immediately in machine mode.
        mtimecmp().* = ~@as(u64, 0);
        if (cause == software_irq) {
            // An inter-processor wake: clear the pending bit and go back to the
            // run loop, which rechecks the wake flag.
            setSoftwareInterrupt(hartId(), false);
        } else if (cause != timer_irq and hart.handler != 0) {
            const thread: *Thread = @ptrFromInt(hart.current);
            const handler: TrapHandler = @ptrFromInt(hart.handler);
            handler(hart, thread, cause, hart.tval);
        }
        // If the interrupt landed on a WFI in the kernel's idle path, resume
        // after it so the wake is not lost while the idle loop is still
        // waiting on the halted instruction.
        var ret_epc = epc;
        if (@as(*const u32, @ptrFromInt(ret_epc)).* == 0x10500073) ret_epc += 4;
        // Restore the interrupted kernel frame and resume it.
        asm volatile (
            \\ mv t6, %[f]
            \\ addi t0, t6, 256
            \\ csrw mscratch, t0
            \\ csrw mepc, %[e]
            \\ li t0, 0x1800
            \\ csrw mstatus, t0
            \\ ld ra, 8(t6)
            \\ ld sp, 16(t6)
            \\ ld gp, 24(t6)
            \\ ld tp, 32(t6)
            \\ ld t0, 40(t6)
            \\ ld t1, 48(t6)
            \\ ld t2, 56(t6)
            \\ ld s0, 64(t6)
            \\ ld s1, 72(t6)
            \\ ld a0, 80(t6)
            \\ ld a1, 88(t6)
            \\ ld a2, 96(t6)
            \\ ld a3, 104(t6)
            \\ ld a4, 112(t6)
            \\ ld a5, 120(t6)
            \\ ld a6, 128(t6)
            \\ ld a7, 136(t6)
            \\ ld s2, 144(t6)
            \\ ld s3, 152(t6)
            \\ ld s4, 160(t6)
            \\ ld s5, 168(t6)
            \\ ld s6, 176(t6)
            \\ ld s7, 184(t6)
            \\ ld s8, 192(t6)
            \\ ld s9, 200(t6)
            \\ ld s10, 208(t6)
            \\ ld s11, 216(t6)
            \\ ld t3, 224(t6)
            \\ ld t4, 232(t6)
            \\ ld t5, 240(t6)
            \\ ld t6, 248(t6)
            \\ mret
            :
            : [f] "r" (frame),
              [e] "r" (ret_epc),
            : .{ .memory = true });
        unreachable;
    }
    const thread: *Thread = @ptrFromInt(hart.current);
    thread.regs = frame.*;
    thread.pc = epc;
    thread.cycle = cycle;
    thread.instret = instret;
    hart.cause = cause;
    hart.tval = asm volatile ("csrr %[v], mtval"
        : [v] "=r" (-> u64),
    );
    mtimecmp().* = ~@as(u64, 0);
    if (cause != timer_irq and hart.handler != 0) {
        const handler: TrapHandler = @ptrFromInt(hart.handler);
        handler(hart, thread, cause, hart.tval);
    }
    // Return to machine mode at the instruction after `enterUser`'s call.
    asm volatile ("csrw mepc, %[pc]"
        :
        : [pc] "r" (hart.resume_pc),
    );
    asm volatile ("csrw mstatus, %[v]"
        :
        : [v] "r" (@as(u64, (3 << 11))),
    );
}

comptime {
    // The trap entry's asm calls `trapMain` by name, so it needs an external
    // symbol. Export it only on riscv64, so importing this file for its data
    // types (the emulator does) does not pull riscv64 instructions into a host
    // build.
    if (builtin.cpu.arch == .riscv64) @export(&trapMain, .{ .name = "trapMain" });
}

test "Space maps and unmaps a page" {
    const S = Space(.sv48);
    var space = S.init(std.testing.allocator);
    defer space.deinit();
    var page: S.Page = @splat(0);
    try space.mapPageAt(0x80000000, &page);
    try std.testing.expect(space.isMapped(0x80000000));
    const root = space.root.?;
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(root) % S.PAGE_BYTES);
    try space.unmapRegion(0x80000000, S.PAGE_BYTES);
    try std.testing.expect(!space.isMapped(0x80000000));
}
