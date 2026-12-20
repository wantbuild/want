//! vhost_net.zig is a vhost-user-net backend: crosvm attaches a guest
//! virtio-net device to it (via `--vhost-user type=net,socket=...`) and the
//! backend moves Ethernet frames between the guest's virtqueues and the
//! userspace IPv4 stack in `usnet`.
//!
//! The wire protocol is the standard vhost-user one (see the pinned crosvm's
//! `third_party/vmm_vhost/src/message.rs`): a 12-byte native-endian header
//! `{u32 request; u32 flags; u32 size}`, `size` bytes of payload, and any file
//! descriptors in SCM_RIGHTS ancillary data. We negotiate the virtio features
//! and the `CONFIG` protocol feature, map the guest memory passed in
//! `SET_MEM_TABLE`, and record the two vrings (0 = receive/host->guest,
//! 1 = transmit/guest->host). crosvm sends the vring base addresses as host
//! userspace addresses (it calls `get_host_address`), so those are matched
//! against each region's `user_addr`, while the descriptor `addr` fields the
//! guest writes are guest physical addresses and are matched against `gpa`.
//!
//! Two threads run per interface. The connection thread owns the socket: it
//! performs negotiation, then services control messages (GET_CONFIG and
//! friends) and the transmit kick, signalling an eventfd whenever the guest
//! has offered new transmit buffers. The proxy thread calls `usnet.run` with a
//! Transport whose fd is that eventfd: `recv` drains the guest's transmit
//! queue into IPv4 packets, and `send` writes host packets into the guest's
//! receive queue. Guest memory and the vring addresses are fixed at setup, so
//! the two threads only share the rings with the usual virtio release/acquire
//! ordering.
const std = @import("std");
const linux = std.os.linux;
const usnet = @import("usnet");

/// Virtio feature bits we advertise/understand.
const VIRTIO_NET_F_MAC: u64 = 1 << 5;
const VIRTIO_NET_F_STATUS: u64 = 1 << 16;
const VIRTIO_F_VERSION_1: u64 = 1 << 32;
const VHOST_USER_F_PROTOCOL_FEATURES: u64 = 1 << 30;

/// vhost-user protocol features. We advertise CONFIG so crosvm may read the
/// device config (the MAC), and REPLY_ACK is deliberately absent: crosvm then
/// never sets `need_reply`, so no acknowledgement messages are required.
const VHOST_USER_PROTOCOL_F_CONFIG: u64 = 1 << 9;

/// vhost-user config space is offset 0x100..0x1000 in the protocol's world.
const VHOST_USER_CONFIG_OFFSET: u32 = 0x100;
const VHOST_USER_CONFIG_SIZE: u32 = 0x1000;

/// The virtio-net config space we serve (see the virtio spec): mac[6], status
/// u16, max_virtqueue_pairs u16, mtu u16. The guest sees this at device config
/// offset 0; crosvm asks for `offset + 0x100` over the protocol.
const virtio_net_config = [_]u8{
    0x02, 0x00, 0x00, 0x00, 0x00, 0x02, // mac
    0x01, 0x00, // status: VIRTIO_NET_S_LINK_UP
    0x01, 0x00, // max_virtqueue_pairs
    0xdc, 0x05, // mtu = 1500
};

/// Our gateway MAC, used as the source of every frame we send to the guest.
const gateway_mac = [6]u8{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x02 };

/// crosvm's request codes (FrontendReq).
const Req = enum(u32) {
    get_features = 1,
    set_features = 2,
    set_owner = 3,
    reset_owner = 4,
    set_mem_table = 5,
    set_log_base = 6,
    set_log_fd = 7,
    set_vring_num = 8,
    set_vring_addr = 9,
    set_vring_base = 10,
    get_vring_base = 11,
    set_vring_kick = 12,
    set_vring_call = 13,
    set_vring_err = 14,
    get_protocol_features = 15,
    set_protocol_features = 16,
    get_queue_num = 17,
    set_vring_enable = 18,
    get_config = 24,
    set_config = 25,
    _,
};

/// Config is one vhost-user-net interface: the addresses the guest uses and
/// the proxy policy, mirroring usnet.Config's addressing.
pub const Config = struct {
    ip: [4]u8,
    peer: [4]u8,
    mtu: u32 = 1500,
    log_fd: i32 = -1,
    forward: bool = true,
};

/// Virtio descriptor flags.
const VRING_DESC_F_NEXT: u16 = 1;
const VRING_DESC_F_WRITE: u16 = 2;

/// VringDesc is one split-virtqueue descriptor, all little-endian in guest
/// memory.
const VringDesc = extern struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,
};

