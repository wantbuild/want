//! virtio.zig is the guest's view of a virtio device: the modern MMIO
//! transport's registers and the split virtqueues a driver fills and drains.
//!
//! The environment lays a virtio-mmio register block at a device address and
//! the guest views it through `Mmio`. A driver negotiates features, sets up one
//! ring per queue with `Queue`, hands the device each ring's three addresses,
//! marks the queue ready, and then moves buffers: `Queue.add` builds a
//! descriptor chain, `publish` makes it available, a notify tells the device to
//! look, and `pop`/`reclaim` take completed chains back.
//!
//! A split ring is the layout virtio 1.x defines, three regions in the guest's
//! own memory (the device reads them through the addresses the driver writes to
//! the transport):
//!
//!     desc[]            num * 16 bytes, 16-aligned
//!     avail.flags       u16
//!     avail.idx         u16
//!     avail.ring[]      num * u16
//!     avail.used_event  u16             (only with VIRTIO_F_RING_EVENT_IDX)
//!     used.flags        u16
//!     used.idx          u16
//!     used.ring[]       num * 8 bytes
//!     used.avail_event  u16             (only with VIRTIO_F_RING_EVENT_IDX)
//!
//! The driver owns `desc` and `avail`; the device owns `used`. The event fields
//! are reserved here but laid out, so a queue that later negotiates EVENT_IDX
//! only has to stop treating them as padding.
//!
//! `Queue` is a driver's queue: it owns a free list threaded through the
//! descriptors' `next` fields, so `add`/`reclaim` never scan. The device end of
//! the same ring (a hypervisor or a host backend) walks the published chains
//! directly; the layout is fixed so both ends agree without sharing code.
//!
//! Only the MMIO transport is described here. Virtio-over-PCI carries the same
//! rings behind a different register interface and is out of scope until dnu
//! enumerates PCI.
//!
//! This file is a module, not a type: it exposes `Queue`, `Mmio`, and the
//! constants a virtio driver shares.

const std = @import("std");

/// max_num is the largest queue `Queue` accepts. Ring indices are 16 bits and a
/// queue cannot have more in-flight descriptors than it can tell apart, so the
/// practical bound is half the `u16` space.
pub const max_num: u16 = 1 << 15;

/// desc_align is the alignment the virtio spec requires of the descriptor
/// table, and so of the queue's memory.
pub const desc_align: usize = 16;

// ---- descriptor table -----------------------------------------------------

/// DescFlag is the bit set of a descriptor's `flags` field.
pub const DescFlag = struct {
    /// next: `next` names the next descriptor in the chain.
    pub const next: u16 = 1;
    /// write: the device writes the buffer and the guest reads the result.
    pub const write: u16 = 2;
    /// indirect: the descriptor points at an indirect descriptor table.
    /// `Queue.add` never builds one, but a reader must not mistake the flag.
    pub const indirect: u16 = 4;
};

/// avail_f_no_interrupt is the available ring's flag that asks the device not
/// to interrupt the driver when it consumes entries. It is only meaningful
/// without EVENT_IDX.
pub const avail_f_no_interrupt: u16 = 1;

/// used_f_no_notify is the used ring's flag that asks the driver not to notify
/// the device when it publishes entries. It is only meaningful without
/// EVENT_IDX.
pub const used_f_no_notify: u16 = 1;

/// needEvent is the EVENT_IDX predicate both ends share: given the event index
/// the peer asked for, and the ring index before and after a batch, it reports
/// whether the ring crossed the event. The subtraction wraps at 16 bits, so the
/// comparison stays correct across an index wrap.
pub fn needEvent(event: u16, new_idx: u16, old_idx: u16) bool {
    return @as(u16, new_idx -% event -% 1) < new_idx -% old_idx;
}

/// Desc is one split-virtqueue descriptor. It is `extern` because the device
/// reads the same 16 bytes out of the guest's memory.
pub const Desc = extern struct {
    /// addr is the buffer's address as the device sees it: a guest physical
    /// address.
    addr: u64 = 0,
    /// len is the buffer's length in bytes.
    len: u32 = 0,
    /// flags is a `DescFlag` bitset.
    flags: u16 = 0,
    /// next is the next descriptor when `DescFlag.next` is set.
    next: u16 = 0,
};

