//! arm64 is the AArch64 machine: the register file a thread keeps, the 4-level
//! page tables a `Space` walks, and the runtime an EL1 kernel drives to enter
//! user mode.
//!
//! Unlike riscv64 there is no separate machine mode: the kernel runs at EL1
//! with the MMU on, keeps its own mapping in TTBR1, and enters user mode at EL0
//! through TTBR0. A `Space` maps a real physical frame for each leaf, so
//! `loadPage` returns the frame's kernel address; the boot is responsible for
//! mapping the RAM the kernel touches at `kernel_vma`, which is what makes that
//! address dereferenceable.

const std = @import("std");
const builtin = @import("builtin");

/// kernel_vma is the offset from a physical address to the kernel's virtual
/// address for the same byte: 0 on the host, `KERNEL_VMA` in the booted kernel.
/// A `Space` stores the physical frame in every PTE and translates through it.
pub var kernel_vma: u64 = 0;

/// identity_base is the physical base of the RAM the boot maps, and the
/// `Space` mirrors as an identity block in every user root. The boot sets it.
pub var identity_base: u64 = 0x4000_0000;

/// kernel_link_vma is where the linker places the kernel's high half.
pub const kernel_link_vma: u64 = 0xffff_0000_0000_0000;

/// Thread is the AArch64 hart state: the 31 general registers, the stack
/// pointer, the program counter, the saved PSTATE, and the user thread pointer.
///
/// The field order is load-bearing: the exception entry reads it by fixed
/// offset, and the field names must not collide with the accessor methods
/// `sp`, `setSP`, `getPC`, `setPC`.
pub const Thread = extern struct {
    /// regs is x0..x30.
    regs: [31]u64 = @splat(0),
    /// sp_el0 is the user stack pointer.
    sp_el0: u64 = 0,
    /// pc is the program counter, saved in `elr_el1`.
    pc: u64 = 0,
    /// pstate is the saved PSTATE, saved in `spsr_el1`.
    pstate: u64 = 0,
    /// tpidr_el0 is the user thread pointer the TLS lives behind.
    tpidr_el0: u64 = 0,

    pub const nregs = 31;

    /// ecall_len is how far `incrPC` advances past a call trap. `svc` leaves
    /// `elr_el1` at the next instruction, so the kernel must not advance again.
    pub const ecall_len: u64 = 0;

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

    /// incrPC advances past the call trap. The arm64 `svc` instruction already
    /// leaves `elr_el1` at the next instruction, so this is a no-op; it exists
    /// so the kernel can be generic over the machine.
    pub fn incrPC(self: *Thread) void {
        self.pc += ecall_len;
    }

    /// ecallNo is the signed call number the trap carried: the count in `x8`.
    pub fn ecallNo(self: *const Thread) i64 {
        return @bitCast(self.regs[8]);
    }

    /// setEcallNo writes the signed call number the trap carries.
    pub fn setEcallNo(self: *Thread, v: i64) void {
        self.regs[8] = @bitCast(v);
    }

    /// arg is ecall argument `i`; the ABI puts the arguments in `x0`..`x5`.
    pub fn arg(self: *const Thread, i: usize) u64 {
        return self.regs[i];
    }

    /// setArg writes ecall argument `i`.
    pub fn setArg(self: *Thread, i: usize, v: u64) void {
        self.regs[i] = v;
    }

    /// ret is the value the ecall returns to the guest, in `x0`.
    pub fn ret(self: *const Thread) u64 {
        return self.regs[0];
    }

    /// setRet writes the value the ecall returns to the guest.
    pub fn setRet(self: *Thread, v: u64) void {
        self.regs[0] = v;
    }

    /// sp and setSP name the user stack pointer, which the ABI keeps in
    /// `sp_el0`.
    pub fn sp(self: *const Thread) u64 {
        return self.sp_el0;
    }

    pub fn setSP(self: *Thread, v: u64) void {
        self.sp_el0 = v;
    }

    /// setTLS installs the thread pointer the guest's TLS lives behind.
    pub fn setTLS(self: *Thread, v: u64) void {
        self.tpidr_el0 = v;
    }
};

/// UThread is the usermode-visible thread state. Every field of `Thread` is
/// EL0 architectural state: the general registers, `sp_el0`, `pc`, the saved
/// `pstate`, and the user thread pointer the TLS lives behind. The kernel's
/// own per-core state lives in `Hart`, so the usermode thread is the thread.
pub const UThread = Thread;

comptime {
    // The exception entry's asm pins every field's offset.
    std.debug.assert(@offsetOf(Thread, "regs") == 0);
    std.debug.assert(@offsetOf(Thread, "sp_el0") == 248);
    std.debug.assert(@offsetOf(Thread, "pc") == 256);
    std.debug.assert(@offsetOf(Thread, "pstate") == 264);
    std.debug.assert(@offsetOf(Thread, "tpidr_el0") == 272);
}

/// pte_log_bytes is the log2 of the page size a `Pte`'s output address counts.
pub const page_log_bytes = 12;

