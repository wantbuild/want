//! Pipe is a single-producer single-consumer pipe device.
//!
//! The environment lays the lanes out in memory at the device address; the
//! guest views them through this handle. Each lane is independent and has
//! exactly one producer and one consumer.
//!
//! A pipe's memory is a sequence of regions. A lane's head and tail are separate
//! cursors, each on its own cache line, and a cursors page holds only cursors
//! written by one end: the left end (the one that produces lane 0) or the right.
//! So a lane's head and tail never share a cache line or a page, and an embedder
//! can map a cursors page with the permission its writer implies. Each lane's
//! buffer is a page-aligned region of its own.
//!
//! This file is the type: `Pipe` is the file struct itself, so importing
//! `Pipe.zig` yields the type directly.
const std = @import("std");

const Pipe = @This();

/// max_len_bytes is the largest supported dynamic length prefix.
const max_len_bytes = 8;

/// PAGE_BYTES is the page size regions are laid out in. Cursors pages and
/// buffers are whole pages, so every region is whole pages and an embedder can
/// map a region with the permission its direction implies.
pub const PAGE_BYTES: usize = 4096;

/// CACHE_LINE_BYTES is the cache line size cursors are padded to. A lane's head
/// and tail are written by different ends, so each sits on its own line: a write
/// to one end's cursor never bounces the other end's line.
pub const CACHE_LINE_BYTES: usize = 64;

base: [*]u8,
lanes: []const LaneSpec,
/// waiter, when set, replaces the `std.Io` futex pair for this pipe's lanes:
/// every lane wait and wake goes through it. It is null for the syscall-backed
/// path (the kernel pipe and the watch service's own pipe); a userspace layer
/// installs a watch-service-backed waiter for the rest.
waiter: ?Waiter = null,

/// InitError is why a buffer cannot back a `Pipe`.
pub const InitError = error{
    /// The buffer is not exactly `size(lanes)` bytes.
    BadStorageSize,
    /// The buffer is not page aligned, so its lanes' buffers are not either.
    MisalignedStorage,
    NotDivisByElemSize,
};

/// init views `queue_mem` as a pipe configured with `lanes`. The buffer must be
/// at least the footprint the lane configuration needs -- a larger buffer is
/// accepted (its extra bytes are unused, so a host can size a shared queue
/// generously) -- and page aligned, so every region starts on a page boundary.
///
/// The slice is `const` so a caller can hand over a read-only view of a device
/// mapping; the pipe writes its cursors and buffers through it, so the memory
/// behind the view must be writable.
pub fn init(queue_mem: []const u8, lanes: []const LaneSpec) InitError!Pipe {
    if (queue_mem.len < size(lanes)) return error.BadStorageSize;
    if (!std.mem.isAligned(@intFromPtr(queue_mem.ptr), PAGE_BYTES)) return error.MisalignedStorage;
    return .{ .base = @constCast(queue_mem.ptr), .lanes = lanes };
}

/// memory is the whole queue memory the pipe was built over. It is the view a
/// caller needs to slice a sub-pipe out of the same buffer, such as a protocol
/// appending a device's lanes to its own.
pub fn memory(self: Pipe) []u8 {
    return self.base[0..size(self.lanes)];
}

pub fn lane(self: Pipe, i: usize) Lane {
    var l = laneAt(self.base, self.lanes, i);
    l.waiter = self.waiter;
    return l;
}

/// laneAt views lane `i` of a pipe whose regions start at `base`. A fixed
/// `Pipe` and a `DynPipe` both go through it, so they agree on where a lane is.
pub fn laneAt(base: [*]u8, lanes: []const LaneSpec, i: usize) Lane {
    const addr = cursorAddr(lanes, i);
    return .{
        .head = cursorPtr(base, addr.head),
        .tail = cursorPtr(base, addr.tail),
        .buf = pagePtr(base, bufferOffset(lanes, i))[0..lanes[i].size()],
        .spec = lanes[i],
    };
}

