//! amd64 is the x86-64 machine: the register file a thread keeps, the 4-level
//! page tables a `Space` walks, and the runtime a long-mode kernel drives to
//! enter user mode.
//!
//! Unlike riscv64, there is no machine mode: long mode mandates paging, so the
//! kernel runs in ring 0 with its own page tables and enters user mode in ring
//! 3. A `Space` maps a real physical frame for each leaf, so `loadPage` returns
//! the frame's address; the boot is responsible for identity-mapping the RAM
//! the kernel touches, which is what makes that address dereferenceable.

const std = @import("std");
const builtin = @import("builtin");

/// kernel_base is the offset from a physical address to the kernel's virtual
/// address for the same byte: 0 on the host, `KERNEL_VMA` in the booted kernel.
/// A `Space` stores the physical frame in every PTE and translates through it.
pub var kernel_base: u64 = 0;

/// kernel_vma is where the linker places the kernel's high half.
pub const kernel_vma: u64 = 0xffffffff80000000;

/// direct_split is where KERNEL_VMA's contiguous high alias stops: it leaves
/// only 2 GiB below the top of the address space. The boot page tables map
/// physical 2..3 GiB at high_phys2_base, a free PDPT slot just below
/// KERNEL_VMA, and physical 4..6 GiB at high_phys4_base above QEMU pc's
/// 3..4 GiB PCI hole.
pub const direct_split: u64 = 2 << 30;
pub const direct_phys_end: u64 = 3 << 30;
pub const high_phys2_base: u64 = kernel_vma - (2 << 30);
/// QEMU pc places RAM above its 3..4 GiB PCI hole starting at 4 GiB. The boot
/// maps physical 4..6 GiB at the base of the PML4[511] region.
pub const high_phys4_base: u64 = 0xffffff8000000000;
pub const high_phys4_start: u64 = 4 << 30;
pub const high_phys4_end: u64 = 6 << 30;

/// kernelPtrFromPhys maps a physical address to the kernel's linear alias for
/// the same bytes. On the host kernel_base is zero, so it is the identity.
pub fn kernelPtrFromPhys(phys: u64) u64 {
    if (kernel_base == 0) return phys;
    if (phys >= direct_split and phys < direct_phys_end) return high_phys2_base + (phys - direct_split);
    if (phys >= high_phys4_start and phys < high_phys4_end) return high_phys4_base + (phys - high_phys4_start);
    return phys + kernel_base;
}

/// physFromKernelPtr is the inverse of kernelPtrFromPhys.
pub fn physFromKernelPtr(va: u64) u64 {
    if (kernel_base == 0) return va;
    if (va >= high_phys4_base and va < high_phys4_base + (high_phys4_end - high_phys4_start)) return high_phys4_start + (va - high_phys4_base);
    if (va >= high_phys2_base and va < kernel_vma) return direct_split + (va - high_phys2_base);
    return va - kernel_base;
}

/// kernel_root is the kernel's own top-level table, published by the boot. A
/// `Space` copies its high-half entries so the kernel stays mapped while a
/// guest CR3 is active. It is null on the host.
pub var kernel_root: ?*Table = null;

/// setKernelBase publishes the kernel's virtual-to-physical offset.
pub fn setKernelBase(base: u64) void {
    kernel_base = base;
}

/// setKernelRoot publishes the kernel's top-level table.
pub fn setKernelRoot(root: *Table) void {
    kernel_root = root;
}

/// Thread is the x86-64 hart state: rip, rflags, and the 16 general-purpose
/// registers.
pub const Thread = extern struct {
    rip: u64 = 0,
    rflags: u64 = 2,
    /// regs is rax, rcx, rdx, rbx, rsp, rbp, rsi, rdi, r8..r15.
    regs: [16]u64 = @splat(0),
    /// fs_base is the IA32_FS_BASE the guest's TLS lives behind. It is kept
    /// after `regs` so the entry stubs' fixed offsets do not move.
    fs_base: u64 = 0,
    /// xmm holds XMM0..XMM15 (two u64 words each), saved across traps and
    /// environment switches. The trap stubs access it at fixed offset 152.
    xmm: [32]u64 = @splat(0),
    /// mxcsr holds the SSE control/status register, saved beside xmm at 408.
    mxcsr: u32 = 0x1f80,
    pad: u32 = 0,

    pub const nregs = 16;

    /// ecall_len is how far `incrPC` advances past a call trap. `syscall`
    /// already leaves the return address at the next instruction, so the
    /// kernel must not advance again.
    pub const ecall_len: u64 = 0;

    /// The general-purpose register indices in `regs`.
    pub const rax = 0;
    pub const rcx = 1;
    pub const rdx = 2;
    pub const rbx = 3;
    pub const rsp = 4;
    pub const rbp = 5;
    pub const rsi = 6;
    pub const rdi = 7;
    pub const r8 = 8;
    pub const r9 = 9;
    pub const r10 = 10;
    pub const r11 = 11;
    pub const r12 = 12;
    pub const r13 = 13;
    pub const r14 = 14;
    pub const r15 = 15;

    pub fn reset(self: *Thread) void {
        self.* = .{};
    }

    /// getPC and setPC name the program counter through methods, so a kernel
    /// that is generic over the machine never spells the field itself.
    pub fn getPC(self: *const Thread) u64 {
        return self.rip;
    }

    pub fn setPC(self: *Thread, new_pc: u64) void {
        self.rip = new_pc;
    }

    /// incrPC advances past the call trap. The amd64 `syscall` instruction
    /// already sets the return address to the next instruction, so this is a
    /// no-op; it exists so the kernel can be generic over the machine.
    pub fn incrPC(self: *Thread) void {
        self.rip += ecall_len;
    }

    /// ecallNo is the signed call number the trap carried: the count in `rax`.
    pub fn ecallNo(self: *const Thread) i64 {
        return @bitCast(self.regs[rax]);
    }

    /// setEcallNo writes the signed call number the trap carries.
    pub fn setEcallNo(self: *Thread, v: i64) void {
        self.regs[rax] = @bitCast(v);
    }

    /// arg is ecall argument `i`; the ABI puts the arguments in `rdi`, `rsi`,
    /// `rdx`, `r10`, `r8`, and `r9`.
    pub fn arg(self: *const Thread, i: usize) u64 {
        return self.regs[argIndex(i)];
    }

    /// setArg writes ecall argument `i`.
    pub fn setArg(self: *Thread, i: usize, v: u64) void {
        self.regs[argIndex(i)] = v;
    }

    /// ret is the value the ecall returns to the guest, in `rax`.
    pub fn ret(self: *const Thread) u64 {
        return self.regs[rax];
    }

    /// setRet writes the value the ecall returns to the guest.
    pub fn setRet(self: *Thread, v: u64) void {
        self.regs[rax] = v;
    }

    /// sp and setSP name the stack pointer.
    pub fn sp(self: *const Thread) u64 {
        return self.regs[rsp];
    }

    pub fn setSP(self: *Thread, v: u64) void {
        self.regs[rsp] = v;
    }

    /// setTLS installs the thread-local base the guest's `fs` points at.
    pub fn setTLS(self: *Thread, v: u64) void {
        self.fs_base = v;
    }

    fn argIndex(i: usize) usize {
        return switch (i) {
            0 => rdi,
            1 => rsi,
            2 => rdx,
            3 => r10,
            4 => r8,
            else => r9,
        };
    }
};

