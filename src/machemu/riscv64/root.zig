//! rvm is a riscv64 hart that runs unprivileged (U-mode) code.
//!
//! It implements the user-mode half of RV64GC — the base integer ISA, the M,
//! A, F, D, and C extensions — and treats `ecall` as the single door out of
//! the machine. There is no M-mode or S-mode: no CSRs beyond the handful
//! user code may read (`fcsr`, `cycle`, `time`, `instret`, and their halves),
//! no page tables, no traps other than the environment call. That is exactly
//! the unprivileged environment a user process sees, so a static riscv64
//! binary and a syscall handler are enough to run it.
//!
//! The embedder maps pages into `Space`, sets `pc` and the argument
//! registers, installs an `Ecall` handler, and calls `VM.run`.

const std = @import("std");

pub const Space = @import("Space.zig");
pub const Page = Space.Page;

// A `Space` maps memory, it never creates it. These three helpers are the other
// half of that deal: they take the pages from `a`, hand them to the space, and
// leave them owned by whoever supplied the allocator (an arena the embedder
// keeps until the mappings go away). A page that is already mapped is reused,
// so two segments of one image that share a page do not clobber each other.

/// mapPage maps one zeroed page at the page containing `addr` and returns it.
pub fn mapPage(a: std.mem.Allocator, memory: *Space, addr: Space.Addr) !*Space.Page {
    const at = std.mem.alignBackward(u64, addr, Space.PAGE_BYTES);
    if (!memory.isMapped(at)) try memory.mapPagesAt(at, try allocPages(a, 1));
    return memory.loadPage(at);
}

/// mapZeroed maps `len` bytes worth of zeroed pages at `at`, reusing any page
/// that is already mapped there. Use it for a stack, a device, or a region of
/// the hart's own.
pub fn mapZeroed(a: std.mem.Allocator, memory: *Space, at: Space.Addr, len: u64) !void {
    return mapRange(a, memory, at, len, null);
}

/// mapBytes maps `bytes` at `at`, then copies them in.
pub fn mapBytes(a: std.mem.Allocator, memory: *Space, at: Space.Addr, bytes: []const u8) !void {
    return mapRange(a, memory, at, bytes.len, bytes);
}

/// mapRange brings the pages covering `[at, at + len)` into `memory`, taking
/// the missing ones from `a`, and then writes `bytes` (when given) at `at`.
fn mapRange(a: std.mem.Allocator, memory: *Space, at: Space.Addr, len: u64, bytes: ?[]const u8) !void {
    if (len == 0) return;
    const end = std.math.add(u64, at, len) catch return error.BadAddress;
    var page_at = std.mem.alignBackward(u64, at, Space.PAGE_BYTES);
    const page_end = std.mem.alignForward(u64, end, Space.PAGE_BYTES);
    while (page_at < page_end) : (page_at += Space.PAGE_BYTES) {
        if (memory.isMapped(page_at)) continue;
        try memory.mapPagesAt(page_at, try allocPages(a, 1));
    }
    if (bytes) |b| try memory.copyIn(at, b);
}

/// allocPages returns `count` zeroed pages for mapping.
fn allocPages(a: std.mem.Allocator, count: usize) ![]Space.Page {
    const pages = try a.alloc(Space.Page, count);
    @memset(std.mem.sliceAsBytes(pages), 0);
    return pages;
}

pub const elf = @import("elf.zig");

// env.zig is being reworked for the hypervisor work; its `Manifest` and `Env`
// are not exported until that lands.