/// size is the footprint of a whole pipe: its cursors pages and its buffers.
pub fn size(lanes: []const LaneSpec) usize {
    var total = cursorsPages(lanes) * PAGE_BYTES;
    for (lanes) |spec| total += bufferSize(spec);
    return total;
}

/// Config says which lanes a pipe has, and therefore how much queue memory it
/// needs. A device is described long before its memory exists, so this is what
/// a caller sizes its mapping with: `config.size()` is the exact byte count
/// `init` accepts.
pub const Config = struct {
    lanes: []const LaneSpec,

    /// size is the exact byte footprint these lanes need.
    pub fn size(self: Config) usize {
        return Pipe.size(self.lanes);
    }

    /// mirror returns the same lanes seen from the other end: the same buffers
    /// in the same order with every direction flipped. The order is kept because
    /// both ends address the same memory; lane `i` of the mirror is lane `i` of
    /// the original.
    pub fn mirror(self: Config, a: std.mem.Allocator) std.mem.Allocator.Error!Config {
        const lanes = try a.alloc(LaneSpec, self.lanes.len);
        for (self.lanes, lanes) |src, *dst| {
            dst.* = .{
                .direction = switch (src.direction) {
                    .consumer => .producer,
                    .producer => .consumer,
                },
                .log_size = src.log_size,
                .element = src.element,
            };
        }
        return .{ .lanes = lanes };
    }
};

/// bufferSize is the footprint of one lane's buffer: its ring size rounded up to
/// whole pages, so the buffer starts on a page boundary and is whole pages.
pub fn bufferSize(spec: LaneSpec) usize {
    return std.mem.alignForward(usize, spec.size(), PAGE_BYTES);
}

/// cursors_per_page is how many cursors fit on one page. Each cursor is padded to
/// a cache line, so a page carries one cache line per cursor.
pub const cursors_per_page = PAGE_BYTES / @sizeOf(CursorLine);

/// pagesFor is how many cursors pages `n` cursors need.
fn pagesFor(n: usize) usize {
    return (n + cursors_per_page - 1) / cursors_per_page;
}

/// leftIsCaller reports whether the caller is the left end, the end that
/// produces lane 0. Naming the left end by lane 0 keeps the two ends' views of
/// the same page in agreement.
fn leftIsCaller(lanes: []const LaneSpec) bool {
    return lanes[0].direction == .producer;
}

/// leftWritesHead reports whether the left end writes lane `i`'s head. The left
/// end produces lane `i` exactly when it agrees with lane 0's producer, and the
/// producer writes the head.
fn leftWritesHead(lanes: []const LaneSpec, i: usize) bool {
    return leftIsCaller(lanes) == (lanes[i].direction == .producer);
}

/// cursorsPages is how many cursors pages a lane list needs: one group for the
/// left end's cursors and one for the right's. Each group holds one cursor per
/// lane, so a lane's head and tail are never on the same page.
pub fn cursorsPages(lanes: []const LaneSpec) usize {
    if (lanes.len == 0) return 0;
    return 2 * pagesFor(lanes.len);
}

/// CursorAddr is where a cursor lives: a page index and a slot on that page.
pub const CursorAddr = struct {
    page: usize,
    slot: usize,
};

/// LaneCursors is where a lane's head and tail live. They are always on
/// different pages, because the two ends write them.
pub const LaneCursors = struct {
    head: CursorAddr,
    tail: CursorAddr,
};

/// cursorAddr is where lane `i`'s head and tail live. The left end's cursors
/// fill the first pages and the right end's the next; within a group, lane `i`
/// takes slot `i`.
pub fn cursorAddr(lanes: []const LaneSpec, i: usize) LaneCursors {
    const left = CursorAddr{ .page = i / cursors_per_page, .slot = i % cursors_per_page };
    const right = CursorAddr{
        .page = pagesFor(lanes.len) + i / cursors_per_page,
        .slot = i % cursors_per_page,
    };
    return if (leftWritesHead(lanes, i))
        .{ .head = left, .tail = right }
    else
        .{ .head = right, .tail = left };
}