/// Pte is one AArch64 VMSAv8-64 stage-1 descriptor for the 4 KiB granule. Bits
/// 0-1 are valid/table, bits 2-4 the memory attribute index, bits 6-7 the
/// access permissions, bits 8-9 the shareability, bit 10 the access flag, bit
/// 11 the non-global bit, bits 12-47 the output address, and bits 53-54 the
/// privileged/unprivileged execute-never bits.
pub const Pte = packed struct(u64) {
    /// valid: the entry is present.
    valid: u1 = 0,
    /// table: 1 names a next-level table (levels 0-2), 0 a block or page.
    table: u1 = 0,
    /// attr_indx: the MAIR index selecting the memory attributes.
    attr_indx: u3 = 0,
    /// ns: non-secure.
    ns: u1 = 0,
    /// ap: AP[2:1], the access permissions.
    ap: u2 = 0,
    /// sh: shareability.
    sh: u2 = 0,
    /// af: access flag.
    af: u1 = 0,
    /// ng: not global.
    ng: u1 = 0,
    /// phys: the output address page number.
    phys: u36 = 0,
    /// reserved: bits 48-51, ignored for a 4 KiB granule.
    reserved: u4 = 0,
    /// contig: the contiguous hint.
    contig: u1 = 0,
    /// pxn: privileged execute never.
    pxn: u1 = 0,
    /// uxn: unprivileged execute never.
    uxn: u1 = 0,
    /// sw: bits 55-63, reserved for software.
    sw: u9 = 0,

    /// paddr is the page-aligned physical address the entry names.
    pub fn paddr(self: Pte) u64 {
        return @as(u64, self.phys) << page_log_bytes;
    }
};

comptime {
    // The point is the layout; pin every field's offset.
    std.debug.assert(@sizeOf(Pte) == 8);
    std.debug.assert(@bitOffsetOf(Pte, "valid") == 0);
    std.debug.assert(@bitOffsetOf(Pte, "table") == 1);
    std.debug.assert(@bitOffsetOf(Pte, "attr_indx") == 2);
    std.debug.assert(@bitOffsetOf(Pte, "ap") == 6);
    std.debug.assert(@bitOffsetOf(Pte, "sh") == 8);
    std.debug.assert(@bitOffsetOf(Pte, "af") == 10);
    std.debug.assert(@bitOffsetOf(Pte, "ng") == 11);
    std.debug.assert(@bitOffsetOf(Pte, "phys") == 12);
    std.debug.assert(@bitOffsetOf(Pte, "pxn") == 53);
    std.debug.assert(@bitOffsetOf(Pte, "uxn") == 54);
}

/// vpn_bits is the width of one page-table index.
pub const vpn_bits = 9;
/// pte_count is how many entries a page table holds.
pub const pte_count = 512;
const vpn_mask: u64 = pte_count - 1;

/// Table is one page table: 512 8-byte entries.
pub const Table = [pte_count]Pte;

/// va_bits is how many low virtual-address bits TTBR0 defines. The user space
/// is 39-bit; the kernel's TTBR1 side is a separate 48-bit mapping the boot
/// installs.
pub const va_bits = 48;
/// levels is how many page-table levels a TTBR0 walk visits.
pub const levels = 4;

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

