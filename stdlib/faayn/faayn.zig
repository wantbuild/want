//! Futexes Are All You Need is a minimal ECall set: only what a running
//! process needs to avoid busy looping when it has nothing to do. A call is a
//! single signed number: `0` stops the machine, a positive count awaits that
//! many watched words, and a negative count wakes that many waiters.
//!
//! This file is the ABI itself: the call numbers, the watch layout, and the
//! guest wrappers. It depends on nothing but `std`.
const std = @import("std");
const builtin = @import("builtin");

/// Call is the ECall number, a signed count.
///
/// The sign says what the magnitude counts:
///
///   * `0` stops the machine (EXIT).
///   * `+n` waits until one of `n` watched words changes, returning its index.
///   * `-n` announces that a word changed, waking up to `n` waiters.
///
/// Only `0` is named. Every await and wake count is built with
/// `awaiting`/`waking`, and the enum is non-exhaustive so those arbitrary
/// numbers are representable.
pub const Call = enum(i64) {
    /// EXIT stops the machine.
    EXIT = 0,
    /// Any other value is a count; see the type doc.
    _,

    /// awaiting is the call that waits on `n` watches.
    pub fn awaiting(n: usize) Call {
        return @fromBackingInt(@intCast(@as(i64, @intCast(n))));
    }

    /// waking is the call that wakes up to `n` waiters. Zero is not a call (it
    /// would be EXIT), so a caller that wants to wake none makes no call at
    /// all; the wrappers check for it.
    pub fn waking(n: u32) Call {
        return @fromBackingInt(@intCast(-@as(i64, n)));
    }

    /// count is the magnitude of a sign-carrying call: the watches to await or
    /// the waiters to wake. It is zero only for EXIT.
    pub fn count(self: Call) u64 {
        const v = @backingInt(self);
        return @intCast(if (v < 0) -v else v);
    }
};

pub fn Watch(n: comptime_int) type {
    switch (n) {
        8,
        16,
        32,
        64,
        => {},
        else => @compileError("bad int width"),
    }

    return extern struct {
        pub const Value = @Int(.unsigned, n);

        /// bits is the width in bits, so a generic caller can recover `n`.
        pub const bits: comptime_int = n;

        addr: *align(1) Value,
        belief: Value align(8),

        pub inline fn init(addr: *align(1) Value, belief: Value) @This() {
            // Zero the whole struct first: the wire form of a watch is its raw
            // bytes, and a narrower-than-64-bit belief leaves padding the
            // environment would otherwise read as part of the belief.
            var w = std.mem.zeroes(@This());
            w.addr = addr;
            w.belief = belief;
            return w;
        }

        /// changed reports whether `cur` differs from the belief over the
        /// watch's width.
        pub inline fn changed(self: @This(), cur: u64) bool {
            return @as(Value, @truncate(cur)) != self.belief;
        }

        /// any reinterprets the watch as the width-erased `WatchAny`, tagging
        /// the address with the width so `WatchAny.width` can recover it.
        pub inline fn any(self: @This()) WatchAny {
            const addr: u64 = @intFromPtr(self.addr) | @as(usize, @backingInt(WatchSize.init(n)));
            const val: u64 = @intCast(self.belief);
            return .{
                ._raw = .{ addr, val },
            };
        }

        /// tagged reinterprets the watch as the properly tagged union.
        pub inline fn tagged(self: @This()) WatchAny.Tagged {
            return switch (n) {
                64 => .{ .W_64 = self },
                32 => .{ .W_32 = self },
                16 => .{ .W_16 = self },
                8 => .{ .W_8 = self },
                else => unreachable,
            };
        }
    };
}

/// await_too_many is the out-of-range index returned by await when the watch set
/// is larger than the environment can register.
pub const await_too_many: u32 = std.math.maxInt(u32);

/// WatchSize is the tag in the low bits of a watch address on the wire: it says how
/// wide the watched value is, so the environment compares the right bytes.
/// Every watched value must be at least 4-byte aligned for the tag to fit.
pub const WatchSize = enum(u2) {
    W_64 = 0,
    W_32 = 1,
    W_16 = 2,
    W_8 = 3,

    /// of is the tag for a watch of `n` bits.
    pub fn init(comptime n: comptime_int) WatchSize {
        return switch (n) {
            64 => .W_64,
            32 => .W_32,
            16 => .W_16,
            8 => .W_8,
            else => @compileError("bad int width"),
        };
    }
};