/// MemRegion is one mapped guest memory region from SET_MEM_TABLE. `base` is
/// our own mapping of the region, corresponding to guest physical address
/// `gpa`.
const MemRegion = struct {
    /// gpa is the guest physical address of the region start; descriptor
    /// `addr` fields inside a vring are GPAs.
    gpa: u64,
    /// user_addr is the frontend's userspace address of the region start;
    /// the vring base addresses crosvm sends are host userspace addresses
    /// (it calls get_host_address), so they match here.
    user_addr: u64,
    size: u64,
    base: [*]u8,
};

const MAX_QUEUE_NUM: usize = 2;
const MAX_MEM_REGIONS: usize = 32;

/// Received frames that cannot enter the guest's RX ring yet are queued here
/// until the guest offers more buffers. The queue is only touched by the proxy
/// thread; the service loop wakes that thread when the guest kicks RX.
const RX_QUEUE_LEN: usize = 256;
const MAX_RX_FRAME: usize = 2048;

/// Vring is one split virtqueue: its geometry in guest physical addresses, the
/// eventfds crosvm handed us, and our cursor into the available ring.
const Vring = struct {
    num: u32 = 0,
    desc_addr: u64 = 0,
    avail_addr: u64 = 0,
    used_addr: u64 = 0,
    kick_fd: i32 = -1,
    call_fd: i32 = -1,
    enabled: bool = false,
    last_avail: u16 = 0,
};

/// MsgHeader is the 12-byte vhost-user message header. flags: version=1 in
/// bits 0..1, is_reply bit 2, need_reply bit 3.
const MsgHeader = extern struct {
    request: u32,
    flags: u32,
    size: u32,
};

const REPLY_FLAG: u32 = 4;
const VERSION_FLAG: u32 = 1;

/// Backend is the per-interface state shared by the two threads.
const Backend = struct {
    alloc: std.mem.Allocator,
    cfg: Config,
    mem: std.ArrayListUnmanaged(MemRegion) = .empty,
    vrings: [MAX_QUEUE_NUM]Vring = .{ .{}, .{} },
    /// notify_fd is signalled when either virtqueue kick fires; it is the fd
    /// usnet watches for ingress and RX-buffer wakeups.
    notify_fd: i32,
    /// rx_slab backs the pending RX frame queue, one MAX_RX_FRAME slot each.
    rx_slab: []u8,
    rx_lens: [RX_QUEUE_LEN]u16 = @splat(0),
    rx_head: usize = 0,
    rx_tail: usize = 0,
    /// tx_lock serializes the proxy thread draining the transmit queue; only
    /// that thread touches it, so it is effectively uncontended, but the
    /// connection thread reads the kick.
    guest_mac: [6]u8 = gateway_mac,

    fn deinit(self: *Backend) void {
        for (self.mem.items) |r| {
            std.posix.munmap(@alignCast(r.base[0..r.size]));
        }
        self.mem.deinit(self.alloc);
        for (&self.vrings) |*v| {
            if (v.kick_fd >= 0) _ = linux.close(v.kick_fd);
            if (v.call_fd >= 0) _ = linux.close(v.call_fd);
        }
        _ = linux.close(self.notify_fd);
        self.alloc.free(self.rx_slab);
    }

    /// regionForGpa translates a guest physical address to a host pointer, or
    /// null when the address falls outside every mapped region.
    fn regionForGpa(self: *Backend, gpa: u64) ?[*]u8 {
        for (self.mem.items) |r| {
            if (gpa >= r.gpa and gpa < r.gpa + r.size) {
                const off: usize = @intCast(gpa - r.gpa);
                return r.base + off;
            }
        }
        return null;
    }

    /// regionForUser translates a frontend userspace address (the form the
    /// vring base addresses arrive in) to a host pointer.
    fn regionForUser(self: *Backend, user: u64) ?[*]u8 {
        for (self.mem.items) |r| {
            if (user >= r.user_addr and user < r.user_addr + r.size) {
                const off: usize = @intCast(user - r.user_addr);
                return r.base + off;
            }
        }
        return null;
    }

    fn ptrAtUser(self: *Backend, user: u64, comptime T: type) ?*T {
        const p = self.regionForUser(user) orelse return null;
        return @ptrCast(@alignCast(p));
    }
};

// ---- message transport ----------------------------------------------------

fn cmsgAlign(len: usize) usize {
    const a: usize = @sizeOf(usize);
    return (len + a - 1) & ~(a - 1);
}

fn cmsgSpace(len: usize) usize {
    return cmsgAlign(@sizeOf(linux.cmsghdr)) + cmsgAlign(len);
}