/// UThread is the usermode-visible thread state. Every field of `Thread` is
/// ring-3 architectural state: `rip`, `rflags`, the general-purpose
/// registers, and the `fs` base the guest's TLS lives behind. The kernel's own
/// per-core state lives in `Hart`, so the usermode thread is the thread.
pub const UThread = Thread;

/// ecall_cause is the cause value the amd64 trap path reports for a `syscall`
/// instruction. The instruction does not itself carry a cause, so the entry
/// stub names one: it is not a hardware exception vector.
pub const ecall_cause: u64 = 0;
/// counter_cause is not a trap amd64 takes: `rdtsc` is callable from user mode
/// when CR4.TSD is clear, so the kernel never has to emulate it.
pub const counter_cause: u64 = std.math.maxInt(u64);

/// emulateCounter always returns false on amd64: there is no counter trap to
/// handle.
pub fn emulateCounter(thread: *Thread, tval: u64) bool {
    _ = thread;
    _ = tval;
    return false;
}

// ---- external interrupts ------------------------------------------------
//
// The `pc` machine's virtio devices are PCI/MSI, which the kernel does not
// enumerate yet, so there is no controller to route. The stubs keep the
// machine interface uniform and let the kernel compile the router out.

/// timer_vector is the IDT vector PIT IRQ0 is delivered on after the PIC is
/// remapped to the standard 0x20..0x2f range.
pub const timer_vector: u64 = 32;
/// interrupt_cause is the vector the timer interrupt uses. The kernel treats it
/// as a preemption point and returns to its scheduler.
pub const interrupt_cause: u64 = timer_vector;

pub fn isInterrupt(cause: u64) bool {
    return cause == interrupt_cause;
}

/// tlbIpiCause is the IDT vector used for cross-core TLB shootdown IPIs.
pub const tlbIpiCause: u64 = 48;
/// lapic_va is the kernel high-half alias of the local APIC MMIO page, mapped
/// by the boot so it remains reachable under every guest page table.
pub const lapic_va: u64 = 0xffffffff7ee00000;

/// isTlbIpi reports whether `cause` is a TLB shootdown interrupt.
pub fn isTlbIpi(cause: u64) bool {
    return cause == tlbIpiCause;
}

/// sendTlbIpi sends a fixed-delivery IPI to every other core on the machine.
pub fn sendTlbIpi() void {
    if (builtin.os.tag != .freestanding) return;
    const icr: *volatile u32 = @ptrFromInt(lapic_va + 0x300);
    icr.* = (0b11 << 18) | @as(u32, @intCast(tlbIpiCause));
    var spins: usize = 0;
    while ((icr.* & (1 << 12)) != 0 and spins < 1_000_000) : (spins += 1) {
        asm volatile ("pause");
    }
}

/// currentCore returns the logical core index of the calling hart.
pub fn currentCore() u32 {
    if (builtin.os.tag != .freestanding) return 0;
    const hart: *const Hart = @ptrFromInt(rdmsr(gs_base_msr));
    return hart.core;
}

pub fn interruptClaim(core: u32) ?u32 {
    _ = core;
    return null;
}

pub fn interruptComplete(core: u32, irq: u32) void {
    _ = core;
    _ = irq;
}

pub fn interruptMask(core: u32, irq: u32, masked: bool) void {
    _ = core;
    _ = irq;
    _ = masked;
}

/// irq_base is the first device IRQ; amd64 has none wired yet.
pub const irq_base: u32 = 0;

/// irqInit is a no-op: there is no controller to initialize yet.
pub fn irqInit() void {}

/// irqEnable is a no-op: there is no controller to enable a line on yet.
pub fn irqEnable(core: u32, irq: u32) void {
    _ = core;
    _ = irq;
}