/// bufferOffset is where lane `i`'s buffer starts: after every cursors page and
/// the buffers of the lanes before it.
pub fn bufferOffset(lanes: []const LaneSpec, i: usize) usize {
    var off = cursorsPages(lanes) * PAGE_BYTES;
    for (lanes[0..i]) |spec| off += bufferSize(spec);
    return off;
}

/// pageOrigin is the end that writes the cursors on `page`.
fn pageOrigin(lanes: []const LaneSpec, page: usize) Origin {
    return if (page < pagesFor(lanes.len)) .left else .right;
}

/// pagePtr views `off` bytes into the pipe's memory as a page-aligned pointer.
fn pagePtr(base: [*]u8, off: usize) [*]align(PAGE_BYTES) u8 {
    return @ptrCast(@alignCast(base + off));
}

/// pageCursors views the cursors on `page`.
fn pageCursors(base: [*]u8, page: usize) []CursorLine {
    const ptr: [*]CursorLine = @ptrCast(@alignCast(pagePtr(base, page * PAGE_BYTES)));
    return ptr[0..cursors_per_page];
}

/// cursorPtr views one cursor.
fn cursorPtr(base: [*]u8, addr: CursorAddr) *u64 {
    return &pageCursors(base, addr.page)[addr.slot].counter;
}

/// Region is one region of a pipe's memory: a page of cursors or a buffer.
pub const Region = union(enum) {
    cursors: Cursor,
    buf: Buffer,
};

/// Cursor is a page of cursors written by one end. A lane's head and tail are
/// written by different ends, so they never share a page.
pub const Cursor = struct {
    /// lines are the page's cursors, one cache line each.
    lines: []CursorLine,
    /// end is the end that writes them.
    origin: Origin,

    /// counter is the cursor in `slot`.
    pub fn counter(self: Cursor, slot: usize) *u64 {
        return &self.lines[slot].counter;
    }
};

/// Buffer is a page-aligned buffer of arbitrary length.
pub const Buffer = struct {
    memory: []align(PAGE_BYTES) u8,
};

/// Regions walks a pipe's memory a region at a time.
pub const Regions = struct {
    base: [*]u8,
    lanes: []const LaneSpec,
    page: usize = 0,
    lane: usize = 0,

    pub fn next(self: *Regions) ?Region {
        if (self.page < cursorsPages(self.lanes)) {
            const page = self.page;
            self.page += 1;
            return .{ .cursors = .{
                .lines = pageCursors(self.base, page),
                .origin = pageOrigin(self.lanes, page),
            } };
        }
        if (self.lane < self.lanes.len) {
            const index = self.lane;
            self.lane += 1;
            return .{ .buf = .{
                .memory = pagePtr(self.base, bufferOffset(self.lanes, index))[0..bufferSize(self.lanes[index])],
            } };
        }
        return null;
    }
};

/// regions walks a pipe's memory a region at a time.
pub fn regions(self: Pipe) Regions {
    return .{ .base = self.base, .lanes = self.lanes };
}

/// Origin names the end that writes a cursors page. The left end produces lane
/// 0; its peer is the right end. Naming by lane 0 keeps both ends' views of the
/// same page in agreement.
pub const Origin = enum(u32) { left, right };

/// CursorLine is one cursor padded to a cache line, so a write to one lane's
/// cursor never invalidates a neighbour's line.
pub const CursorLine = extern struct {
    counter: u64 = 0,
    _pad: [CACHE_LINE_BYTES - @sizeOf(u64)]u8 = @splat(0),
};

/// Direction is the guest's end of a pipe lane.
pub const Direction = enum { consumer, producer };