/// recvMessage reads one full vhost-user message (header + payload + fds) into
/// `buf`, returning the byte count and how many fds were received into `fds`.
/// A peer hangup is reported as error.PeerClosed.
fn recvMessage(sock: i32, buf: []u8, fds: []i32) !struct { n: usize, nfds: usize } {
    if (buf.len < 12) return error.ShortMessage;
    var nfds: usize = 0;
    var got: usize = 0;
    var control: [cmsgSpace(MAX_MEM_REGIONS * @sizeOf(i32))]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    // A stream socket can coalesce several messages in one recvmsg, so read
    // the header with an iovec capped at 12 bytes, then the body exactly. A
    // single recvmsg over the whole buffer would swallow the next message.
    while (got < 12) {
        @memset(&control, 0);
        var iov = [1]std.posix.iovec{.{ .base = buf[got..].ptr, .len = 12 - got }};
        var msg = linux.msghdr{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = iov.len,
            .control = &control,
            .controllen = control.len,
            .flags = 0,
        };
        const n = linux.recvmsg(sock, &msg, 0);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            .CONNREFUSED, .CONNRESET => return error.PeerClosed,
            else => return error.RecvFailed,
        }
        if (n == 0) return error.PeerClosed;
        collectFds(&control, msg.controllen, fds, &nfds);
        got += n;
    }
    const size = std.mem.readInt(u32, buf[8..12], .little);
    if (size > buf.len - 12) return error.ShortMessage;
    try readExact(sock, buf[12 .. 12 + size]);
    return .{ .n = 12 + size, .nfds = nfds };
}

/// collectFds walks the SCM_RIGHTS ancillary data from one recvmsg.
fn collectFds(control: []const u8, controllen: usize, fds: []i32, nfds: *usize) void {
    var off: usize = 0;
    while (off + @sizeOf(linux.cmsghdr) <= controllen) {
        const c: *const linux.cmsghdr = @ptrCast(@alignCast(&control[off]));
        if (c.level == linux.SOL.SOCKET and c.type == linux.SCM.RIGHTS) {
            const data_off = off + cmsgAlign(@sizeOf(linux.cmsghdr));
            const data_len = c.len - @sizeOf(linux.cmsghdr);
            const count = data_len / @sizeOf(i32);
            var i: usize = 0;
            while (i < count and nfds.* < fds.len) : (i += 1) {
                const fd_ptr: *const i32 = @ptrCast(@alignCast(&control[data_off + i * @sizeOf(i32)]));
                fds[nfds.*] = fd_ptr.*;
                nfds.* += 1;
            }
        }
        off += cmsgAlign(c.len);
    }
}

/// readExact reads exactly buf.len bytes from a stream socket.
fn readExact(sock: i32, buf: []u8) !void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = linux.read(sock, buf[off..].ptr, buf.len - off);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            .CONNREFUSED, .CONNRESET => return error.PeerClosed,
            else => return error.RecvFailed,
        }
        if (n == 0) return error.PeerClosed;
        off += n;
    }
}

/// sendMessage writes one vhost-user message with no ancillary data.
fn sendMessage(sock: i32, buf: []const u8) !void {
    var iov = [1]std.posix.iovec_const{.{ .base = buf.ptr, .len = buf.len }};
    var msg = linux.msghdr_const{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = iov.len,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    while (true) {
        const n = linux.sendmsg(sock, &msg, 0);
        switch (linux.errno(n)) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.SendFailed,
        }
    }
}

/// sendReply sends a reply header plus an 8-byte value (VhostUserU64).
fn sendU64Reply(sock: i32, request: u32, value: u64) !void {
    var msg: [12 + 8]u8 = undefined;
    const hdr = MsgHeader{ .request = request, .flags = VERSION_FLAG | REPLY_FLAG, .size = 8 };
    std.mem.writeInt(u32, msg[0..4], hdr.request, .little);
    std.mem.writeInt(u32, msg[4..8], hdr.flags, .little);
    std.mem.writeInt(u32, msg[8..12], hdr.size, .little);
    std.mem.writeInt(u64, msg[12..20], value, .little);
    try sendMessage(sock, &msg);
}

/// unwrapU64 reads a VhostUserU64 payload.
fn unwrapU64(buf: []const u8) !u64 {
    if (buf.len < 8) return error.ShortMessage;
    return std.mem.readInt(u64, buf[0..8], .little);
}

// ---- vring data path ------------------------------------------------------

fn readU16(p: [*]u8, off: usize) u16 {
    const ptr: *volatile u16 = @ptrFromInt(@intFromPtr(p) + off);
    return ptr.*;
}

fn writeU16(p: [*]u8, off: usize, v: u16) void {
    const ptr: *volatile u16 = @ptrFromInt(@intFromPtr(p) + off);
    ptr.* = v;
}