/// setEntry points `thread` at `entry` with `sp` and the boot handoff
/// registers: `rdi` points at the `InitConfig`, `rsi` at the scenario virtual
/// address, and `rdx` at the scenario size.
pub fn setEntry(thread: *Thread, entry: u64, sp: u64, config: u64, scenario_va: u64, scenario_max: u64) void {
    thread.rip = entry;
    thread.regs[Thread.rsp] = sp;
    thread.regs[Thread.rdi] = config;
    thread.regs[Thread.rsi] = scenario_va;
    thread.regs[Thread.rdx] = scenario_max;
}

/// pte_log_bytes is the log2 of the page size a `Pte`'s physical field counts.
pub const page_log_bytes = 12;

/// Pte is one x86-64 page-table entry. Bits 0-8 are the flags, bits 12-51 are
/// the physical address, and bit 63 is the no-execute bit.
pub const Pte = packed struct(u64) {
    /// present: the entry is valid.
    present: u1 = 0,
    /// rw: writable.
    rw: u1 = 0,
    /// user: accessible from ring 3.
    user: u1 = 0,
    /// pwt: write-through caching.
    pwt: u1 = 0,
    /// pcd: cache disabled.
    pcd: u1 = 0,
    /// accessed: hardware sets this on a walk.
    accessed: u1 = 0,
    /// dirty: hardware sets this on a write to a leaf.
    dirty: u1 = 0,
    /// ps_or_pat: PS on a table entry (0 for 4 KiB leaves), PAT on a leaf.
    ps_or_pat: u1 = 0,
    /// global: not flushed on a CR3 reload.
    global: u1 = 0,
    /// available: reserved for software.
    avail: u3 = 0,
    /// phys: the physical page number.
    phys: u40 = 0,
    /// reserved: bits 52-62, reserved by the architecture.
    reserved: u11 = 0,
    /// no_exec: NX, clear because a `Space` maps executable pages.
    no_exec: u1 = 0,

    /// paddr is the page-aligned physical address the entry names.
    pub fn paddr(self: Pte) u64 {
        return @as(u64, self.phys) << page_log_bytes;
    }
};

comptime {
    // The point is the layout; pin every field's offset.
    std.debug.assert(@sizeOf(Pte) == 8);
    std.debug.assert(@bitOffsetOf(Pte, "present") == 0);
    std.debug.assert(@bitOffsetOf(Pte, "rw") == 1);
    std.debug.assert(@bitOffsetOf(Pte, "user") == 2);
    std.debug.assert(@bitOffsetOf(Pte, "phys") == 12);
    std.debug.assert(@bitOffsetOf(Pte, "no_exec") == 63);
}

/// vpn_bits is the width of one page-table index.
pub const vpn_bits = 9;
/// pte_count is how many entries a page table holds.
pub const pte_count = 512;
const vpn_mask: u64 = pte_count - 1;

/// Table is one page table: 512 8-byte entries.
pub const Table = [pte_count]Pte;

/// va_bits is how many low virtual-address bits a canonical 4-level address
/// defines.
pub const va_bits = 48;
/// levels is how many page-table levels a walk visits.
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