/// ThreadState is the architecturally visible state of a riscv64 hart: the only
/// things unprivileged code can read or write. The base integer state sits at
/// the top level; each extension's state is grouped under its own field.
/// Whether the machine is stopped and why (a fault), the platform `time`
/// counter, and the ecall handler are host state on `VM`.
pub const ThreadState = struct {
    /// pc is the program counter: the address of the next instruction.
    pc: u64 = 0,
    /// regs is the integer register file, x0..x31. x0 is hard-wired to zero;
    /// go through `x`/`setX` so that stays true.
    regs: [32]u64 = @splat(0),
    /// cycle is the hart clock-cycle counter behind the read-only `cycle`
    /// CSR. This model retires one instruction per cycle, so it advances in
    /// lockstep with `instret`.
    cycle: u64 = 0,
    /// instret is the retired-instruction counter behind the read-only
    /// `instret` CSR.
    instret: u64 = 0,
    /// ext_A is the A extension's state.
    ext_A: ExtA = .{},
    /// ext_F is the F and D extensions' shared state.
    ext_F: ExtF = .{},

    pub const nregs = 32;

    /// A extension: the load-reserved set.
    pub const ExtA = struct {
        /// reservation is the address held by `lr`, consumed by a matching
        /// `sc`. No instruction reads it back directly, but it is
        /// architectural state: `sc` fails when it is not the LR address.
        reservation: ?u64 = null,

        /// reserve arms the reservation set for `addr` (from `lr`).
        pub fn reserve(self: *ExtA, addr: u64) void {
            self.reservation = addr;
        }

        /// clear disarms the reservation set, as a store or another hart's
        /// access to the set would.
        pub fn clear(self: *ExtA) void {
            self.reservation = null;
        }

        /// matches reports whether `addr` is the armed reservation (for `sc`).
        pub fn matches(self: *const ExtA, addr: u64) bool {
            return self.reservation != null and self.reservation.? == addr;
        }
    };

    /// F and D extensions, which share one register file and `fcsr`.
    pub const ExtF = struct {
        /// regs is the floating-point register file, f0..f31, held as raw
        /// 64-bit patterns so NaN payloads and single-precision boxing
        /// survive.
        regs: [32]u64 = @splat(0),
        /// fcsr is the floating-point control and status register: fflags in
        /// bits [4:0], frm in bits [7:5]. The narrower `fflags` and `frm`
        /// CSRs are views onto it.
        fcsr: u32 = 0,

        /// f reads floating-point register `i` as raw bits.
        pub fn f(self: *const ExtF, i: usize) u64 {
            return self.regs[i];
        }

        /// setF writes floating-point register `i` from raw bits.
        pub fn setF(self: *ExtF, i: usize, bits: u64) void {
            self.regs[i] = bits;
        }

        /// asF32 reads floating-point register `i` as a single.
        pub fn asF32(self: *const ExtF, i: usize) f32 {
            return @bitCast(@as(u32, @truncate(self.regs[i])));
        }

        /// asF64 reads floating-point register `i` as a double.
        pub fn asF64(self: *const ExtF, i: usize) f64 {
            return @bitCast(self.regs[i]);
        }

        /// setF32 boxes a single into floating-point register `i` (all upper
        /// bits set), as `flw` does.
        pub fn setF32(self: *ExtF, i: usize, v: f32) void {
            self.regs[i] = 0xffff_ffff_0000_0000 | @as(u64, @bitCast(v));
        }

        /// setF64 writes a double into floating-point register `i`.
        pub fn setF64(self: *ExtF, i: usize, v: f64) void {
            self.regs[i] = @bitCast(v);
        }
    };

    /// x reads integer register `i`, with x0 always zero.
    pub fn x(self: *const ThreadState, i: usize) u64 {
        return if (i == 0) 0 else self.regs[i];
    }

    /// setX writes integer register `i`; writes to x0 are discarded.
    pub fn setX(self: *ThreadState, i: usize, v: u64) void {
        if (i != 0) self.regs[i] = v;
    }

    pub fn reset(self: *ThreadState) void {
        self.* = .{};
    }
};

/// VM is the host-side machine: the hart, its address space, the ecall
/// handler, and the run state that user code cannot observe. It is defined in
/// vm.zig and re-exported here so `rvm.VM` names it.
pub const VM = @import("vm.zig").VM;
pub const Exception = @import("vm.zig").Exception;
pub const ECallee = @import("vm.zig").ECallee;
pub const EcallResult = @import("vm.zig").EcallResult;

test {
    std.testing.refAllDecls(@This());
    _ = @import("test.zig");
}