/// popTx pulls one guest->host frame out of the transmit vring (index 1),
/// strips its Ethernet/virtio-net framing, answers ARP locally, and returns
/// the IPv4 payload. Null means the queue is drained.
fn popTx(self: *Backend, buf: []u8) ?usize {
    const v = &self.vrings[1];
    if (!v.enabled or v.num == 0 or v.avail_addr == 0 or v.desc_addr == 0) return null;
    const avail = self.regionForUser(v.avail_addr) orelse return null;

    // Drain the avail ring in one call. A frame that is not IPv4 (an ARP
    // request, IPv6) is handled and dropped without stopping: the guest
    // coalesces kicks, so returning after the first entry would strand the
    // packets queued behind it until the next kick (and the guest may never
    // send one). Return the first IPv4 frame, or null when the ring is empty.
    var frame_buf: [65536]u8 = undefined;
    while (true) {
        const avail_idx = readU16(avail, 2);
        if (v.last_avail == avail_idx) return null;

        const ring_off = 4 + @as(usize, v.last_avail % @as(u16, @intCast(v.num))) * 2;
        const head = readU16(avail, ring_off);
        v.last_avail +%= 1;

        // Gather the descriptor chain into a stack frame buffer.
        var total: usize = 0;
        var idx = head;
        var hops: usize = 0;
        while (hops < v.num and hops < 64) : (hops += 1) {
            const d = self.ptrAtUser(v.desc_addr + @as(u64, idx) * @sizeOf(VringDesc), VringDesc) orelse break;
            if (d.flags & VRING_DESC_F_WRITE != 0) break;
            const src = self.regionForGpa(d.addr) orelse break;
            const len: usize = d.len;
            if (total + len > frame_buf.len) break;
            @memcpy(frame_buf[total .. total + len], src[0..len]);
            total += len;
            if (d.flags & VRING_DESC_F_NEXT == 0) break;
            idx = d.next;
        }

        addUsed(self, v, head, @intCast(total));

        // The descriptor chain holds the virtio-net header (12 bytes, zeroed
        // for us) followed by the Ethernet frame; skip the header before
        // parsing.
        const VIRTIO_NET_HDR_LEN = 12;
        if (total <= VIRTIO_NET_HDR_LEN) continue;
        const ip = parseFrame(self, frame_buf[VIRTIO_NET_HDR_LEN..total]) orelse continue;
        if (ip.len > buf.len) continue;
        @memcpy(buf[0..ip.len], ip);
        return ip.len;
    }
}

/// addUsed returns a descriptor head to the used ring and kicks the queue.
fn addUsed(self: *Backend, v: *Vring, head: u16, len: u32) void {
    const used = self.regionForUser(v.used_addr) orelse return;
    const used_idx = readU16(used, 2);
    const elem_off = 4 + @as(usize, used_idx % @as(u16, @intCast(v.num))) * 8;
    std.mem.writeInt(u32, used[elem_off..][0..4], head, .little);
    std.mem.writeInt(u32, used[elem_off + 4 ..][0..4], len, .little);
    writeU16(used, 2, used_idx +% 1);
    if (v.call_fd >= 0) {
        var one: u64 = 1;
        _ = linux.write(v.call_fd, std.mem.asBytes(&one).ptr, 8);
    }
}

/// parseFrame extracts the IPv4 payload of an Ethernet frame, answering ARP
/// and dropping anything else. It may mutate the frame in place for an ARP
/// reply, which is sent directly to the guest.
fn parseFrame(self: *Backend, frame: []u8) ?[]const u8 {
    if (frame.len < 14) return null;
    // Learn the guest's MAC from its source before anything is sent back: the
    // guest's first frame is an ARP request, and the ARP reply is addressed to
    // this MAC. Learning it only for IPv4 left every ARP reply addressed to
    // the gateway's own MAC, which the guest drops.
    self.guest_mac = frame[6..12].*;
    const ethertype = std.mem.readInt(u16, frame[12..14], .big);
    if (ethertype == 0x0806) {
        sendArpReply(self, frame);
        return null;
    }
    if (ethertype != 0x0800) return null;
    return frame[14..];
}

/// sendArpReply answers an ARP request for our gateway address. The request
/// layout is: htype, ptype, hlen, plen, oper, sha[6], spa[4], tha[6], tpa[4].
fn sendArpReply(self: *Backend, req: []const u8) void {
    if (req.len < 42) return;
    // req is the whole Ethernet frame, so the ARP payload starts at 14.
    const oper = std.mem.readInt(u16, req[20..22], .big);
    if (oper != 1) return; // only requests
    const target_ip = req[38..42];
    if (!std.mem.eql(u8, target_ip, &self.cfg.peer)) return;

    const guest_mac = self.guest_mac;
    const guest_ip = req[28..32];

    // ARP payload: htype, ptype, hlen, plen, oper, sha, spa, tha, tpa.
    var arp: [28]u8 = undefined;
    std.mem.writeInt(u16, arp[0..2], 1, .big); // Ethernet
    std.mem.writeInt(u16, arp[2..4], 0x0800, .big); // IPv4
    arp[4] = 6;
    arp[5] = 4;
    std.mem.writeInt(u16, arp[6..8], 2, .big); // reply
    @memcpy(arp[8..14], &gateway_mac);
    @memcpy(arp[14..18], &self.cfg.peer);
    @memcpy(arp[18..24], &guest_mac);
    @memcpy(arp[24..28], guest_ip);

    var frame: [42]u8 = undefined;
    @memcpy(frame[0..6], &guest_mac);
    @memcpy(frame[6..12], &gateway_mac);
    std.mem.writeInt(u16, frame[12..14], 0x0806, .big);
    @memcpy(frame[14..42], &arp);
    deliverRx(self, frame[0..]);
}