/// Space is an x86-64 4-level page table. `root` is the top-level (PML4) table
/// a walk starts from, or null before the first mapping; it is exactly the
/// pointer a `run` installs in CR3.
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
    /// Root is the page-table root a `run` installs in CR3.
    pub const Root = Table;
    /// va_bits is how many low virtual-address bits a canonical address uses.
    pub const va_bits_value = va_bits;

    /// Entry is one raw 64-bit page-table word.
    pub const Entry = u64;
    /// EntryProt is the access a leaf entry grants.
    pub const EntryProt = struct { read: bool = false, write: bool = false, execute: bool = false };

    /// encodeLeaf builds a leaf entry naming physical page `phys`.
    pub fn encodeLeaf(phys: u64, prot: EntryProt) Entry {
        const pte: Pte = .{
            .present = 1,
            .rw = @intFromBool(prot.write),
            .user = 1,
            .accessed = 1,
            .dirty = 1,
            .phys = @intCast(phys >> PAGE_LOG_BYTES),
            .no_exec = @intFromBool(!prot.execute),
        };
        return @bitCast(pte);
    }
    /// encodeIndex builds an index entry naming the child table at `phys`.
    pub fn encodeIndex(phys: u64) Entry {
        const pte: Pte = .{ .present = 1, .rw = 1, .user = 1, .phys = @intCast(phys >> PAGE_LOG_BYTES) };
        return @bitCast(pte);
    }
    /// max_block_level is the highest level that may hold a block entry. The
    /// 4-level format has no 512 GiB leaf, so blocks stop at 1 GiB (level 2).
    pub const max_block_level = 2;

    /// encodeBlock builds a block entry at `level` naming physical page `phys`,
    /// which must be aligned to the block's size (2^(9*level) pages).
    pub fn encodeBlock(phys: u64, level: u4, prot: EntryProt) Entry {
        _ = level;
        const pte: Pte = .{
            .present = 1,
            .rw = @intFromBool(prot.write),
            .user = 1,
            .accessed = 1,
            .dirty = 1,
            .ps_or_pat = 1,
            .phys = @intCast(phys >> PAGE_LOG_BYTES),
            .no_exec = @intFromBool(!prot.execute),
        };
        return @bitCast(pte);
    }

    /// entryIsBlock reports whether a present entry at `level` is a block
    /// (level > 0) rather than a pointer to a lower table.
    pub fn entryIsBlock(e: Entry, level: u4) bool {
        if (level == 0) return true;
        return @as(Pte, @bitCast(e)).ps_or_pat == 1;
    }

    /// entryPresent reports whether `e` names anything.
    pub fn entryPresent(e: Entry) bool {
        return @as(Pte, @bitCast(e)).present == 1;
    }
    /// entryPaddr is the physical page `e` names.
    pub fn entryPaddr(e: Entry) u64 {
        return @as(Pte, @bitCast(e)).paddr();
    }
    /// entryProt is the access a leaf entry grants.
    pub fn entryProt(e: Entry) EntryProt {
        const pte: Pte = @bitCast(e);
        return .{ .read = true, .write = pte.rw == 1, .execute = pte.no_exec == 0 };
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
        const t: *Table = @ptrFromInt(root_kva);
        if (kernel_root) |kr| @memcpy(t[256..512], kr[256..512]);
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
        return self.mapPhysPageAt(addr, physFromKernelPtr(@intFromPtr(page)));
    }

    /// mapPhysPageAt maps the physical frame `phys` at the page containing
    /// `addr`. The boot uses it for device memory, whose physical address is
    /// not a kernel pointer plus `kernel_base`.
    pub fn mapPhysPageAt(self: *Self, addr: Addr, phys: u64) Error!void {
        const table = try self.walkTable(addr);
        table[vpn(addr, 0)] = .{
            .present = 1,
            .rw = 1,
            .user = 1,
            .accessed = 1,
            .dirty = 1,
            .phys = @intCast(phys >> PAGE_LOG_BYTES),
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
    /// through its identity map, so a raw physical is already the right
    /// address. A range that is already mapped is refused.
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

    /// resolve returns the physical address of the guest word at `va`.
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

    /// forEachPage calls `visit(ctx, va, hw)` for every mapped page. It reads
    /// the page table the Space already holds, so a caller can act on each
    /// mapping without keeping a parallel list of mounts.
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
            if (pte.present == 0 or pte.ps_or_pat == 1) continue;
            const phys = pte.paddr();
            visit(ctx, phys, @intCast(level - 1));
            self.walkTables(@ptrFromInt(kernelPtrFromPhys(phys)), level - 1, ctx, visit);
        }
    }

    /// walkPages visits the leaf entries of `table`, which covers virtual
    /// addresses starting at `base` at page-table `level`.
    fn walkPages(self: *Self, table: *const Table, level: usize, base: Addr, ctx: anytype, comptime visit: fn (@TypeOf(ctx), Addr, u64) void) void {
        for (table, 0..) |pte, i| {
            if (pte.present == 0) continue;
            const shift: u6 = @intCast(page_log_bytes + vpn_bits * level);
            const addr = base + (@as(Addr, i) << shift);
            if (level == 0) {
                visit(ctx, addr, pte.paddr());
            } else {
                self.walkPages(@ptrFromInt(kernelPtrFromPhys(pte.paddr())), level - 1, addr, ctx, visit);
            }
        }
    }

    /// loadPage returns the already-mapped page containing `addr`.
    pub fn loadPage(self: *Self, addr: Addr) Error!*Page {
        const pte = try self.walk(addr);
        return @ptrFromInt(kernelPtrFromPhys(pte.paddr()));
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
            if (pte.present == 0) return error.PageNotMapped;
            table = @ptrFromInt(kernelPtrFromPhys(pte.paddr()));
        }
        const pte = &table[vpn(addr, 0)];
        if (pte.present == 0) return error.PageNotMapped;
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
            if (pte.present == 0) {
                const next = try self.newTable();
                pte.* = .{ .present = 1, .rw = 1, .user = 1, .phys = @intCast(physFromKernelPtr(@intFromPtr(next)) >> PAGE_LOG_BYTES) };
            }
            table = @ptrFromInt(kernelPtrFromPhys(pte.paddr()));
        }
        return table;
    }

    /// rootTable returns the root, allocating and zeroing one on first use.
    /// The new root copies the kernel's high-half entries, so the kernel stays
    /// mapped while this space is active.
    fn rootTable(self: *Self) !*Table {
        return self.root orelse blk: {
            const t = try self.newTable();
            if (kernel_root) |kr| {
                @memcpy(t[256..512], kr[256..512]);
            }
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

// ---------------------------------------------------------------------------
// Long-mode kernel runtime
//
// The machine-invariant part of a ring-0 x86-64 kernel: the long-mode entry,
// the trap vector, GDT/IDT/TSS, and the `syscall` MSRs. A guest links this
// module too, so the entry stubs are naked Zig functions (nothing here is an
// extern symbol), exactly as riscv64.zig does.
// ---------------------------------------------------------------------------

/// Frame is the register block a trap stub builds on the stack: regs[0..15],
/// then rip, then rflags.
pub const Frame = extern struct {
    regs: [16]u64,
    rip: u64,
    rflags: u64,
};

/// gs_base_msr is `IA32_GS_BASE`. The kernel keeps the running `Hart` address
/// there, so every hart's naked stubs read their own state as `%gs:offset`
/// instead of a single global.
const gs_base_msr: u32 = 0xC0000101;

/// Hart is the per-core state the trap path needs. The field order is
/// load-bearing: the naked stubs read it by fixed offset.
pub const Hart = extern struct {
    /// kernel_rsp is the kernel stack pointer to restore on a trap.
    kernel_rsp: u64 = 0,
    /// resume_rip is where the kernel resumes after a trap.
    resume_rip: u64 = 0,
    /// kernel_cr3 tracks the last root loaded into CR3.
    kernel_cr3: u64 = 0,
    /// user_cr3 is the guest's top-level table.
    user_cr3: u64 = 0,
    /// current is the address of the running `Thread`.
    current: usize = 0,
    /// handler is the non-timer trap handler, or 0 for none.
    handler: usize = 0,
    /// cause and tval are the last trap's vector and fault address.
    cause: u64 = 0,
    tval: u64 = 0,
    /// scratch_user_rsp is where the stub parks the user rsp across a trap.
    scratch_user_rsp: u64 = 0,
    /// kregs parks rbx, rbp, r12, r13, r14, r15 across a guest run.
    kregs: [6]u64 = @splat(0),
    /// hw is the hardware exception frame pointer parked by a fault stub.
    hw: u64 = 0,
    /// core is the logical core index this Hart belongs to.
    core: u32 = 0,
};

comptime {
    std.debug.assert(@offsetOf(Hart, "kernel_rsp") == 0);
    std.debug.assert(@offsetOf(Hart, "resume_rip") == 8);
    std.debug.assert(@offsetOf(Hart, "kernel_cr3") == 16);
    std.debug.assert(@offsetOf(Hart, "user_cr3") == 24);
    std.debug.assert(@offsetOf(Hart, "current") == 32);
    std.debug.assert(@offsetOf(Hart, "handler") == 40);
    std.debug.assert(@offsetOf(Hart, "cause") == 48);
    std.debug.assert(@offsetOf(Hart, "tval") == 56);
    std.debug.assert(@offsetOf(Hart, "scratch_user_rsp") == 64);
    std.debug.assert(@offsetOf(Hart, "kregs") == 72);
    std.debug.assert(@offsetOf(Hart, "hw") == 120);
    std.debug.assert(@offsetOf(Frame, "rip") == 128);
    std.debug.assert(@offsetOf(Frame, "rflags") == 136);
    std.debug.assert(@offsetOf(Thread, "fs_base") == 144);
    std.debug.assert(@offsetOf(Thread, "xmm") == 152);
    std.debug.assert(@offsetOf(Thread, "mxcsr") == 408);
}

/// TrapHandler handles a non-timer trap: a `syscall`, a page fault, and so on.
pub const TrapHandler = *const fn (hart: *Hart, thread: *Thread, cause: u64, tval: u64) void;

/// Tss is the 64-bit Task State Segment plus its I/O permission bitmap. The
/// hardware reads `rsp0` at offset 4 and `iomap_base` at 102; the bitmap starts
/// at 104 and is all zero, which allows every I/O port from ring 3 (fine for
/// trusted test guests).
const Tss = [512]u8;

/// IdtEntry is one 16-byte interrupt gate.
const IdtEntry = extern struct {
    offset_low: u16,
    selector: u16,
    ist: u8,
    kind: u8,
    offset_mid: u16,
    offset_high: u32,
    zero: u32,
};

/// loadDescriptor loads a `lgdt`/`lidt` operand: a 16-bit limit then an
/// 8-byte base, packed with no padding.
fn loadDescriptor(comptime insn: []const u8, limit: u16, base: u64) void {
    var d: [10]u8 align(8) = undefined;
    std.mem.writeInt(u16, d[0..2], limit, .little);
    std.mem.writeInt(u64, d[2..10], base, .little);
    asm volatile (insn ++ " (%[p])"
        :
        : [p] "r" (&d),
        : .{ .memory = true });
}

/// max_harts bounds the per-hart GDT, TSS, and trap stack.
pub const max_harts = 8;

/// gdts, tsses, and trap_stacks are per-hart: a TSS descriptor names its own
/// TSS, and rsp0 names its own trap stack, so hardware exceptions from
/// different harts never share a stack. The IDT is shared.
var gdts: [max_harts][8]u64 align(16) = @splat(@splat(0));
var tsses: [max_harts]Tss align(16) = @splat(@splat(0));
var trap_stacks: [max_harts][16 * 1024]u8 align(16) = undefined;
var idt: [256]IdtEntry align(16) = @splat(.{ .offset_low = 0, .selector = 0, .ist = 0, .kind = 0, .offset_mid = 0, .offset_high = 0, .zero = 0 });

/// setTssDescriptor writes the two GDT slots a 64-bit TSS descriptor occupies.
pub fn setTssDescriptor(gdt: *[8]u64, index: usize, base: u64, limit: u16) void {
    const low: u64 = (@as(u64, limit) & 0xffff) |
        ((base & 0x00ff_ffff) << 16) |
        (@as(u64, 0x89) << 40) |
        (((@as(u64, limit) >> 16) & 0xf) << 48) |
        ((base >> 24) & 0xff) << 56;
    gdt[index] = low;
    gdt[index + 1] = (base >> 32) & 0xffff_ffff;
}

fn idtSet(vector: usize, handler: usize, dpl: u2) void {
    idt[vector] = .{
        .offset_low = @truncate(handler),
        .selector = 0x08,
        .ist = 0,
        .kind = 0x8e | (@as(u8, dpl) << 5),
        .offset_mid = @truncate(handler >> 16),
        .offset_high = @truncate(handler >> 32),
        .zero = 0,
    };
}

fn outb(port: u16, value: u8) void {
    asm volatile ("outb %[v], %[p]" : : [v] "{al}" (value), [p] "{dx}" (port));
}

fn wrmsr(msr: u32, value: u64) void {
    asm volatile ("wrmsr"
        :
        : [c] "{ecx}" (msr),
          [a] "{eax}" (@as(u32, @truncate(value))),
          [d] "{edx}" (@as(u32, @truncate(value >> 32))),
        : .{ .memory = true });
}

fn rdmsr(msr: u32) u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdmsr"
        : [a] "={eax}" (lo),
          [d] "={edx}" (hi),
        : [c] "{ecx}" (msr),
        : .{ .memory = true });
    return (@as(u64, hi) << 32) | lo;
}

