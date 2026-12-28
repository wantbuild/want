//! virtio_blk is the guest side of a virtio block device: the modern virtio
//! request queue protocol and a client that issues read, write, and flush
//! requests over it.
//!
//! The device is supplied by the environment (for example QEMU's
//! virtio-blk-device over virtio-mmio). The client owns one queue and one
//! device-visible staging region: callers copy data through the staging
//! buffer, so the transport only needs one known physical base, not arbitrary
//! caller buffer addresses.

const std = @import("std");
const dev = @import("dnu/dev");
const virtio = dev.virtio;

pub const device_id: u32 = 2;
pub const request_queue: u32 = 0;
pub const sector_bytes: u32 = 512;
pub const max_transfer: usize = 64 * 1024;
pub const queue_num: u16 = 16;

pub const Feature = struct {
    pub const version_1: u64 = 1 << 32;
    pub const ro: u64 = 1 << 5;
    pub const flush: u64 = 1 << 9;
};

/// RequestType is `enum virtio_blk_req_type`.
pub const RequestType = enum(u32) {
    in = 0,
    out = 1,
    flush = 4,
    get_id = 8,
    discard = 11,
    write_zeroes = 13,
    _,
};

/// BlkReq is `struct virtio_blk_req`.
pub const BlkReq = extern struct {
    type: u32 = 0,
    reserved: u32 = 0,
    sector: u64 = 0,
};

/// Status is the one-byte request result.
pub const Status = enum(u8) {
    ok = 0,
    ioerr = 1,
    unsupp = 2,
    _,
};

pub const Error = error{
    NotModern,
    NotBlockDevice,
    FeaturesRejected,
    QueueFull,
    ReadOnly,
    Unsupported,
    Io,
    BadStatus,
    OutOfRange,
    TooLarge,
};

/// Layout is the fixed arrangement of the client's DMA region: the split ring,
/// the request header and status byte, then the staging data buffer.
pub const Layout = struct {
    pub const ring_off: usize = 0;
    pub const ring_bytes: usize = std.mem.alignForward(usize, virtio.Queue.size(queue_num), 16);
    pub const req_off: usize = ring_bytes;
    pub const status_off: usize = req_off + @sizeOf(BlkReq);
    pub const data_off: usize = std.mem.alignForward(usize, status_off + 1, sector_bytes);
    pub const total: usize = data_off + max_transfer;

    pub fn ring(region: []u8) []u8 {
        return region[ring_off..][0..ring_bytes];
    }
};