const RxResult = enum { sent, no_buffer, invalid };

/// writeRx writes one Ethernet frame into the receive vring (index 0), or
/// reports why it could not. no_buffer is transient and means the guest has
/// not posted an RX descriptor yet; invalid means this frame can never fit.
fn writeRx(self: *Backend, eth: []const u8) RxResult {
    const v = &self.vrings[0];
    if (!v.enabled or v.num == 0) return .no_buffer;
    if (v.avail_addr == 0 or v.desc_addr == 0) return .invalid;
    const avail = self.regionForUser(v.avail_addr) orelse return .invalid;
    const avail_idx = readU16(avail, 2);
    if (v.last_avail == avail_idx) return .no_buffer;

    const ring_off = 4 + @as(usize, v.last_avail % @as(u16, @intCast(v.num))) * 2;
    const head = readU16(avail, ring_off);

    const d = self.ptrAtUser(v.desc_addr + @as(u64, head) * @sizeOf(VringDesc), VringDesc) orelse return .invalid;
    if (d.flags & VRING_DESC_F_WRITE == 0) return .invalid;
    const dst = self.regionForGpa(d.addr) orelse return .invalid;

    const hdr_len: usize = 12; // virtio_net_hdr_v1
    const total = hdr_len + eth.len;
    if (total > d.len) return .invalid;
    @memset(dst[0..hdr_len], 0);
    @memcpy(dst[hdr_len..total], eth);

    v.last_avail +%= 1;
    addUsed(self, v, head, @intCast(total));
    return .sent;
}

/// flushRx drains queued RX frames into the guest's receive ring, stopping at
/// the first frame that has no descriptor available yet.
fn flushRx(self: *Backend) void {
    while (self.rx_head != self.rx_tail) {
        const slot = self.rx_head % RX_QUEUE_LEN;
        const frame = self.rx_slab[slot * MAX_RX_FRAME ..][0..self.rx_lens[slot]];
        switch (writeRx(self, frame)) {
            .no_buffer => return,
            .sent, .invalid => self.rx_head = (self.rx_head + 1) % RX_QUEUE_LEN,
        }
    }
}

/// deliverRx preserves frame order: if earlier frames are waiting for guest RX
/// buffers, this one queues behind them; otherwise it is written directly.
fn deliverRx(self: *Backend, frame: []const u8) void {
    flushRx(self);
    if (self.rx_head == self.rx_tail) {
        switch (writeRx(self, frame)) {
            .sent, .invalid => return,
            .no_buffer => {},
        }
    }
    if (frame.len > MAX_RX_FRAME) return;
    const next = (self.rx_tail + 1) % RX_QUEUE_LEN;
    if (next == self.rx_head) return; // full: TCP retransmits data
    const slot = self.rx_tail % RX_QUEUE_LEN;
    @memcpy(self.rx_slab[slot * MAX_RX_FRAME ..][0..frame.len], frame);
    self.rx_lens[slot] = @intCast(frame.len);
    self.rx_tail = next;
}

/// sendIp wraps an IPv4 packet in a virtio-net frame and hands it to the guest.
fn sendIp(self: *Backend, pkt: []const u8) void {
    var frame: [14 + 65535]u8 = undefined;
    if (pkt.len > frame.len - 14) return;
    @memcpy(frame[0..6], &self.guest_mac);
    @memcpy(frame[6..12], &gateway_mac);
    std.mem.writeInt(u16, frame[12..14], 0x0800, .big);
    @memcpy(frame[14 .. 14 + pkt.len], pkt);
    deliverRx(self, frame[0 .. 14 + pkt.len]);
}

// ---- usnet transport ------------------------------------------------------

fn transportRecv(ctx: ?*anyopaque, fd: std.posix.fd_t, buf: []u8) anyerror!?usize {
    const self: *Backend = @ptrCast(@alignCast(ctx.?));
    // Drain the notify eventfd (non-blocking); EAGAIN means no edge pending.
    var count: u64 = 0;
    _ = linux.read(fd, std.mem.asBytes(&count).ptr, 8);
    flushRx(self);
    return popTx(self, buf);
}

fn transportSend(ctx: ?*anyopaque, fd: std.posix.fd_t, pkt: []const u8) void {
    _ = fd;
    const self: *Backend = @ptrCast(@alignCast(ctx.?));
    sendIp(self, pkt);
}