/// UsedElem is one entry of the used ring: the head of a chain the device
/// finished and how many bytes it wrote into the chain's writable buffers.
pub const UsedElem = extern struct {
    id: u32 = 0,
    len: u32 = 0,
};

// ---- split virtqueue ------------------------------------------------------

/// Buf is one buffer in a descriptor chain, as the driver offers it.
pub const Buf = struct {
    /// addr is the device-visible (guest physical) address of the buffer.
    addr: u64,
    /// len is the buffer's length in bytes.
    len: u32,
    /// device_writes selects the direction: true means the device fills the
    /// buffer and the guest reads it (VIRTQ_DESC_F_WRITE); false means the
    /// guest wrote it for the device to read.
    device_writes: bool = false,
};

/// InitError is why a buffer cannot back a `Queue`.
pub const InitError = error{
    /// The queue size is zero or larger than `max_num`.
    BadQueueSize,
    /// The buffer is smaller than `size(num)`.
    BadStorageSize,
    /// The buffer is not 16-byte aligned, so the descriptor table is not.
    MisalignedStorage,
};

/// Queue is one split virtqueue that the driver owns. It is a view: the rings
/// live in the caller's memory, which must also be reachable by the device as
/// the same physical pages.
///
/// The `desc`, `avail`, and `used` pointers are computed from the queue's
/// memory by `init`; the caller reads them back with `addrs` to program the
/// transport. `next_avail` mirrors the driver's own write of `avail.idx`, and
/// `last_used` mirrors how far the driver has drained `used.idx`.
pub const Queue = struct {
    /// num is the number of descriptors, and therefore ring entries.
    num: u16,
    /// desc views the descriptor table.
    desc: [*]Desc,
    /// avail views the available ring (the driver's ring).
    avail: [*]u8,
    /// used views the used ring (the device's ring).
    used: [*]u8,
    /// free_head is the first free descriptor, or meaningless while
    /// `free_count` is zero.
    free_head: u16,
    /// free_count is how many descriptors are free.
    free_count: u16,
    /// next_avail is the value `avail.idx` will take for the next `publish`.
    next_avail: u16,
    /// last_used is the value of `used.idx` the driver has drained to.
    last_used: u16,

    /// size is the bytes a queue of `num` entries needs: the descriptor table,
    /// the available ring, and the used ring, each aligned.
    pub fn size(num: u16) usize {
        return usedOffset(num) + usedBytes(num);
    }

    /// addrs returns the three device-visible addresses of a queue of `num`
    /// entries whose memory starts at physical `base`. The caller writes them
    /// to the transport with `Mmio.configure`.
    pub fn addrs(num: u16, base: u64) Addrs {
        return .{
            .desc = base + descOffset(),
            .driver = base + availOffset(num),
            .device = base + usedOffset(num),
        };
    }

    /// init views `mem` as a `num`-entry split ring and initializes it for the
    /// driver: the ring headers are zeroed and every descriptor is linked into
    /// the free list. The buffer must be at least `size(num)` bytes and
    /// `desc_align`-aligned. Any bytes past the ring are left alone.
    pub fn init(mem: []u8, num: u16) InitError!Queue {
        if (num == 0 or num > max_num) return error.BadQueueSize;
        if (mem.len < size(num)) return error.BadStorageSize;
        if (@intFromPtr(mem.ptr) % desc_align != 0) return error.MisalignedStorage;

        const base = mem.ptr;
        const q = Queue{
            .num = num,
            .desc = @ptrCast(@alignCast(base + descOffset())),
            .avail = base + availOffset(num),
            .used = base + usedOffset(num),
            .free_head = 0,
            .free_count = num,
            .next_avail = 0,
            .last_used = 0,
        };
        @memset(q.avail[0..4], 0);
        @memset(q.used[0..4], 0);
        for (0..num) |i| {
            q.desc[i] = .{ .next = if (i + 1 < num) @intCast(i + 1) else 0 };
        }
        return q;
    }

    /// add builds a descriptor chain over `segments` and returns its head, or
    /// null when fewer than `segments.len` descriptors are free. The chain is
    /// invisible to the device until `publish`.
    pub fn add(self: *Queue, segments: []const Buf) ?u16 {
        if (segments.len == 0 or segments.len > @as(usize, self.free_count)) return null;

        const head = self.free_head;
        var idx = head;
        for (segments, 0..) |seg, i| {
            const d = &self.desc[idx];
            const free_next = d.next; // the free-list link, before it is reused
            d.addr = seg.addr;
            d.len = seg.len;
            d.flags = if (seg.device_writes) DescFlag.write else 0;
            if (i + 1 < segments.len) {
                d.flags |= DescFlag.next;
                d.next = free_next;
                idx = free_next;
            } else {
                // The chain ends here. `next` is not read by the device or by
                // `reclaim` while `DescFlag.next` is clear, but clearing it
                // keeps a stale free-list link from looking meaningful.
                d.next = 0;
                self.free_head = free_next;
            }
        }
        self.free_count -= @intCast(segments.len);
        return head;
    }

    /// publish appends `head` to the available ring and makes it visible to the
    /// device. The store to `avail.idx` is a release, so every descriptor and
    /// ring entry the driver wrote before it is visible too. The caller must
    /// decide whether to notify: see `needKick`.
    pub fn publish(self: *Queue, head: u16) void {
        self.availRing()[self.next_avail % self.num] = head;
        self.next_avail +%= 1;
        @atomicStore(u16, self.availIdxPtr(), self.next_avail, .release);
    }

    /// needKick reports whether the device should be notified after a publish
    /// that took the available index from `old` to its current value. With
    /// EVENT_IDX it is the device's `avail_event`; without it, notification is
    /// unconditional unless the device set `used_f_no_notify`.
    pub fn needKick(self: Queue, old: u16, event_idx: bool) bool {
        if (event_idx) return needEvent(self.availEvent(), self.availIdx(), old);
        return self.usedFlags() & used_f_no_notify == 0;
    }

    /// addIndirect allocates one descriptor that points at an indirect table of
    /// `count` descriptors starting at the device-visible `table_addr`. It
    /// returns the head, or null when no descriptor is free. `buildIndirect`
    /// fills the table.
    pub fn addIndirect(self: *Queue, table_addr: u64, count: u16) ?u16 {
        if (self.free_count == 0 or count == 0) return null;
        const head = self.free_head;
        const d = &self.desc[head];
        const free_next = d.next;
        d.addr = table_addr;
        d.len = @as(u32, count) * @sizeOf(Desc);
        d.flags = DescFlag.indirect;
        d.next = 0;
        self.free_head = free_next;
        self.free_count -= 1;
        return head;
    }

    /// pop returns the next completed chain, or null when the used ring is
    /// empty. The acquire load of `used.idx` makes the device's writes to the
    /// ring entry visible before the driver reads it. The caller must `reclaim`
    /// the returned head to reuse its descriptors.
    pub fn pop(self: *Queue) ?UsedElem {
        const idx = @atomicLoad(u16, self.usedIdxPtr(), .acquire);
        if (idx == self.last_used) return null;
        const elem = self.usedRing()[self.last_used % self.num];
        self.last_used +%= 1;
        return elem;
    }

    /// reclaim returns a completed chain's descriptors to the free list. It is
    /// `add`'s inverse; call it once for each `pop`ped head.
    pub fn reclaim(self: *Queue, head: u16) void {
        var idx = head;
        var hops: u16 = 0;
        while (hops < self.num) : (hops += 1) {
            const d = &self.desc[idx];
            const more = d.flags & DescFlag.next != 0;
            const next = d.next;
            d.flags = 0;
            d.next = self.free_head;
            self.free_head = idx;
            self.free_count += 1;
            if (!more) break;
            idx = next;
        }
    }

    /// descAt views descriptor `i`, for a device end or a test that walks a
    /// chain itself.
    pub fn descAt(self: Queue, i: u16) *Desc {
        return &self.desc[i];
    }

    /// availIdx is the driver's published `avail.idx`.
    pub fn availIdx(self: Queue) u16 {
        return @atomicLoad(u16, self.availIdxPtr(), .acquire);
    }

    /// usedIdx is the device's published `used.idx`.
    pub fn usedIdx(self: Queue) u16 {
        return @atomicLoad(u16, self.usedIdxPtr(), .acquire);
    }

    /// availRing views the available ring's entries.
    pub fn availRing(self: Queue) [*]u16 {
        return @ptrCast(@alignCast(self.avail + 4));
    }

    /// availWord and usedWord view each ring header as one 32-bit word: the
    /// flags and index together. A waiter parks on the pair through `std.Io`,
    /// and the peer wakes it after advancing the index. The ring base is always
    /// four-byte aligned, so the word is a valid futex.
    pub fn availWord(self: Queue) *u32 {
        return @ptrCast(@alignCast(self.avail));
    }

    pub fn usedWord(self: Queue) *u32 {
        return @ptrCast(@alignCast(self.used));
    }

    /// usedRing views the used ring's entries.
    pub fn usedRing(self: Queue) [*]UsedElem {
        return @ptrCast(@alignCast(self.used + 4));
    }

    fn availFlagsPtr(self: Queue) *u16 {
        return @ptrCast(@alignCast(self.avail));
    }

    fn usedFlagsPtr(self: Queue) *u16 {
        return @ptrCast(@alignCast(self.used));
    }

    fn availIdxPtr(self: Queue) *u16 {
        return @ptrCast(@alignCast(self.avail + 2));
    }

    fn usedIdxPtr(self: Queue) *u16 {
        return @ptrCast(@alignCast(self.used + 2));
    }

    /// availFlags and setAvailFlags view the available ring's flags word.
    pub fn availFlags(self: Queue) u16 {
        return @atomicLoad(u16, self.availFlagsPtr(), .acquire);
    }

    pub fn setAvailFlags(self: Queue, flags: u16) void {
        @atomicStore(u16, self.availFlagsPtr(), flags, .release);
    }

    /// usedFlags views the used ring's flags word, which the device writes to
    /// suppress driver kicks.
    pub fn usedFlags(self: Queue) u16 {
        return @atomicLoad(u16, self.usedFlagsPtr(), .acquire);
    }

    /// usedEvent is the available ring's `used_event`: the driver's request for
    /// when the device should interrupt. It is meaningful only with EVENT_IDX.
    pub fn usedEvent(self: Queue) u16 {
        return @atomicLoad(u16, self.usedEventPtr(), .acquire);
    }

    /// setUsedEvent records the index at which the driver wants an interrupt.
    pub fn setUsedEvent(self: Queue, event: u16) void {
        @atomicStore(u16, self.usedEventPtr(), event, .release);
    }

    /// availEvent is the used ring's `avail_event`: the device's request for
    /// when the driver should kick. It is meaningful only with EVENT_IDX.
    pub fn availEvent(self: Queue) u16 {
        return @atomicLoad(u16, self.availEventPtr(), .acquire);
    }

    /// setAvailEvent records the index at which the device wants a kick.
    pub fn setAvailEvent(self: Queue, event: u16) void {
        @atomicStore(u16, self.availEventPtr(), event, .release);
    }

    fn usedEventPtr(self: Queue) *u16 {
        return @ptrCast(@alignCast(self.avail + 4 + 2 * @as(usize, self.num)));
    }

    fn availEventPtr(self: Queue) *u16 {
        return @ptrCast(@alignCast(self.used + 4 + 8 * @as(usize, self.num)));
    }
};