/// Client is the guest-side driver for one virtio block device.
pub const Client = struct {
    mmio: *volatile virtio.Mmio,
    queue: virtio.Queue,
    req: *BlkReq,
    status: *u8,
    data: []u8,
    req_addr: u64,
    status_addr: u64,
    data_addr: u64,
    capacity_sectors: u64 = 0,
    read_only: bool = false,
    supports_flush: bool = false,
    last_status: Status = .ok,
    mu: std.Io.Mutex = .init,

    /// initAt resets and negotiates `mmio`, configures queue 0, and binds the
    /// client to a device-visible DMA region `region` whose physical base is
    /// `phys_base`.
    pub fn initAt(mmio: *volatile virtio.Mmio, region: []u8, phys_base: u64) !Client {
        if (mmio.magic != virtio.magic) return error.NotModern;
        if (mmio.device_id != device_id) return error.NotBlockDevice;
        if (mmio.version != virtio.version_modern) return error.NotModern;
        if (region.len < Layout.total) return error.TooLarge;
        if (@intFromPtr(region.ptr) % virtio.desc_align != 0) return error.Misaligned;

        const features = mmio.readDeviceFeatures();
        if (features & Feature.version_1 == 0) return error.NotModern;
        const want = features & (Feature.version_1 | Feature.ro | Feature.flush);

        mmio.writeStatus(0);
        mmio.writeStatus(virtio.Status.acknowledge);
        mmio.writeStatus(virtio.Status.acknowledge | virtio.Status.driver);
        mmio.writeDriverFeatures(want);
        mmio.writeStatus(virtio.Status.acknowledge | virtio.Status.driver | virtio.Status.features_ok);
        if (mmio.readStatus() & virtio.Status.features_ok == 0) return error.FeaturesRejected;

        const queue = try virtio.Queue.init(Layout.ring(region), queue_num);
        try mmio.configure(request_queue, queue_num, virtio.Queue.addrs(queue_num, phys_base + Layout.ring_off));
        mmio.writeStatus(virtio.Status.acknowledge | virtio.Status.driver | virtio.Status.features_ok | virtio.Status.driver_ok);

        const req: *BlkReq = @ptrCast(@alignCast(region.ptr + Layout.req_off));
        const status: *u8 = @ptrCast(region.ptr + Layout.status_off);
        var cap_bytes: [8]u8 = undefined;
        mmio.readConfig(0, &cap_bytes);
        const capacity_sectors = std.mem.readInt(u64, &cap_bytes, .little);

        return .{
            .mmio = mmio,
            .queue = queue,
            .req = req,
            .status = status,
            .data = region[Layout.data_off..][0..max_transfer],
            .req_addr = phys_base + Layout.req_off,
            .status_addr = phys_base + Layout.status_off,
            .data_addr = phys_base + Layout.data_off,
            .capacity_sectors = capacity_sectors,
            .read_only = want & Feature.ro != 0,
            .supports_flush = want & Feature.flush != 0,
        };
    }

    /// usedWord is the used-ring header word an IRQ should wake.
    pub fn usedWord(self: *Client) *u32 {
        return self.queue.usedWord();
    }

    pub fn capacitySectors(self: *const Client) u64 {
        return self.capacity_sectors;
    }

    /// capacity reports the device size in bytes.
    pub fn capacity(self: *const Client) u64 {
        return self.capacity_sectors * sector_bytes;
    }

    pub fn sectorSize(self: *const Client) u32 {
        _ = self;
        return sector_bytes;
    }

    pub fn isReadOnly(self: *const Client) bool {
        return self.read_only;
    }

    /// readAt fills `buf` from `offset`, handling byte offsets through the
    /// staged sector buffer.
    pub fn readAt(self: *Client, io: std.Io, offset: u64, buf: []u8) !void {
        try self.checkRange(offset, buf.len);
        if (buf.len == 0) return;
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        var at = offset;
        var dst = buf;
        if (at % sector_bytes != 0) {
            var tmp: [sector_bytes]u8 = undefined;
            try self.readSectorLocked(io, at / sector_bytes, &tmp);
            const skip: usize = @intCast(at % sector_bytes);
            const take = @min(dst.len, sector_bytes - skip);
            @memcpy(dst[0..take], tmp[skip..][0..take]);
            at += take;
            dst = dst[take..];
        }
        const full = dst.len - (dst.len % sector_bytes);
        if (full != 0) {
            try self.readSectorsLocked(io, at / sector_bytes, dst[0..full]);
            at += full;
            dst = dst[full..];
        }
        if (dst.len != 0) {
            var tmp: [sector_bytes]u8 = undefined;
            try self.readSectorLocked(io, at / sector_bytes, &tmp);
            @memcpy(dst, tmp[0..dst.len]);
        }
    }

    /// writeAt writes `data` at `offset`, using read-modify-write for
    /// non-sector-aligned edges.
    pub fn writeAt(self: *Client, io: std.Io, offset: u64, data: []const u8) !void {
        if (self.read_only) return error.ReadOnly;
        try self.checkRange(offset, data.len);
        if (data.len == 0) return;
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        var at = offset;
        var src = data;
        if (at % sector_bytes != 0) {
            var tmp: [sector_bytes]u8 = undefined;
            const sec = at / sector_bytes;
            try self.readSectorLocked(io, sec, &tmp);
            const skip: usize = @intCast(at % sector_bytes);
            const take = @min(src.len, sector_bytes - skip);
            @memcpy(tmp[skip..][0..take], src[0..take]);
            try self.writeSectorLocked(io, sec, &tmp);
            at += take;
            src = src[take..];
        }
        const full = src.len - (src.len % sector_bytes);
        if (full != 0) {
            try self.writeSectorsLocked(io, at / sector_bytes, src[0..full]);
            at += full;
            src = src[full..];
        }
        if (src.len != 0) {
            var tmp: [sector_bytes]u8 = undefined;
            const sec = at / sector_bytes;
            try self.readSectorLocked(io, sec, &tmp);
            @memcpy(tmp[0..src.len], src);
            try self.writeSectorLocked(io, sec, &tmp);
        }
    }

    /// flush asks the device to persist completed writes.
    pub fn flush(self: *Client, io: std.Io) !void {
        if (!self.supports_flush) return error.Unsupported;
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        try self.submitLocked(io, .flush, 0, 0, false);
    }

    fn checkRange(self: *const Client, offset: u64, len: usize) !void {
        const cap = self.capacity();
        const end = std.math.add(u64, offset, len) catch return error.OutOfRange;
        if (end > cap) return error.OutOfRange;
    }

    fn readSectorLocked(self: *Client, io: std.Io, sector: u64, out: *[sector_bytes]u8) !void {
        try self.submitLocked(io, .in, sector, sector_bytes, true);
        @memcpy(out, self.data[0..sector_bytes]);
    }

    fn writeSectorLocked(self: *Client, io: std.Io, sector: u64, bytes: *const [sector_bytes]u8) !void {
        @memcpy(self.data[0..sector_bytes], bytes);
        try self.submitLocked(io, .out, sector, sector_bytes, false);
    }

    fn readSectorsLocked(self: *Client, io: std.Io, first_sector: u64, dst: []u8) !void {
        var sector = first_sector;
        var out = dst;
        while (out.len != 0) {
            const n = @min(out.len, max_transfer);
            try self.submitLocked(io, .in, sector, n, true);
            @memcpy(out[0..n], self.data[0..n]);
            sector += n / sector_bytes;
            out = out[n..];
        }
    }

    fn writeSectorsLocked(self: *Client, io: std.Io, first_sector: u64, src: []const u8) !void {
        var sector = first_sector;
        var in = src;
        while (in.len != 0) {
            const n = @min(in.len, max_transfer);
            @memcpy(self.data[0..n], in[0..n]);
            try self.submitLocked(io, .out, sector, n, false);
            sector += n / sector_bytes;
            in = in[n..];
        }
    }

    fn submitLocked(self: *Client, io: std.Io, typ: RequestType, sector: u64, len: usize, device_writes_data: bool) !void {
        self.req.* = .{ .type = @backingInt(typ), .reserved = 0, .sector = sector };
        self.status.* = 0xff;

        var bufs: [3]virtio.Buf = undefined;
        var n: usize = 0;
        bufs[n] = .{ .addr = self.req_addr, .len = @sizeOf(BlkReq) };
        n += 1;
        if (len != 0) {
            bufs[n] = .{ .addr = self.data_addr, .len = @intCast(len), .device_writes = device_writes_data };
            n += 1;
        }
        bufs[n] = .{ .addr = self.status_addr, .len = 1, .device_writes = true };
        n += 1;

        // Clear any interrupt status left over from the previous completed
        // request before publishing this one.
        self.mmio.ackInterrupt(self.mmio.readInterruptStatus());
        const old = self.queue.availIdx();
        const head = self.queue.add(bufs[0..n]) orelse return error.QueueFull;
        self.queue.publish(head);
        if (self.queue.needKick(old, false)) self.mmio.notifyQueue(request_queue);

        while (true) {
            const expect = @atomicLoad(u32, self.queue.usedWord(), .acquire);
            if (self.queue.pop()) |elem| {
                self.queue.reclaim(@intCast(elem.id));
                self.mmio.ackInterrupt(self.mmio.readInterruptStatus());
                self.last_status = @enumFromInt(self.status.*);
                return switch (self.last_status) {
                    .ok => {},
                    .ioerr => error.Io,
                    .unsupp => error.Unsupported,
                    else => error.BadStatus,
                };
            }
            io.futexWait(u32, self.queue.usedWord(), expect) catch {};
            self.mmio.ackInterrupt(self.mmio.readInterruptStatus());
        }
    }
};