/// invalidateRange invalidates TLB entries in `[va, va + len)` with invlpg.
pub fn invalidateRange(va: u64, len: u64) void {
    if (builtin.os.tag != .freestanding) return;
    if (len == 0) return;
    const end = va + len;
    var at = std.mem.alignBackward(u64, va, 4096);
    while (at < end) : (at += 4096) {
        asm volatile ("invlpg (%[p])" : : [p] "r" (at) : .{ .memory = true });
    }
}

/// flushTlb invalidates every non-global translation by reloading CR3.
pub fn flushTlb() void {
    if (builtin.os.tag != .freestanding) return;
    asm volatile ("mov %%cr3, %%rax\n\tmov %%rax, %%cr3"
        :
        :
        : .{ .rax = true, .memory = true });
}

/// install programs the per-hart, run-once machine state: the GDT, IDT, TSS,
/// and the `syscall` MSRs. `root` is the kernel's own page table.
pub fn install(hart: *Hart, core: u32, root: *Table, handler: ?TrapHandler) void {
    setKernelBase(kernel_vma);
    setKernelRoot(@ptrFromInt(@intFromPtr(root) + kernel_vma));
    hart.handler = if (handler) |h| @intFromPtr(h) else 0;
    hart.kernel_cr3 = @intFromPtr(root);
    hart.core = core;

    // GDT: null, kernel code, kernel data, user data, user code, TSS.
    const gdt = &gdts[core];
    const tss = &tsses[core];
    gdt[0] = 0;
    gdt[1] = 0x00af_9a00_0000_ffff; // kernel code 0x08
    gdt[2] = 0x00af_9200_0000_ffff; // kernel data 0x10
    gdt[3] = 0x00af_f200_0000_ffff; // user data 0x18
    gdt[4] = 0x00af_fa00_0000_ffff; // user code 0x20
    const trap_stack = &trap_stacks[core];
    std.mem.writeInt(u64, tss[4..12], @intFromPtr(trap_stack) + trap_stack.len, .little);
    std.mem.writeInt(u16, tss[102..104], 104, .little);
    setTssDescriptor(gdt, 5, @intFromPtr(tss), @sizeOf(Tss) - 1);

    loadDescriptor("lgdt", @sizeOf([8]u64) - 1, @intFromPtr(gdt));
    // Reload CS from the new GDT: an AP arrives with the trampoline's CS, which
    // is no longer the code selector in this table.
    asm volatile (
        \\ leaq 1f(%%rip), %%rax
        \\ pushq $0x08
        \\ pushq %%rax
        \\ lretq
        \\ 1:
        ::: .{ .rax = true, .memory = true });
    asm volatile ("ltr %[s]"
        :
        : [s] "r" (@as(u16, 0x28)),
        : .{ .memory = true });

    idtSet(14, @intFromPtr(&amd64_page_fault_entry), 0);
    idtSet(13, @intFromPtr(&amd64_general_protection_entry), 0);
    idtSet(timer_vector, @intFromPtr(&amd64_timer_entry), 0);
    idtSet(tlbIpiCause, @intFromPtr(&amd64_tlb_entry), 0);
    loadDescriptor("lidt", @sizeOf(@TypeOf(idt)) - 1, @intFromPtr(&idt));

    // Program PIT channel 0 to a ~1 kHz periodic interrupt and unmask IRQ0 on
    // the PIC. The timer preempts long-running guests so one user thread cannot
    // hold a core away from the others or the emulator.
    if (core == 0) {
        const divisor: u16 = 1193; // 1193182 / 1193 ~= 1000 Hz
        asm volatile ("outb %[v], %[p]" : : [v] "{al}" (@as(u8, 0x36)), [p] "{dx}" (@as(u16, 0x43)));
        asm volatile ("outb %[v], %[p]" : : [v] "{al}" (@as(u8, @truncate(divisor))), [p] "{dx}" (@as(u16, 0x40)));
        asm volatile ("outb %[v], %[p]" : : [v] "{al}" (@as(u8, @truncate(divisor >> 8))), [p] "{dx}" (@as(u16, 0x40)));
        // SeaBIOS leaves the PIC at its reset vectors; remap IRQ0..15 to
        // 0x20..0x2f before unmasking IRQ0.
        outb(0x20, 0x11);
        outb(0xa0, 0x11);
        outb(0x21, 0x20);
        outb(0xa1, 0x28);
        outb(0x21, 0x04);
        outb(0xa1, 0x02);
        outb(0x21, 0x01);
        outb(0xa1, 0x01);
        outb(0x21, 0xfe);
        outb(0xa1, 0xff);
    }

    // SYSCALL/SYSRET: kernel CS 0x08 -> user CS 0x20, user SS 0x18.
    wrmsr(0xC0000080, rdmsr(0xC0000080) | (1 << 11) | 1); // EFER.NXE | EFER.SCE
    wrmsr(0xC0000081, (@as(u64, 0x10) << 48) | (@as(u64, 0x08) << 32)); // STAR
    wrmsr(0xC0000082, @intFromPtr(&amd64_syscall_entry)); // LSTAR
    wrmsr(0xC0000084, 0x600); // SFMASK: clear IF and DF
    // The running Hart lives in GS base so the naked stubs find it even if a
    // fault arrives before the first `run` enters a guest.
    wrmsr(gs_base_msr, @intFromPtr(hart));
}