/// buildIndirect writes `segments` into `table` as a descriptor chain and
/// returns the number of descriptors it used. The table lives in device-visible
/// memory; `Queue.addIndirect` points a head descriptor at it.
pub fn buildIndirect(table: []Desc, segments: []const Buf) u16 {
    for (segments, 0..) |seg, i| {
        table[i] = .{
            .addr = seg.addr,
            .len = seg.len,
            .flags = (if (seg.device_writes) DescFlag.write else 0) |
                (if (i + 1 < segments.len) DescFlag.next else 0),
            .next = @intCast(i + 1),
        };
    }
    return @intCast(segments.len);
}

/// Device is the other end of a split virtqueue: the view a hypervisor or an
/// in-guest backend uses to take published chains and return them used. It
/// shares the ring layout with `Queue` but keeps its own cursor into the
/// available ring, so the two ends never share state.
pub const Device = struct {
    /// num is the number of descriptors, matching the driver's queue.
    num: u16,
    /// desc, avail, and used view the same three regions `Queue` does.
    desc: [*]Desc,
    avail: [*]u8,
    used: [*]u8,
    /// last_avail is how many available entries the device has consumed.
    last_avail: u16,

    /// attach views the ring already initialized by a `Queue`. It does not
    /// touch the memory, so it can be called after the driver has started.
    pub fn attach(mem: []u8, num: u16, last_avail: u16) InitError!Device {
        if (num == 0 or num > max_num) return error.BadQueueSize;
        if (mem.len < Queue.size(num)) return error.BadStorageSize;
        if (@intFromPtr(mem.ptr) % desc_align != 0) return error.MisalignedStorage;
        const base = mem.ptr;
        return .{
            .num = num,
            .desc = @ptrCast(@alignCast(base + descOffset())),
            .avail = base + availOffset(num),
            .used = base + usedOffset(num),
            .last_avail = last_avail,
        };
    }

    /// popAvail takes the next published chain's head, or null when the driver
    /// has published nothing new.
    pub fn popAvail(self: *Device) ?u16 {
        const idx = @atomicLoad(u16, self.availIdxPtr(), .acquire);
        if (idx == self.last_avail) return null;
        const head = self.availRing()[self.last_avail % self.num];
        self.last_avail +%= 1;
        return head;
    }

    /// pushUsed returns `head` to the used ring with the number of bytes the
    /// device wrote, making it visible with a release store. The caller decides
    /// whether to interrupt: see `needInterrupt`.
    pub fn pushUsed(self: *Device, head: u16, len: u32) void {
        const idx = @atomicLoad(u16, self.usedIdxPtr(), .acquire);
        self.usedRing()[idx % self.num] = .{ .id = head, .len = len };
        @atomicStore(u16, self.usedIdxPtr(), idx +% 1, .release);
    }

    /// needInterrupt reports whether the driver should be interrupted after a
    /// batch that took the used index from `old` to its current value. With
    /// EVENT_IDX it is the driver's `used_event`; without it, an interrupt is
    /// sent unless the driver set `avail_f_no_interrupt`.
    pub fn needInterrupt(self: Device, old: u16, event_idx: bool) bool {
        if (event_idx) return needEvent(self.usedEvent(), self.usedIdx(), old);
        return self.availFlags() & avail_f_no_interrupt == 0;
    }

    /// descAt views descriptor `i`.
    pub fn descAt(self: Device, i: u16) *Desc {
        return &self.desc[i];
    }

    /// availRing and usedRing view the rings' entries.
    pub fn availRing(self: Device) [*]u16 {
        return @ptrCast(@alignCast(self.avail + 4));
    }

    pub fn usedRing(self: Device) [*]UsedElem {
        return @ptrCast(@alignCast(self.used + 4));
    }

    /// availWord and usedWord view each ring header as one 32-bit word, the
    /// futex the other end parks on. The device waits on `availWord` and wakes
    /// `usedWord` after `pushUsed`.
    pub fn availWord(self: Device) *u32 {
        return @ptrCast(@alignCast(self.avail));
    }

    pub fn usedWord(self: Device) *u32 {
        return @ptrCast(@alignCast(self.used));
    }

    /// availFlags and usedEvent view the driver's words the device must obey.
    pub fn availFlags(self: Device) u16 {
        return @atomicLoad(u16, self.availFlagsPtr(), .acquire);
    }

    pub fn usedEvent(self: Device) u16 {
        return @atomicLoad(u16, self.usedEventPtr(), .acquire);
    }

    pub fn usedIdx(self: Device) u16 {
        return @atomicLoad(u16, self.usedIdxPtr(), .acquire);
    }

    fn availFlagsPtr(self: Device) *u16 {
        return @ptrCast(@alignCast(self.avail));
    }

    fn availIdxPtr(self: Device) *u16 {
        return @ptrCast(@alignCast(self.avail + 2));
    }

    fn usedIdxPtr(self: Device) *u16 {
        return @ptrCast(@alignCast(self.used + 2));
    }

    fn usedEventPtr(self: Device) *u16 {
        return @ptrCast(@alignCast(self.avail + 4 + 2 * @as(usize, self.num)));
    }
};