fn transportFlush(ctx: ?*anyopaque) void {
    const self: *Backend = @ptrCast(@alignCast(ctx.?));
    flushRx(self);
}

// ---- negotiation ----------------------------------------------------------

/// acceptLoop accepts one frontend connection, negotiates, and runs the
/// interface until `stop_fd` is readable. It is started as a thread by the
/// executor; the proxy thread runs `usnet.run` separately.
pub fn serve(alloc: std.mem.Allocator, listener_fd: i32, cfg: Config, stop_fd: i32) !void {
    const conn = (try waitAccept(listener_fd, stop_fd)) orelse return;
    defer _ = linux.close(conn);

    const notify_fd = try makeEventfd();
    errdefer _ = linux.close(notify_fd);
    const rx_slab = try alloc.alloc(u8, RX_QUEUE_LEN * MAX_RX_FRAME);
    var backend = Backend{
        .alloc = alloc,
        .cfg = cfg,
        .notify_fd = notify_fd,
        .rx_slab = rx_slab,
    };
    defer backend.deinit();

    // Negotiate. The frontend (crosvm) drives; we answer.
    var buf: [4096]u8 = undefined;
    var fds: [MAX_MEM_REGIONS]i32 = undefined;
    while (true) {
        const r = try recvMessage(conn, &buf, &fds);
        if (r.n < 12) return error.ShortMessage;
        const request = std.mem.readInt(u32, buf[0..4], .little);
        const size = std.mem.readInt(u32, buf[8..12], .little);
        if (r.n < 12 + size) return error.ShortMessage;
        const body = buf[12 .. 12 + size];
        const req: Req = @fromBackingInt(@intCast(request));

        switch (req) {
            // SET_* requests are not acknowledged: REPLY_ACK is not negotiated,
            // so crosvm never sets need_reply and never reads a reply. Sending
            // one would be consumed as the next GET_* reply and rejected.
            .set_owner, .reset_owner => {},
            .get_features => {
                const features = VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS | VIRTIO_F_VERSION_1 | VHOST_USER_F_PROTOCOL_FEATURES;
                try sendU64Reply(conn, request, features);
            },
            .set_features => {},
            .get_protocol_features => try sendU64Reply(conn, request, VHOST_USER_PROTOCOL_F_CONFIG),
            .set_protocol_features => {},
            .set_mem_table => try handleMemTable(&backend, body[0..], fds[0..r.nfds]),
            .set_vring_num => {
                const index = std.mem.readInt(u32, body[0..4], .little);
                const num = std.mem.readInt(u32, body[4..8], .little);
                if (index < MAX_QUEUE_NUM) backend.vrings[index].num = num;
            },
            .set_vring_addr => {
                if (body.len < 40) return error.ShortMessage;
                const index = std.mem.readInt(u32, body[0..4], .little);
                if (index < MAX_QUEUE_NUM) {
                    const v = &backend.vrings[index];
                    v.desc_addr = std.mem.readInt(u64, body[8..16], .little);
                    v.used_addr = std.mem.readInt(u64, body[16..24], .little);
                    v.avail_addr = std.mem.readInt(u64, body[24..32], .little);
                }
            },
            .set_vring_base, .set_vring_enable => {
                if (body.len >= 8) {
                    const index = std.mem.readInt(u32, body[0..4], .little);
                    const num = std.mem.readInt(u32, body[4..8], .little);
                    if (index < MAX_QUEUE_NUM) {
                        if (req == .set_vring_base) backend.vrings[index].last_avail = @intCast(num) else backend.vrings[index].enabled = num == 1;
                    }
                }
            },
            .set_vring_kick, .set_vring_call, .set_vring_err => {
                if (body.len >= 4 and r.nfds >= 1) {
                    const index = std.mem.readInt(u32, body[0..4], .little);
                    if (index < MAX_QUEUE_NUM) {
                        const v = &backend.vrings[index];
                        const slot = if (req == .set_vring_call) &v.call_fd else if (req == .set_vring_kick) &v.kick_fd else null;
                        if (slot) |s| {
                            if (s.* >= 0) _ = linux.close(s.*);
                            s.* = fds[0];
                        } else {
                            _ = linux.close(fds[0]);
                        }
                    } else {
                        _ = linux.close(fds[0]);
                    }
                }
            },
            .get_vring_base => try sendU64Reply(conn, request, 0),
            .get_queue_num => try sendU64Reply(conn, request, MAX_QUEUE_NUM),
            .get_config => try handleGetConfig(conn, request, body),
            .set_config => {},
            else => {},
        }

        // Wait for all four vring eventfds before leaving negotiation. crosvm
        // sends them eagerly, but QEMU sends the second call/kick pair only
        // when the guest driver starts the device, and sends the calls before
        // the kicks. Leaving too early would route later SET_* messages into
        // the service loop, which does not expect them.
        if (backend.vrings[0].kick_fd >= 0 and backend.vrings[1].kick_fd >= 0 and
            backend.vrings[0].call_fd >= 0 and backend.vrings[1].call_fd >= 0 and
            backend.vrings[1].enabled)
        {
            // Run the proxy on a separate thread and service control/kick here.
            var proxy_thread = try spawnProxy(&backend, stop_fd, cfg);

            serviceLoop(conn, &backend, stop_fd) catch {};
            wakeStop(stop_fd);
            proxy_thread.join();
            return;
        }
    }
}