/// run enters `thread` in ring 3 with the page table `space`, and returns when
/// the guest traps.
pub fn run(hart: *Hart, thread: *Thread, space: anytype) void {
    wrmsr(gs_base_msr, @intFromPtr(hart));
    hart.current = @intFromPtr(thread);
    hart.user_cr3 = if (space.root) |root| physFromKernelPtr(@intFromPtr(root)) else 0;
    asm volatile ("call *%[f]"
        :
        : [f] "r" (@intFromPtr(&amd64_enter)),
        : .{ .memory = true, .rax = true, .rcx = true, .rdx = true, .rsi = true, .rdi = true, .r8 = true, .r9 = true, .r10 = true, .r11 = true });
}

/// trapMain copies the trap frame into the running Thread, invokes the handler,
/// and returns to the kernel. The naked stubs call it by name.
fn trapMain(frame: *Frame, cause: u64, tval: u64) callconv(.c) noreturn {
    const hart: *Hart = @ptrFromInt(rdmsr(gs_base_msr));
    const thread: *Thread = @ptrFromInt(hart.current);
    thread.regs = frame.regs;
    thread.rip = frame.rip;
    thread.rflags = frame.rflags;
    thread.fs_base = rdmsr(0xC0000100);
    thread.regs[Thread.rsp] = hart.scratch_user_rsp;
    hart.cause = cause;
    hart.tval = tval;
    if (cause == timer_vector) {
        asm volatile ("outb %[v], %[p]" : : [v] "{al}" (@as(u8, 0x20)), [p] "{dx}" (@as(u16, 0x20)));
    } else if (cause == tlbIpiCause) {
        const eoi: *volatile u32 = @ptrFromInt(lapic_va + 0xB0);
        eoi.* = 0;
    }
    if (hart.handler != 0) {
        const handler: TrapHandler = @ptrFromInt(hart.handler);
        handler(hart, thread, cause, tval);
    }
    asm volatile ("jmp *%[f]"
        :
        : [f] "r" (@intFromPtr(&amd64_resume)),
        : .{ .memory = true });
    unreachable;
}