/// descOffset is where the descriptor table starts: the queue's base.
fn descOffset() usize {
    return 0;
}

/// availOffset is where the available ring starts: after the descriptor table,
/// two-byte aligned.
fn availOffset(num: u16) usize {
    return std.mem.alignForward(usize, @as(usize, num) * @sizeOf(Desc), 2);
}

/// usedOffset is where the used ring starts: after the available ring,
/// four-byte aligned so its `u32`-bearing entries are natural.
fn usedOffset(num: u16) usize {
    return std.mem.alignForward(usize, availOffset(num) + availBytes(num), 4);
}

/// availBytes is the available ring's size: flags, idx, the entries, and the
/// optional event field.
fn availBytes(num: u16) usize {
    return 6 + 2 * @as(usize, num);
}

/// usedBytes is the used ring's size: flags, idx, the entries, and the
/// optional event field.
fn usedBytes(num: u16) usize {
    return 6 + 8 * @as(usize, num);
}

// ---- mmio transport -------------------------------------------------------

/// magic is the "virt" signature at register 0x000.
pub const magic: u32 = 0x74726976;

/// version_modern is the virtio 1.x MMIO interface; `version_legacy` is the
/// pre-1.0 one, whose register layout differs and is not implemented here.
pub const version_modern: u32 = 2;
pub const version_legacy: u32 = 1;