/// WatchAny is a watch whose width is known only at runtime: the environment
/// decodes one from the wire. `Watch(n)` is the same thing when `n` is known.
/// Prefer to initialize this type by converting the WatchN methods.
pub const WatchAny = extern union {
    w64: Watch64,
    w32: Watch32,
    w16: Watch16,
    w8: Watch8,
    _raw: [2]u64,

    /// MASK is the part of an address that holds the tag.
    pub const MASK: usize = 3;

    pub const Tagged = union(WatchSize) {
        W_64: Watch64,
        W_32: Watch32,
        W_16: Watch16,
        W_8: Watch8,
    };

    pub fn tagged(self: WatchAny) Tagged {
        const at = @intFromPtr(self.w64.addr) & ~MASK;
        return switch (self.width()) {
            .W_64 => .{ .W_64 = Watch64.init(@ptrFromInt(at), self.w64.belief) },
            .W_32 => .{ .W_32 = Watch32.init(@ptrFromInt(at), self.w32.belief) },
            .W_16 => .{ .W_16 = Watch16.init(@ptrFromInt(at), self.w16.belief) },
            .W_8 => .{ .W_8 = Watch8.init(@ptrFromInt(at), self.w8.belief) },
        };
    }

    pub fn width(self: *const WatchAny) WatchSize {
        return @fromBackingInt(@intCast(@intFromPtr(self.w64.addr) & MASK));
    }

    /// fromAddr builds a watch over the untagged `addr` with the width `w`,
    /// tagging the address so `width` can recover it.
    pub fn fromAddr(addr: usize, v: u64, w: WatchSize) WatchAny {
        const at = (addr & ~MASK) | @as(usize, @backingInt(w));
        return switch (w) {
            .W_64 => .{ .w64 = Watch64.init(@ptrFromInt(at), v) },
            .W_32 => .{ .w32 = Watch32.init(@ptrFromInt(at), @truncate(v)) },
            .W_16 => .{ .w16 = Watch16.init(@ptrFromInt(at), @truncate(v)) },
            .W_8 => .{ .w8 = Watch8.init(@ptrFromInt(at), @truncate(v)) },
        };
    }

    /// fromWire decodes a watch as it travelled: a tagged address and the
    /// belief as a whole machine word.
    pub fn fromWire(addr: usize, v: u64) WatchAny {
        const w: WatchSize = @fromBackingInt(@intCast(addr & MASK));
        return fromAddr(addr & ~MASK, v, w);
    }

    /// wireAddr is the watched address as it travels to the environment: the
    /// width tag in the low bits.
    pub fn wireAddr(self: WatchAny) usize {
        return @intFromPtr(self.w64.addr);
    }

    /// belief is the value last seen, over the watch's width.
    pub fn belief(self: WatchAny) u64 {
        return switch (self.width()) {
            .W_64 => self.w64.belief,
            .W_32 => self.w32.belief,
            .W_16 => self.w16.belief,
            .W_8 => self.w8.belief,
        };
    }

    /// address is the watched word's address, with the tag masked off.
    pub fn address(self: WatchAny) usize {
        return @intFromPtr(self.w64.addr) & ~MASK;
    }

    /// value reads the watched word from guest memory, over the watch's width.
    pub fn value(self: WatchAny) u64 {
        const at = self.address();
        return switch (self.width()) {
            .W_64 => @as(*align(1) const u64, @ptrFromInt(at)).*,
            .W_32 => @as(*align(1) const u32, @ptrFromInt(at)).*,
            .W_16 => @as(*align(1) const u16, @ptrFromInt(at)).*,
            .W_8 => @as(*align(1) const u8, @ptrFromInt(at)).*,
        };
    }

    /// changed reports whether `cur` differs from the belief over the watch's
    /// width.
    pub fn changed(self: WatchAny, cur: u64) bool {
        return switch (self.width()) {
            .W_64 => self.w64.changed(cur),
            .W_32 => self.w32.changed(cur),
            .W_16 => self.w16.changed(cur),
            .W_8 => self.w8.changed(cur),
        };
    }
};

pub const Watch8 = Watch(8);
pub const Watch16 = Watch(16);
pub const Watch32 = Watch(32);
pub const Watch64 = Watch(64);

comptime {
    // These structs should always be two 64 bit words
    std.debug.assert(@sizeOf(Watch8) == 16);
    std.debug.assert(@sizeOf(Watch16) == 16);
    std.debug.assert(@sizeOf(Watch32) == 16);
    std.debug.assert(@sizeOf(Watch64) == 16);
    std.debug.assert(@sizeOf(WatchAny) == 16);
}

pub const riscv = @import("riscv.zig");
pub const amd64 = @import("amd64.zig");
pub const arm64 = @import("arm64.zig");

/// arch is the guest side for this target: the trap the machine provides for
/// entering its environment. Only architectures with such a trap have one, and
/// a host that never makes a call never analyzes it, so building for a
/// different target costs nothing.
pub const arch = switch (builtin.cpu.arch) {
    .riscv64 => riscv,
    .x86_64 => amd64,
    .aarch64 => arm64,
    else => @compileError("faayn has no ECall wrappers for " ++ @tagName(builtin.cpu.arch)),
};

// The calls themselves, re-exported from whichever architecture implements
// them, so a program says `faayn.exit` and the ABI stays in one place.

/// exit stops the machine, leaving `status` in the result register for the host
/// to read.
pub const exit = arch.exit;
/// notify tells the environment that the value at `addr` may have changed,
/// waking up to `wake_n` waiters.
pub const notify = arch.notify;
/// await1 blocks until a single word changes, returning its new value.
pub const await1 = arch.await1;
/// await blocks until one of `watches` changes, returning its index.
pub const await = arch.await;
/// await2 is `await` over two watches passed by value.
pub const await2 = arch.await2;
/// await3 is `await` over three watches passed by value.
pub const await3 = arch.await3;