fn spawnProxy(backend: *Backend, stop_fd: i32, cfg: Config) !std.Thread {
    const t = usnet.Transport{
        .ctx = backend,
        .fd = backend.notify_fd,
        .recvFn = transportRecv,
        .sendFn = transportSend,
        .flushFn = transportFlush,
    };
    const ucfg = usnet.Config{
        .ip = cfg.ip,
        .peer = cfg.peer,
        .mtu = @intCast(cfg.mtu),
        .log_fd = cfg.log_fd,
        .forward = cfg.forward,
    };
    const th = try std.Thread.spawn(.{}, usnet.run, .{ backend.alloc, t, stop_fd, ucfg });
    return th;
}

/// serviceLoop reads control messages and forwards transmit kicks into the
/// notify eventfd until stop_fd is readable.
fn serviceLoop(conn: i32, backend: *Backend, stop_fd: i32) !void {
    const epfd = try checkRc(@intCast(linux.epoll_create1(linux.EPOLL.CLOEXEC)));
    defer _ = linux.close(epfd);
    try epollAdd(epfd, conn, linux.EPOLL.IN);
    try epollAdd(epfd, stop_fd, linux.EPOLL.IN);
    const tx_kick = backend.vrings[1].kick_fd;
    const rx_kick = backend.vrings[0].kick_fd;
    if (tx_kick >= 0) try epollAdd(epfd, tx_kick, linux.EPOLL.IN);
    if (rx_kick >= 0 and rx_kick != tx_kick) try epollAdd(epfd, rx_kick, linux.EPOLL.IN);

    var events: [8]linux.epoll_event = undefined;
    while (true) {
        const n = linux.epoll_wait(epfd, &events, events.len, -1);
        if (linux.errno(n) == .INTR) continue;
        if (n <= 0) continue;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const fd = events[i].data.fd;
            if (fd == stop_fd) return;
            if (fd == tx_kick or fd == rx_kick) {
                var count: u64 = 0;
                _ = linux.read(fd, std.mem.asBytes(&count).ptr, 8);
                var one: u64 = 1;
                _ = linux.write(backend.notify_fd, std.mem.asBytes(&one).ptr, 8);
                continue;
            }
            if (fd == conn) {
                var buf: [4096]u8 = undefined;
                var fds: [MAX_MEM_REGIONS]i32 = undefined;
                const r = recvMessage(conn, &buf, &fds) catch return;
                if (r.n >= 12) {
                    const request = std.mem.readInt(u32, buf[0..4], .little);
                    const size = std.mem.readInt(u32, buf[8..12], .little);
                    if (r.n >= 12 + size) {
                        const body = buf[12 .. 12 + size];
                        const req: Req = @fromBackingInt(@intCast(request));
                        switch (req) {
                            .get_config => handleGetConfig(conn, request, body) catch {},
                            .get_vring_base => _ = sendU64Reply(conn, request, 0) catch {},
                            .get_features => {
                                const features = VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS | VIRTIO_F_VERSION_1 | VHOST_USER_F_PROTOCOL_FEATURES;
                                _ = sendU64Reply(conn, request, features) catch {};
                            },
                            .get_protocol_features => _ = sendU64Reply(conn, request, VHOST_USER_PROTOCOL_F_CONFIG) catch {},
                            .get_queue_num => _ = sendU64Reply(conn, request, MAX_QUEUE_NUM) catch {},
                            .set_vring_enable => {
                                if (body.len >= 8) {
                                    const index = std.mem.readInt(u32, body[0..4], .little);
                                    const enable = std.mem.readInt(u32, body[4..8], .little);
                                    if (index < MAX_QUEUE_NUM) backend.vrings[index].enabled = enable == 1;
                                }
                            },
                            // SET_* requests are not acknowledged (REPLY_ACK is
                            // not negotiated), so they are ignored here too.
                            else => {},
                        }
                    }
                }
            }
        }
    }
}