/// Space is an AArch64 4-level page table. `root` is the top-level table a walk
/// starts from, or null before the first mapping; it is exactly the pointer a
/// `run` installs in TTBR0.
///
/// A `Space` maps memory, it never creates it: the pages come from the caller,
/// and the page tables themselves come from `alloc`. The PTE a mapping installs
/// names a real physical frame, so the table is one the hardware can walk.
pub const Space = struct {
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
    /// Root is the page-table root a `run` installs in TTBR0.
    pub const Root = Table;
    /// va_bits_value is how many low virtual-address bits a canonical address
    /// uses.
    pub const va_bits_value = va_bits;

    /// Entry is one raw 64-bit page-table word.
    pub const Entry = u64;
    /// EntryProt is the access a leaf entry grants.
    pub const EntryProt = struct { read: bool = false, write: bool = false, execute: bool = false };

    /// encodeLeaf builds a leaf entry naming physical page `phys`.
    pub fn encodeLeaf(phys: u64, prot: EntryProt) Entry {
        const pte: Pte = .{
            .valid = 1,
            // A 4 KiB level-3 page sets the table bit; the hardware tells a
            // page from a table by the level, not that bit, and bit[1]=0 at
            // level 3 is a reserved encoding.
            .table = 1,
            .attr_indx = normal_attr,
            .sh = 0b11,
            .ap = if (prot.write) ap_user_rw else 0b10,
            .af = 1,
            .ng = 1,
            .phys = @intCast(phys >> page_log_bytes),
            .pxn = 1,
            .uxn = @intFromBool(!prot.execute),
        };
        return @bitCast(pte);
    }
    /// encodeIndex builds an index entry naming the child table at `phys`.
    pub fn encodeIndex(phys: u64) Entry {
        const pte: Pte = .{ .valid = 1, .table = 1, .phys = @intCast(phys >> page_log_bytes) };
        return @bitCast(pte);
    }
    /// max_block_level is the highest level that may hold a block entry. The
    /// 4 KiB granule has 2 MiB (level 1) and 1 GiB (level 2) blocks.
    pub const max_block_level = 2;

    /// encodeBlock builds a block entry at `level` naming physical page `phys`,
    /// which must be aligned to the block's size.
    pub fn encodeBlock(phys: u64, level: u4, prot: EntryProt) Entry {
        _ = level;
        const pte: Pte = .{
            .valid = 1,
            .table = 0,
            .attr_indx = normal_attr,
            .sh = 0b11,
            .ap = if (prot.write) ap_user_rw else 0b10,
            .af = 1,
            .ng = 1,
            .phys = @intCast(phys >> page_log_bytes),
            .pxn = 1,
            .uxn = @intFromBool(!prot.execute),
        };
        return @bitCast(pte);
    }

    /// entryIsBlock reports whether a present entry at `level` is a block
    /// (level > 0) rather than a pointer to a lower table.
    pub fn entryIsBlock(e: Entry, level: u4) bool {
        if (level == 0) return true;
        return @as(Pte, @bitCast(e)).table == 0;
    }

    /// entryPresent reports whether `e` names anything.
    pub fn entryPresent(e: Entry) bool {
        return @as(Pte, @bitCast(e)).valid == 1;
    }
    /// entryPaddr is the physical page `e` names.
    pub fn entryPaddr(e: Entry) u64 {
        return @as(Pte, @bitCast(e)).paddr();
    }
    /// entryProt is the access a leaf entry grants.
    pub fn entryProt(e: Entry) EntryProt {
        const pte: Pte = @bitCast(e);
        return .{ .read = true, .write = pte.ap == ap_user_rw or pte.ap == 0b11, .execute = pte.uxn == 0 };
    }

    /// Region names a page-aligned span of the virtual address space: a base
    /// page number and a page count. It is a single 64-bit word, so `mount`
    /// and `unmount` pass one around without the Space keeping a registry of
    /// mount extents.
    pub const Region = packed struct(u64) {
        /// base is the first page number: the address shifted down by the page
        /// shift.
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
    /// first mapping.
    root: ?*Table = null,
    /// alloc backs the page tables. It is an arena because unmapping never
    /// frees a table a later mapping could need again.
    alloc: ?std.heap.ArenaAllocator = null,
    /// external marks a space whose page tables are caller-provided; the
    /// kernel never allocates tables for it.
    external: bool = false,

    const Self = @This();

    /// radix_levels is the number of radix levels in the page table.
    pub const radix_levels = 4;

    /// isKernelEntry reports whether an entry is a kernel-injected mapping
    /// rather than a user mapping. The post-boot root identity-maps RAM at
    /// `identity_base` with a 1 GiB block whose AP and nG bits are zero.
    pub fn isKernelEntry(level: u4, va: u64, e: Entry) bool {
        if ((va >> 47) != 0) return true;
        if (level == 2) {
            const pte: Pte = @bitCast(e);
            if (pte.valid == 1 and pte.table == 0 and pte.ng == 0 and pte.ap == 0 and
                (@as(u64, @intCast(pte.phys)) << page_log_bytes) == identity_base)
            {
                return true;
            }
        }
        return false;
    }

    /// normal is the MAIR attribute a page mapping installs: index 0, normal
    /// write-back memory.
    const normal_attr = 0;
    /// device is the MAIR attribute a device mapping installs: index 1,
    /// Device-nGnRnE.
    const device_attr = 1;
    /// ap_user_rw is AP[2:1] = 0b01: EL1 read/write, EL0 read/write.
    const ap_user_rw = 0b01;

    /// init returns an empty space whose page tables come from `a`.
    pub fn init(a: std.mem.Allocator) Self {
        return .{ .alloc = std.heap.ArenaAllocator.init(a) };
    }

    /// initRoot returns a space rooted at the caller-provided table at
    /// `root_kva`. The kernel never allocates tables for it.
    pub fn initRoot(root_kva: u64, a: std.mem.Allocator) Self {
        const t: *Table = @ptrFromInt(root_kva);
        // Some kernel paths dereference a resolved physical at its own low
        // address while a guest root is active, so the external tree needs the
        // kernel RAM identity block. It must not clobber the caller's tree: if
        // the caller already built the level-2 table at index 0, add the
        // identity block into it rather than replacing it.
        const l0i = vpn(identity_base, levels - 1);
        const l1i = vpn(identity_base, levels - 2);
        var l1: *Table = undefined;
        if (t[l0i].valid == 1 and t[l0i].table == 1) {
            l1 = @ptrFromInt(t[l0i].paddr() + kernel_vma);
        } else {
            const bytes = a.alignedAlloc(u8, .fromByteUnits(PAGE_BYTES), PAGE_BYTES) catch
                return .{ .root = t, .external = true };
            l1 = @ptrCast(@alignCast(bytes.ptr));
            l1.* = std.mem.zeroes(Table);
            t[l0i] = .{
                .valid = 1,
                .table = 1,
                .phys = @intCast((@intFromPtr(l1) - kernel_vma) >> page_log_bytes),
            };
        }
        if (l1[l1i].valid == 0) {
            l1[l1i] = .{
                .valid = 1,
                .table = 0,
                .attr_indx = normal_attr,
                .sh = 0b11,
                .af = 1,
                .phys = @intCast(identity_base >> page_log_bytes),
            };
        }
        return .{ .root = t, .external = true, .alloc = std.heap.ArenaAllocator.init(a) };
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

    /// mapPageAt maps the caller-owned `page` at the page containing `addr`.
    /// The page must stay alive while it is mapped. An existing mapping is
    /// replaced.
    pub fn mapPageAt(self: *Self, addr: Addr, page: *const Page) Error!void {
        return self.mapPhysPageAt(addr, @intFromPtr(page) - kernel_vma);
    }

    /// mapPhysPageAt maps the physical frame `phys` at the page containing
    /// `addr`. The boot uses it for device memory, whose physical address is
    /// not a kernel pointer plus `kernel_vma`.
    pub fn mapPhysPageAt(self: *Self, addr: Addr, phys: u64) Error!void {
        const table = try self.walkTable(addr);
        // A 4 KiB level-3 page descriptor sets the table bit too; the hardware
        // distinguishes a page from a table by the level, not that bit.
        table[vpn(addr, 0)] = .{
            .valid = 1,
            .table = 1,
            .attr_indx = normal_attr,
            .ap = ap_user_rw,
            .sh = 0b11,
            .af = 1,
            .ng = 1,
            .uxn = 0,
            .phys = @intCast(phys >> page_log_bytes),
        };
    }

    /// mapPagesAt maps a caller-owned run of pages starting at `addr`.
    pub fn mapPagesAt(self: *Self, addr: Addr, pages: []Page) Error!void {
        for (pages, 0..) |*page, i| {
            try self.mapPageAt(addr + i * PAGE_BYTES, page);
        }
    }

    /// mount maps `bytes` of memory starting at the hardware address `hw` at
    /// the virtual address `at`. `hw` may be a kernel high-half pointer (the
    /// pool) or a physical device address; the kernel dereferences frames
    /// through TTBR1, so a raw physical is already the right address. A range
    /// that is already mapped is refused.
    pub fn mount(self: *Self, at: Addr, hw: u64, bytes: u64) Error!void {
        const count = bytes >> PAGE_LOG_BYTES;
        const reg = try Region.init(at, count);
        var p = reg.start();
        while (p < reg.end()) : (p += PAGE_BYTES) {
            if (self.isMapped(p)) return error.PageAlreadyMapped;
        }
        const phys_base = if (hw >= kernel_vma) hw - kernel_vma else hw;
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            try self.mapPhysPageAt(reg.start() + i * PAGE_BYTES, phys_base + i * PAGE_BYTES);
        }
    }

    /// unmount drops the mappings for `[at, at + len)`. The key is the virtual
    /// address, not a hardware one; a region with nothing mapped is
    /// `NotMounted`.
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

    /// resolve returns the physical address of the guest word at `va`. The
    /// user root identity-maps the kernel's RAM (see `rootTable`), so the
    /// kernel can dereference it directly while a guest root is active.
    pub fn resolve(self: *Self, va: Addr) Error!u64 {
        const mask = PAGE_BYTES - 1;
        const phys = try self.physPage(va & ~mask);
        return phys + (va & mask);
    }

    /// unmapAll drops every mapping at once: the root is forgotten, so every
    /// address faults and the next mapping starts a fresh tree. The host pages
    /// behind the mappings are caller-owned and are not freed.
    pub fn unmapAll(self: *Self) void {
        self.root = null;
    }

    /// forEachPage visits every leaf page mapped in this space, calling
    /// `visit(ctx, addr, paddr)` for each. It walks the page table the space
    /// already holds, so a destroyed environment can drop its page references
    /// without a parallel mount list.
    pub fn forEachPage(self: *Self, ctx: anytype, comptime visit: fn (@TypeOf(ctx), Addr, u64) void) void {
        const root = self.root orelse return;
        self.walkPages(root, levels - 1, 0, ctx, visit);
    }

    /// forEachTable calls `visit(ctx, hw, level)` for every intermediate
    /// page-table page below the root, reporting its hardware address and
    /// radix level.
    pub fn forEachTable(self: *Self, ctx: anytype, comptime visit: fn (@TypeOf(ctx), u64, u4) void) void {
        const root = self.root orelse return;
        self.walkTables(root, levels - 1, ctx, visit);
    }

    fn walkTables(self: *Self, table: *const Table, level: usize, ctx: anytype, comptime visit: fn (@TypeOf(ctx), u64, u4) void) void {
        if (level == 0) return;
        for (table, 0..) |pte, i| {
            if (level == levels - 1 and i >= 256) continue;
            if (pte.valid == 0 or pte.table == 0) continue;
            const phys = pte.paddr();
            visit(ctx, phys, @intCast(level - 1));
            self.walkTables(@ptrFromInt(phys + kernel_vma), level - 1, ctx, visit);
        }
    }

    /// walkPages visits the leaf entries of `table`, which covers virtual
    /// addresses starting at `base` at page-table `level`.
    fn walkPages(self: *Self, table: *const Table, level: usize, base: Addr, ctx: anytype, comptime visit: fn (@TypeOf(ctx), Addr, u64) void) void {
        for (table, 0..) |pte, i| {
            if (pte.valid == 0) continue;
            const shift: u6 = @intCast(page_log_bytes + vpn_bits * level);
            const addr = base + (@as(Addr, i) << shift);
            if (level == 0) {
                visit(ctx, addr, pte.paddr());
            } else if (pte.table == 1) {
                // A block (the kernel identity mapping) is not a table.
                self.walkPages(@ptrFromInt(pte.paddr() + kernel_vma), level - 1, addr, ctx, visit);
            }
        }
    }

    /// loadPage returns the already-mapped page containing `addr`.
    pub fn loadPage(self: *Self, addr: Addr) Error!*Page {
        const pte = try self.walk(addr);
        return @ptrFromInt(pte.paddr() + kernel_vma);
    }

    /// physPage returns the physical frame containing `addr`, for a caller
    /// that needs an address a capability can name.
    pub fn physPage(self: *Self, addr: Addr) Error!u64 {
        const pte = try self.walk(addr);
        return pte.paddr();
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
        var level: usize = levels - 1;
        while (level > 0) : (level -= 1) {
            const pte = &table[vpn(addr, level)];
            if (pte.valid == 0 or pte.table == 0) return error.PageNotMapped;
            table = @ptrFromInt(pte.paddr() + kernel_vma);
        }
        const pte = &table[vpn(addr, 0)];
        if (pte.valid == 0) return error.PageNotMapped;
        return pte;
    }

    /// walkTable returns the level-0 table covering `addr`, allocating the
    /// missing levels.
    fn walkTable(self: *Self, addr: u64) !*Table {
        if (addr >> va_bits != 0) return error.BadAddress;
        var table = try self.rootTable();
        var level: usize = levels - 1;
        while (level > 0) : (level -= 1) {
            const pte = &table[vpn(addr, level)];
            if (pte.valid == 0) {
                const next = try self.newTable();
                pte.* = .{ .valid = 1, .table = 1, .phys = @intCast((@intFromPtr(next) - kernel_vma) >> page_log_bytes) };
            } else if (pte.table == 0) {
                // A block already covers this range (the kernel identity map).
                return error.PageAlreadyMapped;
            }
            table = @ptrFromInt(pte.paddr() + kernel_vma);
        }
        return table;
    }

    /// rootTable returns the root, allocating and zeroing one on first use. It
    /// copies the kernel RAM's identity mapping into the new root, so the
    /// physical addresses `resolve` returns stay dereferenceable while a guest
    /// root is active on this core.
    fn rootTable(self: *Self) !*Table {
        return self.root orelse blk: {
            const t = try self.newTable();
            // The boot maps RAM at `identity_base` with a 1 GiB block. Mirror
            // it in the L1 table under the root so the physical addresses
            // `resolve` returns stay dereferenceable while a guest root is
            // active. Only the booted RAM range (the first GiB above 1 GiB) is
            // covered; guests never map there.
            const l1 = try self.newTable();
            const l0i = vpn(identity_base, levels - 1);
            t[l0i] = .{
                .valid = 1,
                .table = 1,
                .phys = @intCast((@intFromPtr(l1) - kernel_vma) >> page_log_bytes),
            };
            const l1i = vpn(identity_base, levels - 2);
            l1[l1i] = .{
                .valid = 1,
                .table = 0,
                .attr_indx = normal_attr,
                .sh = 0b11,
                .af = 1,
                .phys = @intCast(identity_base >> page_log_bytes),
            };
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

// ---------------------------------------------------------------------------
// EL1 kernel runtime
//
// Everything above defines the AArch64 machine's *state*: the register file,
// the page-table format, and a `Space`. Everything below defines the *runtime*
// an EL1 kernel drives to enter EL0: the exception vector, the user entry, the
// per-hart bookkeeping, and the resume path. None of it is kernel policy: every
// AArch64 kernel would write the same code, so it lives here rather than in the
// kernel.
// ---------------------------------------------------------------------------

/// svc_ec is the ESR_EL1 exception class for an `svc` taken from AArch64.
const svc_ec: u64 = 0x15;

/// ecall_cause is the cause the trap path reports for a user `svc`.
pub const ecall_cause: u64 = svc_ec;
/// counter_cause is not a trap arm64 takes: the generic timer's `cntvct_el0` is
/// readable from EL0 when the kernel enables it, so the kernel never emulates a
/// counter read.
pub const counter_cause: u64 = std.math.maxInt(u64);

// ---- external interrupts (GICv2) ------------------------------------------

/// interrupt_cause is the sentinel `cause` the IRQ vector hands the kernel.
/// An asynchronous IRQ has no meaningful `esr_el1`, so the vector does not try
/// to decode one: the kernel only needs to know it was an interrupt.
pub const interrupt_cause: u64 = std.math.maxInt(u64) - 1;

/// isInterrupt reports whether a trap cause is the IRQ sentinel.
pub fn isInterrupt(cause: u64) bool {
    return cause == interrupt_cause;
}

/// gicd_base and gicc_base are the QEMU `virt` GICv2 distributor and CPU
/// interface (the device tree advertises `arm,cortex-a15-gic`). The kernel runs
/// at EL1 with its RAM and devices in the high half, so a device is reached at
/// `kernel_link_vma + physical`.
const gicd_base: usize = @intCast(kernel_link_vma + 0x0800_0000);
const gicc_base: usize = @intCast(kernel_link_vma + 0x0801_0000);

inline fn gicd(off: usize) *volatile u32 {
    return @ptrFromInt(gicd_base + off);
}

inline fn gicc(off: usize) *volatile u32 {
    return @ptrFromInt(gicc_base + off);
}

/// irq_base is the first SPI number the `virt` machine wires to virtio-mmio.
/// The INTID the GIC uses is the SPI number plus 32.
pub const irq_base: u32 = 16;

/// irqInit enables the distributor and this hart's CPU interface. The boot
/// calls it once per hart before enabling any line.
pub fn irqInit() void {
    gicd(0x000).* = 1; // GICD_CTLR: enable group 1
    gicc(0x0000).* = 1; // GICC_CTLR: enable group 1
    gicc(0x0004).* = 0xff; // GICC_PMR: let every priority through
}

/// irqEnable unmasks `irq` (an SPI number) and routes it to `core`. GICv2's
/// target register is byte-per-INTID and only the first eight bits name harts,
/// so a core past 8 falls back to hart 0.
pub fn irqEnable(core: u32, irq: u32) void {
    const intid = irq + 32;
    const prio: *volatile u8 = @ptrFromInt(gicd_base + 0x400 + intid);
    prio.* = 0xa0;
    const target_bit = if (core < 8) @as(u8, 1) << @intCast(core) else @as(u8, 1);
    const target: *volatile u8 = @ptrFromInt(gicd_base + 0x800 + intid);
    target.* = target_bit;
    gicd(0x100 + 4 * (intid / 32)).* |= @as(u32, 1) << @intCast(intid % 32);
}

/// interruptClaim takes the pending interrupt's SPI number, or null when the
/// GIC reports a spurious one. The caller must `interruptComplete` it.
pub fn interruptClaim(core: u32) ?u32 {
    _ = core;
    const iar = gicc(0x000c).*;
    const intid = iar & 0x3ff;
    if (intid >= 1020) return null;
    return intid - 32;
}

/// interruptComplete acknowledges the interrupt to the GIC.
pub fn interruptComplete(core: u32, irq: u32) void {
    _ = core;
    gicc(0x0010).* = irq + 32;
}

/// interruptMask masks or unmasks `irq`.
pub fn interruptMask(core: u32, irq: u32, masked: bool) void {
    _ = core;
    const intid = irq + 32;
    const reg: *volatile u32 = @ptrFromInt(gicd_base + (if (masked) @as(usize, 0x180) else 0x100) + 4 * (intid / 32));
    reg.* = @as(u32, 1) << @intCast(intid % 32);
}

/// emulateCounter always returns false on arm64: there is no counter trap to
/// handle.
pub fn emulateCounter(thread: *Thread, tval: u64) bool {
    _ = thread;
    _ = tval;
    return false;
}

/// setEntry points `thread` at `entry` with `sp` and the boot handoff
/// registers: `x0` points at the `InitConfig`, `x1` at the scenario virtual
/// address, and `x2` at the scenario size.
pub fn setEntry(thread: *Thread, entry: u64, sp: u64, config: u64, scenario_va: u64, scenario_max: u64) void {
    thread.pc = entry;
    thread.sp_el0 = sp;
    thread.regs[0] = config;
    thread.regs[1] = scenario_va;
    thread.regs[2] = scenario_max;
}

/// TrapHandler handles a non-timer trap: an `svc`, a page fault, and so on. It
/// runs at EL1 with the trapped thread already saved in `hart.current`.
pub const TrapHandler = *const fn (hart: *Hart, thread: *Thread, cause: u64, tval: u64) void;

/// max_harts bounds the per-hart scratch table. The boot must not start more.
pub const max_harts = 8;

/// Hart is the per-core state the trap path needs. The field order is
/// load-bearing: the naked entry and resume stubs read it by fixed offset.
pub const Hart = extern struct {
    /// kernel_sp is the EL1 stack pointer to restore on resume.
    kernel_sp: u64 = 0,
    /// resume_pc is the kernel address the slice trap returns to: the return
    /// address of the call into `arm64_enter`.
    resume_pc: u64 = 0,
    /// user_ttbr0 is the TTBR0 value to install before entering user mode.
    user_ttbr0: u64 = 0,
    /// current is the address of the running `Thread`.
    current: usize = 0,
    /// handler is the non-timer trap handler, or 0 for none.
    handler: usize = 0,
    /// cause and tval are the last trap's exception class and fault address.
    cause: u64 = 0,
    tval: u64 = 0,
    /// kregs parks x19..x30 across a guest run.
    kregs: [12]u64 = @splat(0),
};

comptime {
    std.debug.assert(@offsetOf(Hart, "kernel_sp") == 0);
    std.debug.assert(@offsetOf(Hart, "resume_pc") == 8);
    std.debug.assert(@offsetOf(Hart, "user_ttbr0") == 16);
    std.debug.assert(@offsetOf(Hart, "current") == 24);
    std.debug.assert(@offsetOf(Hart, "handler") == 32);
    std.debug.assert(@offsetOf(Hart, "cause") == 40);
    std.debug.assert(@offsetOf(Hart, "tval") == 48);
    std.debug.assert(@offsetOf(Hart, "kregs") == 56);
}

/// install programs the per-hart, run-once machine state: the exception vector,
/// the per-hart scratch pointer, and FP/SIMD access from EL1 and EL0. The boot
/// has already installed the kernel's page tables in TTBR1.
pub fn install(hart: *Hart, handler: ?TrapHandler) void {
    kernel_vma = kernel_link_vma;
    hart.handler = if (handler) |h| @intFromPtr(h) else 0;
    asm volatile ("msr tpidr_el1, %[v]"
        :
        : [v] "r" (@intFromPtr(hart)),
        : .{ .memory = true });
    asm volatile ("msr vbar_el1, %[v]"
        :
        : [v] "r" (@intFromPtr(&exceptionVectors)),
        : .{ .memory = true });
    // CPACR_EL1.FPEN = 0b11: do not trap FP/SIMD at EL0 or EL1.
    asm volatile ("msr cpacr_el1, %[v]"
        :
        : [v] "r" (@as(u64, 3) << 20),
        : .{ .memory = true });
    asm volatile ("isb" ::: .{ .memory = true });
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

/// invalidateRange invalidates the whole TLB on arm64.
pub fn invalidateRange(va: u64, len: u64) void {
    _ = va;
    _ = len;
    asm volatile ("dsb ishst\n\ttlbi vmalle1\n\tdsb ish\n\tisb" ::: .{ .memory = true });
}

/// flushTlb invalidates every non-global translation.
pub fn flushTlb() void {
    asm volatile ("dsb ishst\n\ttlbi vmalle1\n\tdsb ish\n\tisb" ::: .{ .memory = true });
}

/// run enters `thread` at EL0 with the page table `space`, and returns when the
/// guest traps. The `max_cycles` budget is cooperative on this machine: there
/// is no preemption timer, so a slice ends at the guest's next trap.
pub fn run(hart: *Hart, thread: *Thread, space: anytype) void {
    hart.current = @intFromPtr(thread);
    const root_phys: u64 = if (space.root) |root| @intFromPtr(root) - kernel_vma else 0;
    hart.user_ttbr0 = root_phys;
    asm volatile ("msr ttbr0_el1, %[v]"
        :
        : [v] "r" (root_phys),
        : .{ .memory = true });
    asm volatile ("dsb ish" ::: .{ .memory = true });
    asm volatile ("tlbi vmalle1is" ::: .{ .memory = true });
    asm volatile ("ic ialluis" ::: .{ .memory = true });
    asm volatile ("dsb ish" ::: .{ .memory = true });
    asm volatile ("isb" ::: .{ .memory = true });

    // Call the naked entry. Zig refuses to call a `callconv(.naked)` function
    // directly, and the entry replaces the whole register file, so every
    // caller-saved register is declared clobbered.
    asm volatile ("blr %[f]"
        :
        : [f] "r" (@intFromPtr(&arm64_enter)),
        : .{
          .memory = true,
          .x0 = true,
          .x1 = true,
          .x2 = true,
          .x3 = true,
          .x4 = true,
          .x5 = true,
          .x6 = true,
          .x7 = true,
          .x8 = true,
          .x9 = true,
          .x10 = true,
          .x11 = true,
          .x12 = true,
          .x13 = true,
          .x14 = true,
          .x15 = true,
          .x16 = true,
          .x17 = true,
          .x18 = true,
        });
}

/// arm64_enter parks the kernel's callee-saved registers and return address in
/// the Hart, installs the user registers and `sp_el0`, and `eret`s to EL0. It
/// is naked and never returns to its caller; the trap path resumes the kernel
/// through `arm64_resume`.
fn arm64_enter() callconv(.naked) void {
    asm volatile (
        \\ mrs x9, tpidr_el1
        \\ str x30, [x9, #8]
        \\ mov x10, sp
        \\ str x10, [x9, #0]
        \\ stp x19, x20, [x9, #56]
        \\ stp x21, x22, [x9, #72]
        \\ stp x23, x24, [x9, #88]
        \\ stp x25, x26, [x9, #104]
        \\ stp x27, x28, [x9, #120]
        \\ stp x29, x30, [x9, #136]
        \\ ldr x9, [x9, #24]
        \\ ldr x10, [x9, #248]
        \\ msr sp_el0, x10
        \\ ldr x10, [x9, #256]
        \\ msr elr_el1, x10
        \\ ldr x10, [x9, #264]
        \\ msr spsr_el1, x10
        \\ ldr x10, [x9, #272]
        \\ msr tpidr_el0, x10
        \\ ldp x0, x1, [x9, #0]
        \\ ldp x2, x3, [x9, #16]
        \\ ldp x4, x5, [x9, #32]
        \\ ldp x6, x7, [x9, #48]
        \\ ldr x8, [x9, #64]
        \\ ldr x10, [x9, #80]
        \\ ldp x11, x12, [x9, #88]
        \\ ldp x13, x14, [x9, #104]
        \\ ldp x15, x16, [x9, #120]
        \\ ldp x17, x18, [x9, #136]
        \\ ldp x19, x20, [x9, #152]
        \\ ldp x21, x22, [x9, #168]
        \\ ldp x23, x24, [x9, #184]
        \\ ldp x25, x26, [x9, #200]
        \\ ldp x27, x28, [x9, #216]
        \\ ldp x29, x30, [x9, #232]
        \\ ldr x9, [x9, #72]
        \\ eret
    );
}

/// exceptionVectors is the EL1 exception vector table plus the common entry for
/// a trap from EL0. It saves the trapped register file on the kernel stack,
/// hands it to `trapMain`, and never returns to the trapped program directly:
/// `trapMain` resumes the kernel through `arm64_resume`.
fn exceptionVectors() align(2048) callconv(.naked) void {
    asm volatile (
        \\.align 11
        \\ b el1_halt
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\ b trap_entry
        \\ .align 7
        \\ b irq_entry
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\ b el1_halt
        \\ .align 7
        \\trap_entry:
        \\ sub sp, sp, #288
        \\ stp x0, x1, [sp, #0]
        \\ stp x2, x3, [sp, #16]
        \\ stp x4, x5, [sp, #32]
        \\ stp x6, x7, [sp, #48]
        \\ stp x8, x9, [sp, #64]
        \\ stp x10, x11, [sp, #80]
        \\ stp x12, x13, [sp, #96]
        \\ stp x14, x15, [sp, #112]
        \\ stp x16, x17, [sp, #128]
        \\ stp x18, x19, [sp, #144]
        \\ stp x20, x21, [sp, #160]
        \\ stp x22, x23, [sp, #176]
        \\ stp x24, x25, [sp, #192]
        \\ stp x26, x27, [sp, #208]
        \\ stp x28, x29, [sp, #224]
        \\ str x30, [sp, #240]
        \\ mrs x0, sp_el0
        \\ str x0, [sp, #248]
        \\ mrs x0, elr_el1
        \\ str x0, [sp, #256]
        \\ mrs x0, spsr_el1
        \\ str x0, [sp, #264]
        \\ mrs x0, tpidr_el0
        \\ str x0, [sp, #272]
        \\ mov x0, sp
        \\ mrs x1, esr_el1
        \\ mrs x2, far_el1
        \\ bl trapMain
        \\irq_entry:
        \\ sub sp, sp, #288
        \\ stp x0, x1, [sp, #0]
        \\ stp x2, x3, [sp, #16]
        \\ stp x4, x5, [sp, #32]
        \\ stp x6, x7, [sp, #48]
        \\ stp x8, x9, [sp, #64]
        \\ stp x10, x11, [sp, #80]
        \\ stp x12, x13, [sp, #96]
        \\ stp x14, x15, [sp, #112]
        \\ stp x16, x17, [sp, #128]
        \\ stp x18, x19, [sp, #144]
        \\ stp x20, x21, [sp, #160]
        \\ stp x22, x23, [sp, #176]
        \\ stp x24, x25, [sp, #192]
        \\ stp x26, x27, [sp, #208]
        \\ stp x28, x29, [sp, #224]
        \\ str x30, [sp, #240]
        \\ mrs x0, sp_el0
        \\ str x0, [sp, #248]
        \\ mrs x0, elr_el1
        \\ str x0, [sp, #256]
        \\ mrs x0, spsr_el1
        \\ str x0, [sp, #264]
        \\ mrs x0, tpidr_el0
        \\ str x0, [sp, #272]
        \\ mov x0, sp
        \\ bl irqMain
        \\el1_halt:
        \\ wfe
        \\ b el1_halt
    );
}

/// trapMain copies the trap frame into the running Thread, invokes the handler,
/// and returns to the kernel. The naked entry calls it by name.
fn trapMain(frame: *const Thread, esr: u64, far: u64) callconv(.c) noreturn {
    const hart: *Hart = @ptrFromInt(asm volatile ("mrs %[v], tpidr_el1"
        : [v] "=r" (-> u64),
    ));
    const thread: *Thread = @ptrFromInt(hart.current);
    thread.* = frame.*;
    hart.cause = esr;
    hart.tval = far;
    const ec: u64 = (esr >> 26) & 0x3f;
    const cause: u64 = if (ec == svc_ec) ecall_cause else ec;
    if (hart.handler != 0) {
        const handler: TrapHandler = @ptrFromInt(hart.handler);
        handler(hart, thread, cause, far);
    }
    asm volatile ("br %[f]"
        :
        : [f] "r" (@intFromPtr(&arm64_resume)),
        : .{ .memory = true });
    unreachable;
}

/// irqMain is `trapMain` for an asynchronous interrupt: an IRQ has no useful
/// `esr_el1`, so it reports the sentinel cause and lets the kernel claim the
/// line. It runs at EL1 with the trapped thread saved in `hart.current`, and
/// resumes the kernel through `arm64_resume`.
fn irqMain(frame: *const Thread) callconv(.c) noreturn {
    const hart: *Hart = @ptrFromInt(asm volatile ("mrs %[v], tpidr_el1"
        : [v] "=r" (-> u64),
    ));
    const thread: *Thread = @ptrFromInt(hart.current);
    thread.* = frame.*;
    hart.cause = interrupt_cause;
    hart.tval = 0;
    if (hart.handler != 0) {
        const handler: TrapHandler = @ptrFromInt(hart.handler);
        handler(hart, thread, interrupt_cause, 0);
    }
    asm volatile ("br %[f]"
        :
        : [f] "r" (@intFromPtr(&arm64_resume)),
        : .{ .memory = true });
    unreachable;
}

/// arm64_resume restores the kernel context parked by `arm64_enter` and returns
/// into `run`.
fn arm64_resume() callconv(.naked) noreturn {
    asm volatile (
        \\ mrs x9, tpidr_el1
        \\ ldr x30, [x9, #8]
        \\ ldp x19, x20, [x9, #56]
        \\ ldp x21, x22, [x9, #72]
        \\ ldp x23, x24, [x9, #88]
        \\ ldp x25, x26, [x9, #104]
        \\ ldp x27, x28, [x9, #120]
        \\ ldr x29, [x9, #136]
        \\ ldr x10, [x9, #0]
        \\ mov sp, x10
        \\ ret
    );
}

comptime {
    // The naked entry and trap path call `trapMain` by name, so it needs an
    // external symbol. Export it only on arm64, so importing this file for its
    // data types on another host does not pull the AArch64 runtime in.
    if (builtin.cpu.arch == .aarch64) {
        @export(&trapMain, .{ .name = "trapMain" });
        @export(&irqMain, .{ .name = "irqMain" });
    }
}

test "Space maps and unmaps a page" {
    var space = Space.init(std.testing.allocator);
    defer space.deinit();
    var page: Space.Page = @splat(0);
    try space.mapPageAt(0x80000000, &page);
    try std.testing.expect(space.isMapped(0x80000000));
    const root = space.root.?;
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(root) % Space.PAGE_BYTES);
    try space.unmapRegion(0x80000000, Space.PAGE_BYTES);
    try std.testing.expect(!space.isMapped(0x80000000));
}