/// Status is the bit set of the device status register.
pub const Status = struct {
    /// acknowledge: the driver has found the device.
    pub const acknowledge: u32 = 1;
    /// driver: the driver knows how to drive it.
    pub const driver: u32 = 2;
    /// driver_ok: the driver is ready and the device may use the queues.
    pub const driver_ok: u32 = 4;
    /// features_ok: the driver accepts the negotiated feature set.
    pub const features_ok: u32 = 8;
    /// needs_reset: the device has noticed a driver error and wants a reset.
    pub const needs_reset: u32 = 64;
    /// failed: the driver has given up.
    pub const failed: u32 = 128;
};

/// Feature is the bit set of the 64-bit device feature field. Only the general
/// bits are named; device-specific bits belong to the device.
pub const Feature = struct {
    /// ring_indirect_desc: the device understands indirect descriptor tables.
    pub const ring_indirect_desc: u64 = 1 << 28;
    /// ring_event_idx: the driver and device use the rings' event fields
    /// instead of always notifying.
    pub const ring_event_idx: u64 = 1 << 29;
    /// version_1: the device follows virtio 1.x, so the driver must offer it.
    pub const version_1: u64 = 1 << 32;
};

/// interrupt_used is set in `interrupt_status` when the device has added to a
/// used ring.
pub const interrupt_used: u32 = 1;
/// interrupt_config is set in `interrupt_status` when the device config
/// changed.
pub const interrupt_config: u32 = 2;