/// LaneSpec configures one lane of a `Pipe`.
pub const LaneSpec = struct {
    /// direction is the guest's end of the lane. The environment is the other
    /// end, so a producer lane is one the guest writes and a consumer lane is
    /// one the guest reads.
    direction: Direction,
    /// log_size is the base-2 log of the lane's ring-buffer capacity, so the
    /// buffer is always a power of two bytes. It must fit a `usize` shift.
    log_size: u6,
    /// element describes the element encoding:
    ///   element >= 1  -> fixed-size elements of `element` bytes;
    ///   element <= 0  -> variable-size elements, each preceded by `-element`
    ///                    bytes of little-endian length.
    element: i32,

    /// size is the lane's buffer capacity, `1 << log_size`.
    pub fn size(self: LaneSpec) usize {
        return @as(usize, 1) << self.log_size;
    }
};

/// IoError is the error set of the blocking, `std.Io`-aware pipe operations:
/// cancelation, plus a malformed element size or an undersized buffer.
pub const IoError = std.Io.Cancelable || error{ BadElementSize, BufferTooSmall };

/// Waiter is the pluggable wait/wake pair a pipe uses when it is not on the
/// raw syscall path. `ctx` is the waiter's state (for the watch-service waiter,
/// the `std.Io` userspace state); `io` is still passed so the waiter can block
/// on its own backing pipe through the syscall path.
pub const Waiter = struct {
    ctx: *anyopaque,
    /// wait parks until the word at `ptr` leaves `expect`, or fails with a
    /// cancelation.
    wait: *const fn (ctx: *anyopaque, io: std.Io, ptr: *const u32, expect: u32) std.Io.Cancelable!void,
    /// wake wakes up to `max_waiters` waiters on `ptr`.
    wake: *const fn (ctx: *anyopaque, io: std.Io, ptr: *const u32, max_waiters: u32) void,
};