fn handleGetConfig(conn: i32, request: u32, body: []const u8) !void {
    if (body.len < 12) return error.ShortMessage;
    const offset = std.mem.readInt(u32, body[0..4], .little);
    const size = std.mem.readInt(u32, body[4..8], .little);
    const flags = std.mem.readInt(u32, body[8..12], .little);
    if (size > body.len - 12) return error.ShortMessage;

    // The protocol offset is the device config offset plus 0x100.
    var data: [64]u8 = @splat(0);
    const dev_off: usize = if (offset >= VHOST_USER_CONFIG_OFFSET) offset - VHOST_USER_CONFIG_OFFSET else offset;
    if (dev_off < virtio_net_config.len) {
        const n = @min(size, virtio_net_config.len - dev_off);
        @memcpy(data[0..n], virtio_net_config[dev_off .. dev_off + n]);
    }

    var msg: [12 + 12 + 64]u8 = undefined;
    std.mem.writeInt(u32, msg[0..4], request, .little);
    std.mem.writeInt(u32, msg[4..8], VERSION_FLAG | REPLY_FLAG, .little);
    std.mem.writeInt(u32, msg[8..12], 12 + size, .little);
    std.mem.writeInt(u32, msg[12..16], offset, .little);
    std.mem.writeInt(u32, msg[16..20], size, .little);
    std.mem.writeInt(u32, msg[20..24], flags, .little);
    @memcpy(msg[24 .. 24 + size], data[0..size]);
    try sendMessage(conn, msg[0 .. 24 + size]);
}

fn handleMemTable(backend: *Backend, body: []const u8, fds: []i32) !void {
    if (body.len < 8) return error.ShortMessage;
    const num_regions = std.mem.readInt(u32, body[0..4], .little);
    if (num_regions > MAX_MEM_REGIONS or fds.len < num_regions) return error.ShortMessage;
    var i: usize = 0;
    while (i < num_regions) : (i += 1) {
        const off = 8 + i * 32;
        if (body.len < off + 32) return error.ShortMessage;
        const gpa = std.mem.readInt(u64, body[off..][0..8], .little);
        const size = std.mem.readInt(u64, body[off + 8 ..][0..8], .little);
        const user_addr = std.mem.readInt(u64, body[off + 16 ..][0..8], .little);
        const mmap_off = std.mem.readInt(u64, body[off + 24 ..][0..8], .little);
        const map = std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fds[i], mmap_off) catch return error.MmapFailed;
        try backend.mem.append(backend.alloc, .{ .gpa = gpa, .user_addr = user_addr, .size = size, .base = map.ptr });
    }
}

// ---- small OS helpers -----------------------------------------------------

fn makeEventfd() !i32 {
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) return error.EventfdFailed;
    return @intCast(rc);
}

/// makeWakeFd is the eventfd the executor signals to stop a `serve` thread and
/// its proxy. It is public so the executor owns the stop side.
pub fn makeWakeFd() !i32 {
    return makeEventfd();
}

/// wake writes one to an eventfd, waking anything waiting on it.
pub fn wake(fd: i32) void {
    var one: u64 = 1;
    _ = linux.write(fd, std.mem.asBytes(&one).ptr, 8);
}

/// listenUnix creates a listening AF_UNIX stream socket bound to `path`. The
/// caller passes the returned fd to `serve` and closes it when done.
pub fn listenUnix(path: []const u8) !i32 {
    const raw = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(raw) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(raw);
    errdefer _ = linux.close(fd);

    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len);
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), len)) != .SUCCESS) return error.BindFailed;
    if (linux.errno(linux.listen(fd, 4)) != .SUCCESS) return error.ListenFailed;
    return fd;
}

fn acceptFd(listener: i32) !i32 {
    while (true) {
        const rc = linux.accept4(listener, null, null, linux.SOCK.CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => return error.AcceptFailed,
        }
    }
}

/// waitAccept blocks until the frontend connects or the stop eventfd is
/// signalled, returning the connection fd or null on stop. It polls rather
/// than blocking in accept so a VM that never connects can still be cancelled.
fn waitAccept(listener: i32, stop_fd: i32) !?i32 {
    var fds = [_]linux.pollfd{
        .{ .fd = listener, .events = linux.POLL.IN },
        .{ .fd = stop_fd, .events = linux.POLL.IN },
    };
    while (true) {
        const n = linux.poll(&fds, fds.len, -1);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.PollFailed,
        }
        if (fds[1].revents != 0) return null;
        if (fds[0].revents != 0) return try acceptFd(listener);
    }
}

fn checkRc(rc: usize) !i32 {
    if (linux.errno(rc) != .SUCCESS) return error.SystemCallFailed;
    return @intCast(rc);
}

fn epollAdd(epfd: i32, fd: i32, events: u32) !void {
    var ev = linux.epoll_event{ .events = events, .data = .{ .fd = fd } };
    _ = try checkRc(linux.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, fd, &ev));
}

fn wakeStop(stop_fd: i32) void {
    var one: u64 = 1;
    _ = linux.write(stop_fd, std.mem.asBytes(&one).ptr, 8);
}

test {
    std.testing.refAllDecls(@This());
}