/// Addrs are the three device-visible addresses of one split ring: the
/// descriptor table, the driver's (available) ring, and the device's (used)
/// ring.
pub const Addrs = struct {
    desc: u64,
    driver: u64,
    device: u64,
};

/// SetupError is why a queue cannot be configured on the transport.
pub const SetupError = error{
    /// The requested size exceeds the device's `queue_num_max`.
    QueueTooBig,
    /// The queue is already ready and must be reset first.
    AlreadyReady,
};

/// Mmio is a virtio-mmio register block (virtio 1.x, version 2). It is
/// `extern` because the register offsets are the transport's; the environment
/// maps it at a device address and `initAt` views it there.
pub const Mmio = extern struct {
    magic: u32,
    version: u32,
    device_id: u32,
    vendor_id: u32,
    device_features: u32,
    device_features_sel: u32,
    _reserved0: [2]u32,
    driver_features: u32,
    driver_features_sel: u32,
    _reserved1: [2]u32,
    queue_sel: u32,
    queue_num_max: u32,
    queue_num: u32,
    _reserved2: [2]u32,
    queue_ready: u32,
    _reserved3: [2]u32,
    queue_notify: u32,
    _reserved4: [3]u32,
    interrupt_status: u32,
    interrupt_ack: u32,
    _reserved5: [2]u32,
    status: u32,
    _reserved6: [3]u32,
    queue_desc_low: u32,
    queue_desc_high: u32,
    _reserved7: [2]u32,
    queue_driver_low: u32,
    queue_driver_high: u32,
    _reserved8: [2]u32,
    queue_device_low: u32,
    queue_device_high: u32,
    _reserved9: [21]u32,
    config_generation: u32,
    config: [0]u8,

    /// initAt views the register block at `x`. The address must be mapped and
    /// four-byte aligned, which a device mapping is.
    pub fn initAt(x: *anyopaque) *volatile Mmio {
        return @ptrCast(@alignCast(x));
    }

    /// readDeviceFeatures reads the whole 64-bit feature set through the two
    /// selector halves.
    pub fn readDeviceFeatures(self: *volatile Mmio) u64 {
        self.device_features_sel = 0;
        const lo: u64 = self.device_features;
        self.device_features_sel = 1;
        const hi: u64 = self.device_features;
        return (hi << 32) | lo;
    }

    /// writeDriverFeatures writes the feature set the driver accepts, through
    /// the two selector halves.
    pub fn writeDriverFeatures(self: *volatile Mmio, features: u64) void {
        self.driver_features_sel = 0;
        self.driver_features = @truncate(features);
        self.driver_features_sel = 1;
        self.driver_features = @truncate(features >> 32);
    }

    /// readStatus returns the device status register.
    pub fn readStatus(self: *volatile Mmio) u32 {
        return self.status;
    }

    /// writeStatus writes the device status register.
    pub fn writeStatus(self: *volatile Mmio, status: u32) void {
        self.status = status;
    }

    /// selectQueue selects the queue every later queue register acts on.
    pub fn selectQueue(self: *volatile Mmio, index: u32) void {
        self.queue_sel = index;
    }

    /// queueMax is the selected queue's maximum size.
    pub fn queueMax(self: *volatile Mmio) u32 {
        return self.queue_num_max;
    }

    /// readQueueReady reports whether the selected queue is ready.
    pub fn readQueueReady(self: *volatile Mmio) bool {
        return self.queue_ready != 0;
    }

    /// notifyQueue tells the device queue `index` has new available buffers.
    pub fn notifyQueue(self: *volatile Mmio, index: u32) void {
        self.queue_notify = index;
    }

    /// readInterruptStatus returns the pending interrupt bits.
    pub fn readInterruptStatus(self: *volatile Mmio) u32 {
        return self.interrupt_status;
    }

    /// ackInterrupt clears the interrupt bits the driver has handled.
    pub fn ackInterrupt(self: *volatile Mmio, bits: u32) void {
        self.interrupt_ack = bits;
    }

    /// configGeneration is bumped whenever the device configuration changes.
    /// A driver re-reads `config` when the generation moves.
    pub fn configGeneration(self: *volatile Mmio) u32 {
        return self.config_generation;
    }

    /// configure writes `num` and the ring addresses for queue `index`, then
    /// marks the queue ready. It checks the device's maximum size and refuses
    /// to reconfigure a queue that is already ready.
    pub fn configure(self: *volatile Mmio, index: u32, num: u16, addrs: Addrs) SetupError!void {
        self.selectQueue(index);
        if (@as(u32, num) > self.queueMax()) return error.QueueTooBig;
        if (self.readQueueReady()) return error.AlreadyReady;
        self.queue_num = num;
        self.setQueueAddrs(addrs);
        self.queue_ready = 1;
    }

    /// setQueueAddrs writes the three ring addresses of the selected queue.
    pub fn setQueueAddrs(self: *volatile Mmio, addrs: Addrs) void {
        self.queue_desc_low = @truncate(addrs.desc);
        self.queue_desc_high = @truncate(addrs.desc >> 32);
        self.queue_driver_low = @truncate(addrs.driver);
        self.queue_driver_high = @truncate(addrs.driver >> 32);
        self.queue_device_low = @truncate(addrs.device);
        self.queue_device_high = @truncate(addrs.device >> 32);
    }

    /// readConfig copies `out.len` bytes of the device configuration starting
    /// at `off`. A driver re-reads when `configGeneration` moves.
    pub fn readConfig(self: *volatile Mmio, off: usize, out: []u8) void {
        const base: [*]volatile u8 = @ptrFromInt(@intFromPtr(self) + config_offset);
        for (out, 0..) |*b, i| b.* = base[off + i];
    }

    /// writeConfig copies `bytes` into the device configuration at `off`. Few
    /// devices accept config writes; the ones that do (virtio-net) use this.
    pub fn writeConfig(self: *volatile Mmio, off: usize, bytes: []const u8) void {
        const base: [*]volatile u8 = @ptrFromInt(@intFromPtr(self) + config_offset);
        for (bytes, 0..) |b, i| base[off + i] = b;
    }
};