/// Lane is one ring buffer in a `Pipe`. Its head and tail are separate cursors,
/// each on its own cache line and page.
pub const Lane = struct {
    head: *u64,
    tail: *u64,
    buf: []u8,
    spec: LaneSpec,
    /// waiter is the pipe's wait strategy, or null for the syscall path.
    waiter: ?Waiter = null,

    pub fn buffer(self: Lane) []u8 {
        return self.buf;
    }

    /// capacity is the number of elements (fixed lane) or bytes (dynamic lane)
    /// the buffer holds.
    fn capacity(self: Lane) u64 {
        if (self.spec.element >= 1) {
            const e: usize = @intCast(self.spec.element);
            return self.buf.len / e;
        }
        return self.buf.len;
    }

    /// The cursors live in memory another process maps (the sandbox host and
    /// its QEMU guest), so they are read and written atomically with acquire /
    /// release ordering. A plain load could be hoisted out of the polling loop
    /// and the peer's update would never be observed, and a plain store could
    /// become visible before the ring bytes it publishes.
    inline fn loadHead(self: Lane) u64 {
        return @atomicLoad(u64, self.head, .acquire);
    }
    inline fn loadTail(self: Lane) u64 {
        return @atomicLoad(u64, self.tail, .acquire);
    }
    inline fn storeHead(self: Lane, v: u64) void {
        @atomicStore(u64, self.head, v, .release);
    }
    inline fn storeTail(self: Lane, v: u64) void {
        @atomicStore(u64, self.tail, v, .release);
    }

    /// tryProduce appends one element and returns false when the lane is full.
    /// For a fixed lane `data.len` must equal `element`. It never blocks; see
    /// `produce` for the blocking form.
    pub fn tryProduce(self: Lane, data: []const u8) bool {
        const head = self.loadHead();
        const tail = self.loadTail();
        if (self.spec.element >= 1) {
            const e: usize = @intCast(self.spec.element);
            if (data.len != e) return false;
            const cap = self.buf.len / e;
            if (head -% tail >= cap) return false;
            const idx = head % cap;
            @memcpy(self.buf[@intCast(idx * e)..][0..e], data);
            self.storeHead(head +% 1);
            return true;
        }
        const len_bytes: usize = @intCast(-self.spec.element);
        if (len_bytes > max_len_bytes) return false;
        const need = len_bytes + data.len;
        if (head -% tail + need > self.buf.len) return false;
        var encoded: [max_len_bytes]u8 = @splat(0);
        std.mem.writeInt(u64, &encoded, @intCast(data.len), .little);
        self.writeRing(head, encoded[0..len_bytes]);
        self.writeRing(head + len_bytes, data);
        self.storeHead(head +% need);
        return true;
    }

    /// hasRoom reports whether one element of `len` bytes can be produced
    /// without blocking.
    pub fn hasRoom(self: Lane, len: usize) bool {
        const head = self.loadHead();
        const tail = self.loadTail();
        if (self.spec.element >= 1) {
            const e: usize = @intCast(self.spec.element);
            if (len != e) return false;
            const cap = self.buf.len / e;
            return head -% tail < cap;
        }
        const len_bytes: usize = @intCast(-self.spec.element);
        if (len_bytes > max_len_bytes) return false;
        const need = len_bytes + len;
        return head -% tail + need <= self.buf.len;
    }

    /// peek returns the length of the next element, or null when empty.
    pub fn peek(self: Lane) ?usize {
        const head = self.loadHead();
        const tail = self.loadTail();
        if (head == tail) return null;
        if (self.spec.element >= 1) return @intCast(self.spec.element);
        const len_bytes: usize = @intCast(-self.spec.element);
        if (len_bytes > max_len_bytes) return null;
        var encoded: [max_len_bytes]u8 = @splat(0);
        self.readRing(tail, encoded[0..len_bytes]);
        return @intCast(std.mem.readInt(u64, &encoded, .little));
    }

    /// tryConsume copies the next element into `out` and advances. `out` must be
    /// at least `peek()` long. Returns the element length, or null when empty
    /// (or when `out` is too small). It never blocks; see `consume` for the
    /// blocking form.
    pub fn tryConsume(self: Lane, out: []u8) ?usize {
        const head = self.loadHead();
        const tail = self.loadTail();
        if (head == tail) return null;
        if (self.spec.element >= 1) {
            const e: usize = @intCast(self.spec.element);
            if (out.len < e) return null;
            const cap = self.buf.len / e;
            const idx = tail % cap;
            @memcpy(out[0..e], self.buf[@intCast(idx * e)..][0..e]);
            self.storeTail(tail +% 1);
            return e;
        }
        const len_bytes: usize = @intCast(-self.spec.element);
        if (len_bytes > max_len_bytes) return null;
        var encoded: [max_len_bytes]u8 = @splat(0);
        self.readRing(tail, encoded[0..len_bytes]);
        const len: usize = @intCast(std.mem.readInt(u64, &encoded, .little));
        if (out.len < len) return null;
        self.readRing(tail + len_bytes, out[0..len]);
        self.storeTail(tail +% len_bytes + len);
        return len;
    }

    /// waitIO blocks until the lane has data (consumer) or room (producer),
    /// waiting on the peer cursor through `io`. `expect` is the peer cursor
    /// value read *before* the caller's emptiness check: the futex compares
    /// against it, so a produce/consume that lands between the check and the
    /// wait is not lost. Reading the cursor fresh here would pass the already
    /// advanced value and park even though the lane changed. It is a
    /// cancelation point.
    fn waitIO(self: Lane, io: std.Io, expect: u64) std.Io.Cancelable!void {
        const ptr: *const u32 = switch (self.spec.direction) {
            .consumer => @ptrCast(self.head),
            .producer => @ptrCast(self.tail),
        };
        if (self.waiter) |w| return w.wait(w.ctx, io, ptr, @truncate(expect));
        return io.futexWait(u32, ptr, @truncate(expect));
    }

    /// wakeIO announces to the peer end, through `io`, that the lane changed.
    fn wakeIO(self: Lane, io: std.Io) void {
        const ptr: *const u32 = switch (self.spec.direction) {
            .consumer => @ptrCast(self.tail),
            .producer => @ptrCast(self.head),
        };
        if (self.waiter) |w| return w.wake(w.ctx, io, ptr, 1);
        io.futexWake(u32, ptr, 1);
    }

    /// produce waits through `io` until the lane has room and then wakes the
    /// consumer. It is a cancelation point, and unlike `wait` it never issues
    /// an `ecall` directly, so it works on any `Io`.
    pub fn produce(self: Lane, io: std.Io, data: []const u8) IoError!void {
        if (self.spec.element >= 1) {
            const e: usize = @intCast(self.spec.element);
            if (data.len != e) return error.BadElementSize;
        }
        while (true) {
            // Capture the peer cursor before the full check so a consume that
            // races the wait leaves the futex with a stale value to compare.
            const expect = self.loadTail();
            if (self.tryProduce(data)) {
                self.wakeIO(io);
                return;
            }
            try self.waitIO(io, expect);
        }
    }

    /// consume waits through `io` for data and then wakes the producer. It is a
    /// cancelation point and returns the element length.
    pub fn consume(self: Lane, io: std.Io, out: []u8) IoError!usize {
        while (true) {
            const expect = self.loadHead();
            if (self.tryConsume(out)) |n| {
                self.wakeIO(io);
                return n;
            }
            if (self.peek()) |need| {
                if (out.len < need) return error.BufferTooSmall;
            }
            try self.waitIO(io, expect);
        }
    }

    /// wait blocks, through `io`, until the lane has data (consumer) or room
    /// (producer). Unlike `produce`/`consume` it does no copying: it just parks
    /// on the missing cursor. The cursor is 64 bits while the futex interface is
    /// 32; an `Io` that keeps 64-bit cursors reads the whole word.
    pub fn wait(self: Lane, io: std.Io) void {
        switch (self.spec.direction) {
            .consumer => {
                const expect = self.loadHead();
                if (self.loadHead() != self.loadTail()) return;
                if (self.waiter) |w| {
                    w.wait(w.ctx, io, @ptrCast(self.head), @truncate(expect)) catch {};
                    return;
                }
                io.futexWaitUncancelable(u32, @ptrCast(self.head), @truncate(expect));
            },
            .producer => {
                const expect = self.loadTail();
                if (self.loadHead() -% self.loadTail() < self.capacity()) return;
                if (self.waiter) |w| {
                    w.wait(w.ctx, io, @ptrCast(self.tail), @truncate(expect)) catch {};
                    return;
                }
                io.futexWaitUncancelable(u32, @ptrCast(self.tail), @truncate(expect));
            },
        }
    }

    /// wake announces to the peer end, through `io`, that the lane changed.
    pub fn wake(self: Lane, io: std.Io) void {
        const ptr: *const u32 = switch (self.spec.direction) {
            .consumer => @ptrCast(self.tail),
            .producer => @ptrCast(self.head),
        };
        if (self.waiter) |w| return w.wake(w.ctx, io, ptr, std.math.maxInt(u32));
        io.futexWake(u32, ptr, std.math.maxInt(u32));
    }

    fn writeRing(self: Lane, off: u64, bytes: []const u8) void {
        const buf = self.buf;
        for (bytes, 0..) |b, i| buf[@intCast((off + i) & (buf.len - 1))] = b;
    }

    fn readRing(self: Lane, off: u64, out: []u8) void {
        const buf = self.buf;
        for (out, 0..) |*b, i| b.* = buf[@intCast((off + i) & (buf.len - 1))];
    }
};