/// amd64_enter parks the kernel's callee-saved registers and return address
/// in the Hart, installs the guest registers and CR3, and `sysret`s into user
/// mode. `amd64_resume` jumps back to the instruction after the call in `run`.
fn amd64_enter() callconv(.naked) void {
    asm volatile (
        \\ movq (%%rsp), %%rax
        \\ movq %%rax, %%gs:8
        \\ leaq 8(%%rsp), %%rax
        \\ movq %%rax, %%gs:0
        \\ movq %%rbx, %%gs:72
        \\ movq %%rbp, %%gs:80
        \\ movq %%r12, %%gs:88
        \\ movq %%r13, %%gs:96
        \\ movq %%r14, %%gs:104
        \\ movq %%r15, %%gs:112
        \\ movq %%gs:24, %%rax
        \\ cmpq %%gs:16, %%rax
        \\ je 1f
        \\ movq %%rax, %%cr3
        \\ movq %%rax, %%gs:16
        \\ 1:
        \\ movq %%gs:32, %%rbx
        \\ movq 144(%%rbx), %%rax
        \\ movq %%rax, %%rdx
        \\ shrq $32, %%rdx
        \\ movl $0xC0000100, %%ecx
        \\ wrmsr
        \\ subq $40, %%rsp
        \\ movq 0(%%rbx), %%rax
        \\ movq %%rax, 0(%%rsp)
        \\ movq $0x23, 8(%%rsp)
        \\ movq 8(%%rbx), %%rax
        \\ orq $2, %%rax
        \\ movq %%rax, 16(%%rsp)
        \\ movq 48(%%rbx), %%rax
        \\ movq %%rax, 24(%%rsp)
        \\ movq $0x1b, 32(%%rsp)
        \\ movq 16(%%rbx), %%rax
        \\ movq 24(%%rbx), %%rcx
        \\ movq 32(%%rbx), %%rdx
        \\ movq 64(%%rbx), %%rsi
        \\ movq 56(%%rbx), %%rbp
        \\ movq 72(%%rbx), %%rdi
        \\ movq 96(%%rbx), %%r10
        \\ movq 88(%%rbx), %%r9
        \\ movq 80(%%rbx), %%r8
        \\ movq 112(%%rbx), %%r12
        \\ movq 120(%%rbx), %%r13
        \\ movq 128(%%rbx), %%r14
        \\ movq 136(%%rbx), %%r15
        \\ movq 104(%%rbx), %%r11
        \\ movups 152(%%rbx), %%xmm0
        \\ movups 168(%%rbx), %%xmm1
        \\ movups 184(%%rbx), %%xmm2
        \\ movups 200(%%rbx), %%xmm3
        \\ movups 216(%%rbx), %%xmm4
        \\ movups 232(%%rbx), %%xmm5
        \\ movups 248(%%rbx), %%xmm6
        \\ movups 264(%%rbx), %%xmm7
        \\ movups 280(%%rbx), %%xmm8
        \\ movups 296(%%rbx), %%xmm9
        \\ movups 312(%%rbx), %%xmm10
        \\ movups 328(%%rbx), %%xmm11
        \\ movups 344(%%rbx), %%xmm12
        \\ movups 360(%%rbx), %%xmm13
        \\ movups 376(%%rbx), %%xmm14
        \\ movups 392(%%rbx), %%xmm15
        \\ ldmxcsr 408(%%rbx)
        \\ movq 40(%%rbx), %%rbx
        \\ iretq
    );
}