/// config_offset is where the device-specific configuration window starts in
/// the MMIO register block.
pub const config_offset: usize = 0x100;

/// Virtqueue binds a `Queue` to the transport queue it lives on: the device's
/// MMIO block, the queue index, and whether the two ends negotiated EVENT_IDX.
/// It is the driver's convenience layer; the raw `Queue` stays available for a
/// device end or a caller that wants to place the addresses itself.
pub const Virtqueue = struct {
    queue: Queue,
    mmio: *volatile Mmio,
    index: u32,
    /// event_idx selects notification suppression; the driver must have
    /// negotiated `Feature.ring_event_idx` for it to take effect.
    event_idx: bool,

    /// init lays the ring in `mem` and binds it to `mmio` queue `index`. It
    /// does not program the transport: call `configure` once the ring's
    /// physical base is known.
    pub fn init(mmio: *volatile Mmio, index: u32, mem: []u8, num: u16, event_idx: bool) InitError!Virtqueue {
        return .{
            .queue = try Queue.init(mem, num),
            .mmio = mmio,
            .index = index,
            .event_idx = event_idx,
        };
    }

    /// configure writes the queue size and ring addresses to the transport and
    /// marks the queue ready. `base` is the device-visible address of the
    /// queue's memory.
    pub fn configure(self: *Virtqueue, base: u64) SetupError!void {
        try self.mmio.configure(self.index, self.queue.num, Queue.addrs(self.queue.num, base));
    }

    /// add builds a chain, publishes it, and notifies the device when the
    /// suppression rules say to. It returns the head, or null when the queue is
    /// full.
    pub fn add(self: *Virtqueue, segments: []const Buf) ?u16 {
        const old = self.queue.availIdx();
        const head = self.queue.add(segments) orelse return null;
        self.queue.publish(head);
        if (self.queue.needKick(old, self.event_idx)) self.mmio.notifyQueue(self.index);
        return head;
    }

    /// addIndirect is `add` through an indirect table the caller filled with
    /// `buildIndirect`, then published.
    pub fn addIndirect(self: *Virtqueue, table_addr: u64, count: u16) ?u16 {
        const old = self.queue.availIdx();
        const head = self.queue.addIndirect(table_addr, count) orelse return null;
        self.queue.publish(head);
        if (self.queue.needKick(old, self.event_idx)) self.mmio.notifyQueue(self.index);
        return head;
    }

    /// pop takes the next completed chain, or null when none is ready.
    pub fn pop(self: *Virtqueue) ?UsedElem {
        return self.queue.pop();
    }

    /// usedWord is the used ring's header word, the value `waitUsed` parks on.
    pub fn usedWord(self: Virtqueue) u32 {
        return @atomicLoad(u32, self.queue.usedWord(), .acquire);
    }

    /// waitUsed parks through `io` until the used ring header moves from
    /// `expect`; it is a cancelation point. Only a device that can wake the word
    /// makes it return: an in-guest server that calls `io.futexWake` after
    /// `pushUsed`, or a kernel interrupt handler that does the same. A standard
    /// QEMU device does neither, so its driver polls `pop` instead.
    pub fn waitUsed(self: Virtqueue, io: std.Io, expect: u32) std.Io.Cancelable!void {
        try io.futexWait(u32, self.queue.usedWord(), expect);
    }

    /// reclaim returns a completed chain's descriptors to the free list.
    pub fn reclaim(self: *Virtqueue, head: u16) void {
        self.queue.reclaim(head);
    }
};