/// amd64_syscall_entry is the LSTAR target. `syscall` leaves the user rip in
/// rcx and rflags in r11 and does not switch stacks, so the stub saves the
/// user rsp and moves to the kernel stack first.
fn amd64_syscall_entry() callconv(.naked) void {
    asm volatile (
        \\ movq %%rsp, %%gs:64
        \\ movq %%gs:0, %%rsp
        \\ andq $-16, %%rsp
        \\ pushq %%r11
        \\ pushq %%rcx
        \\ pushq %%r15
        \\ pushq %%r14
        \\ pushq %%r13
        \\ pushq %%r12
        \\ pushq %%r11
        \\ pushq %%r10
        \\ pushq %%r9
        \\ pushq %%r8
        \\ pushq %%rdi
        \\ pushq %%rsi
        \\ pushq %%rbp
        \\ pushq $0
        \\ pushq %%rbx
        \\ pushq %%rdx
        \\ pushq %%rcx
        \\ pushq %%rax
        \\ movq %%gs:32, %%rax
        \\ movups %%xmm0, 152(%%rax)
        \\ movups %%xmm1, 168(%%rax)
        \\ movups %%xmm2, 184(%%rax)
        \\ movups %%xmm3, 200(%%rax)
        \\ movups %%xmm4, 216(%%rax)
        \\ movups %%xmm5, 232(%%rax)
        \\ movups %%xmm6, 248(%%rax)
        \\ movups %%xmm7, 264(%%rax)
        \\ movups %%xmm8, 280(%%rax)
        \\ movups %%xmm9, 296(%%rax)
        \\ movups %%xmm10, 312(%%rax)
        \\ movups %%xmm11, 328(%%rax)
        \\ movups %%xmm12, 344(%%rax)
        \\ movups %%xmm13, 360(%%rax)
        \\ movups %%xmm14, 376(%%rax)
        \\ movups %%xmm15, 392(%%rax)
        \\ stmxcsr 408(%%rax)
        \\ movq %%rsp, %%rdi
        \\ xorl %%esi, %%esi
        \\ xorl %%edx, %%edx
        \\ call trapMain
        \\ 1: hlt
        \\ jmp 1b
    );
}

/// excStubAsm is the common body of the hardware-exception stubs: the CPU has
/// pushed an error code and an interrupt frame and switched to TSS.rsp0, so
/// rsp points at the error code.
fn excStubAsm(comptime vector: u64) []const u8 {
    return std.fmt.comptimePrint(
        \\ movq %%rsp, %%gs:120
        \\ subq $144, %%rsp
        \\ movq %%rax, 0(%%rsp)
        \\ movq %%rcx, 8(%%rsp)
        \\ movq %%rdx, 16(%%rsp)
        \\ movq %%rbx, 24(%%rsp)
        \\ movq $0, 32(%%rsp)
        \\ movq %%rbp, 40(%%rsp)
        \\ movq %%rsi, 48(%%rsp)
        \\ movq %%rdi, 56(%%rsp)
        \\ movq %%r8, 64(%%rsp)
        \\ movq %%r9, 72(%%rsp)
        \\ movq %%r10, 80(%%rsp)
        \\ movq %%r11, 88(%%rsp)
        \\ movq %%r12, 96(%%rsp)
        \\ movq %%r13, 104(%%rsp)
        \\ movq %%r14, 112(%%rsp)
        \\ movq %%r15, 120(%%rsp)
        \\ movq %%gs:120, %%rax
        \\ movq 8(%%rax), %%rcx
        \\ movq %%rcx, 128(%%rsp)
        \\ movq 24(%%rax), %%rcx
        \\ movq %%rcx, 136(%%rsp)
        \\ movq 32(%%rax), %%rcx
        \\ movq %%rcx, %%gs:64
        \\ movq %%gs:32, %%rax
        \\ movups %%xmm0, 152(%%rax)
        \\ movups %%xmm1, 168(%%rax)
        \\ movups %%xmm2, 184(%%rax)
        \\ movups %%xmm3, 200(%%rax)
        \\ movups %%xmm4, 216(%%rax)
        \\ movups %%xmm5, 232(%%rax)
        \\ movups %%xmm6, 248(%%rax)
        \\ movups %%xmm7, 264(%%rax)
        \\ movups %%xmm8, 280(%%rax)
        \\ movups %%xmm9, 296(%%rax)
        \\ movups %%xmm10, 312(%%rax)
        \\ movups %%xmm11, 328(%%rax)
        \\ movups %%xmm12, 344(%%rax)
        \\ movups %%xmm13, 360(%%rax)
        \\ movups %%xmm14, 376(%%rax)
        \\ movups %%xmm15, 392(%%rax)
        \\ stmxcsr 408(%%rax)
        \\ movq %%rsp, %%rdi
        \\ movl ${d}, %%esi
        \\ movq %%cr2, %%rdx
        \\ call trapMain
        \\ 1: hlt
        \\ jmp 1b
    , .{vector});
}

fn amd64_page_fault_entry() callconv(.naked) void {
    asm volatile (excStubAsm(14));
}

fn amd64_general_protection_entry() callconv(.naked) void {
    asm volatile (excStubAsm(13));
}

/// amd64_timer_entry handles PIT IRQ0. The CPU pushes no error code for an
/// interrupt, so the stub pushes a dummy one to match the common exception
/// frame layout.
fn amd64_timer_entry() callconv(.naked) void {
    asm volatile ("pushq $0\n" ++ excStubAsm(timer_vector));
}

/// amd64_tlb_entry handles cross-core TLB shootdown IPIs.
fn amd64_tlb_entry() callconv(.naked) void {
    asm volatile ("pushq $0\n" ++ excStubAsm(tlbIpiCause));
}

/// amd64_resume restores the kernel context parked by `amd64_enter` and jumps
/// back into `run`.
fn amd64_resume() callconv(.naked) noreturn {
    asm volatile (
        \\ movq %%gs:72, %%rbx
        \\ movq %%gs:80, %%rbp
        \\ movq %%gs:88, %%r12
        \\ movq %%gs:96, %%r13
        \\ movq %%gs:104, %%r14
        \\ movq %%gs:112, %%r15
        \\ movq %%gs:0, %%rsp
        \\ movq %%gs:8, %%rcx
        \\ jmp *%%rcx
    );
}

comptime {
    // The naked stubs call `trapMain` by name, so it needs an external symbol.
    // Export it only for the bare-metal kernel: a host build imports this file
    // for its data types, not its runtime, and must not pull the x86 entry
    // stubs in.
    if (builtin.cpu.arch == .x86_64 and builtin.os.tag == .freestanding) {
        @export(&trapMain, .{ .name = "trapMain" });
    }
}
