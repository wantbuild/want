//! usnet.zig is the host side of a guest's TUN-backed network interface: a
//! userspace IPv4 stack shared by the linux and vm executors. It is a
//! standalone module (nothing outside std), so neither executor has to import
//! the other to give a guest networking.
//!
//! A caller owns a TUN-like transport for one interface and hands its fd to
//! `run` on a dedicated thread. The module reads raw IPv4 from that fd and
//! speaks it to the guest: it terminates TCP/UDP/ICMP and proxies outbound
//! flows onto real host sockets. Because the host process is unprivileged,
//! terminating the guest's connections in userspace is what makes a routable
//! interface possible without CAP_NET_ADMIN on the host or a veth pair.
//!
//! A guest's shim creates the TUN device inside the guest's
//! network namespace and passes its fd back to `run` (see shim.zig's
//! setupNetwork). The vm executor will drive the same stack from a
//! vhost-user-net backend instead, where the transport is the virtio-net
//! queue rather than a TUN fd.
//!
//! Scope of this first cut: IPv4 only; TCP outbound with go-back-N recovery and
//! a fixed window; UDP forwarding (including DNS, since DNS is just UDP to a
//! real resolver); ICMP echo. Traffic addressed to the interface's peer is
//! rewritten to host loopback, giving the guest a "gateway" address for
//! host-local services. There is no filtering yet: any flow the guest opens is
//! proxied.
const std = @import("std");
const linux = std.os.linux;

pub const Addr4 = [4]u8;

pub const Config = struct {
    /// ip is the container-side address (the tun device's local address).
    ip: Addr4,
    /// peer is the container's gateway. Packets addressed here are proxied to
    /// host loopback, so the container can reach services bound on 127.0.0.1.
    peer: Addr4,
    /// mtu is the interface MTU; TCP MSS is derived from it.
    mtu: u32,
    /// log_fd, when >= 0, receives one line per IPv4 packet handled.
    log_fd: i32 = -1,
    /// forward selects relay vs. observe-only. When false, packets are logged
    /// and dropped: no host sockets, no replies, so the guest retransmits.
    forward: bool = true,
};

/// Transport is where a Proxy's guest-side packets come from and go. It
/// abstracts the two users of the stack: a guest's TUN device (raw
/// IPv4 on an fd) and a vm virtio-net backend (packets carried over the
/// guest's virtqueues). `fd` is the descriptor the proxy loop watches for
/// readable ingress: the tun fd for a TUN, the RX kick eventfd for a
/// vhost-user backend. `ctx` carries any transport-private state and is passed
/// back to the callbacks (null for the plain-fd TUN transport).
pub const Transport = struct {
    ctx: ?*anyopaque = null,
    fd: std.posix.fd_t,
    /// recv reads at most one guest packet (raw IPv4) into buf_len, returning
    /// its length, or null when nothing is ready.
    recvFn: *const fn (ctx: ?*anyopaque, fd: std.posix.fd_t, buf: []u8) anyerror!?usize,
    /// send delivers one raw IPv4 packet toward the guest. Best-effort: a full
    /// queue drops the packet.
    sendFn: *const fn (ctx: ?*anyopaque, fd: std.posix.fd_t, pkt: []const u8) void,
    /// flushFn, when set, retries queued guest-bound packets (for transports
    /// that queue rather than drop when the guest has no RX buffers).
    flushFn: ?*const fn (ctx: ?*anyopaque) void = null,

    fn recv(self: Transport, buf: []u8) anyerror!?usize {
        return self.recvFn(self.ctx, self.fd, buf);
    }

    fn send(self: Transport, pkt: []const u8) void {
        self.sendFn(self.ctx, self.fd, pkt);
    }

    fn flush(self: Transport) void {
        if (self.flushFn) |f| f(self.ctx);
    }
};

/// tunTransport wraps a TUN device fd as a Transport: raw IPv4 packets in and
/// out. This is the guest transport; the fd must be non-blocking.
pub fn tunTransport(fd: std.posix.fd_t) Transport {
    return .{ .ctx = null, .fd = fd, .recvFn = tunRecv, .sendFn = tunSend };
}

fn tunRecv(ctx: ?*anyopaque, fd: std.posix.fd_t, buf: []u8) anyerror!?usize {
    _ = ctx;
    while (true) {
        const n = linux.read(fd, buf.ptr, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => return null,
            else => return error.TransportReadFailed,
        }
        if (n == 0 or n > buf.len) return null;
        return n;
    }
}

fn tunSend(ctx: ?*anyopaque, fd: std.posix.fd_t, pkt: []const u8) void {
    _ = ctx;
    var off: usize = 0;
    while (off < pkt.len) {
        const n = linux.write(fd, pkt[off..].ptr, pkt.len - off);
        switch (linux.errno(n)) {
            .SUCCESS => off += n,
            .INTR => continue,
            // TUN writes are packet-oriented; EAGAIN means the queue is full.
            // Drop this packet rather than spinning the proxy thread: TCP data
            // is unacknowledged and the retransmit tick resends it, and
            // control/UDP/ICMP packets are best-effort.
            .AGAIN => return,
            else => return,
        }
    }
}

/// run owns the transport for the lifetime of the guest. It returns when the
/// stop eventfd is signalled (the guest has exited) or on a fatal error.
pub fn run(alloc: std.mem.Allocator, transport: Transport, stop_fd: i32, cfg: Config) void {
    // One bounded, pooled allocator backs the entire proxy. Buffers are
    // recycled through per-size-class free lists, so per-packet buffer growth
    // never calls into a general-purpose allocator; the total is capped
    // (PROXY_MEM_LIMIT) so a download cannot grow without bound; and deinit
    // returns every page at once when the container exits.
    var pool = Pool.init(alloc, PROXY_MEM_LIMIT);
    defer pool.deinit();

    var proxy = Proxy.init(pool.allocator(), transport, stop_fd, cfg) catch return;
    defer proxy.deinit();
    proxy.loop() catch {};
}

/// Pool is a bounded, size-classed buffer allocator for the proxy. Allocations
/// are rounded up to a power-of-two size class and handed out from per-class
/// free lists; a freed buffer is recycled into its class rather than returned
/// to the OS, so a flow's repeated buffer growth does not thrash a
/// general-purpose allocator. Every block is carved from a single arena, so the
/// whole proxy's memory is released in one deinit. `used` tracks the bytes
/// carved so far and is a hard ceiling on the pool's footprint (recycled blocks
/// reuse those bytes).
///
/// Only alignments up to 16 bytes are pooled (everything the proxy allocates is
/// at most 8-byte aligned); a larger alignment request fails as OutOfMemory
/// rather than risk handing out a misaligned recycled block.
const Pool = struct {
    arena: std.heap.ArenaAllocator,
    free: [class_count]?*Free = @splat(null),
    used: usize = 0,
    limit: usize,

    const min_shift = 4; // 16-byte minimum block
    const max_shift = 26; // 64 MiB maximum block
    const class_count = max_shift - min_shift + 1;
    const max_align_bytes = 16;

    const Free = struct { next: ?*Free };

    fn classSize(shift: usize) usize {
        return @as(usize, 1) << @intCast(shift);
    }

    /// classFor returns the size-class shift for a request length, or null when
    /// it is larger than the pool supports. Alignment does not affect the class:
    /// every block is carved 16-byte aligned, which satisfies every alignment
    /// the proxy requests.
    fn classFor(len: usize) ?usize {
        const need = @max(len, classSize(min_shift));
        if (need > classSize(max_shift)) return null;
        var shift: usize = min_shift;
        while (classSize(shift) < need) shift += 1;
        return shift;
    }

    fn init(backing: std.mem.Allocator, limit: usize) Pool {
        return .{ .arena = std.heap.ArenaAllocator.init(backing), .limit = limit };
    }

    fn deinit(self: *Pool) void {
        self.arena.deinit();
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = poolAlloc,
        .resize = poolResize,
        .remap = poolRemap,
        .free = poolFree,
    };

    fn allocator(self: *Pool) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn poolAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self: *Pool = @ptrCast(@alignCast(ctx));
        if (alignment.toByteUnits() > max_align_bytes) return null;
        const shift = classFor(len) orelse return null;
        const slot = shift - min_shift;
        if (self.free[slot]) |node| {
            self.free[slot] = node.next;
            return @ptrCast(node);
        }
        const size = classSize(shift);
        if (self.used + size > self.limit) return null;
        const block_align = std.mem.Alignment.fromByteUnits(max_align_bytes);
        const bytes = self.arena.allocator().rawAlloc(size, block_align, 0) orelse return null;
        self.used += size;
        return bytes;
    }

    fn poolFree(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;
        const self: *Pool = @ptrCast(@alignCast(ctx));
        const shift = classFor(buf.len) orelse return;
        const slot = shift - min_shift;
        const node: *Free = @ptrCast(@alignCast(buf.ptr));
        node.next = self.free[slot];
        self.free[slot] = node;
    }

    fn poolResize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ctx;
        _ = alignment;
        _ = ret_addr;
        const shift = classFor(buf.len) orelse return false;
        return new_len != 0 and new_len <= classSize(shift);
    }

    fn poolRemap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (poolResize(ctx, buf, alignment, new_len, ret_addr)) buf.ptr else null;
    }
};

const IP_PROTO_ICMP = 1;
const IP_PROTO_TCP = 6;
const IP_PROTO_UDP = 17;

const TCP_FIN: u8 = 0x01;
const TCP_SYN: u8 = 0x02;
const TCP_RST: u8 = 0x04;
const TCP_PSH: u8 = 0x08;
const TCP_ACK: u8 = 0x10;

const IP_HDR_LEN = 20;
const TCP_HDR_LEN = 20;
const UDP_HDR_LEN = 8;
const MAX_PACKET = 65535;
const RTO_INIT_MS: i64 = 200;
const RTO_MAX_MS: i64 = 4000;
const UDP_IDLE_MS: i64 = 60_000;
const TCP_IDLE_MS: i64 = 120_000;
/// HOST_BUF_HIGH/HOST_BUF_LOW bound how many host bytes are buffered per flow
/// waiting to enter the guest's receive window. Without a cap, readHost drained
/// the entire host socket into from_host, holding a whole download (or git
/// pack) in memory; the cap applies backpressure by pausing host reads until
/// the guest drains the buffer down to the low-water mark.
const HOST_BUF_HIGH: usize = 4 * 1024 * 1024;
const HOST_BUF_LOW: usize = 1 * 1024 * 1024;
/// PROXY_MEM_LIMIT is the ceiling on the proxy's peak memory. Buffers are
/// recycled, so this bounds distinct memory, not total bytes transferred; once
/// it is reached, further buffer growth fails and the flow is aborted (the
/// guest sees a reset) rather than the host running out of memory.
const PROXY_MEM_LIMIT: usize = 64 * 1024 * 1024;

const FlowKey = [12]u8;

fn flowKey(src_ip: Addr4, src_port: u16, dst_ip: Addr4, dst_port: u16) FlowKey {
    var k: FlowKey = undefined;
    @memcpy(k[0..4], &src_ip);
    std.mem.writeInt(u16, k[4..6], src_port, .big);
    @memcpy(k[6..10], &dst_ip);
    std.mem.writeInt(u16, k[10..12], dst_port, .big);
    return k;
}

fn keySrcIp(k: FlowKey) Addr4 {
    return k[0..4].*;
}
fn keySrcPort(k: FlowKey) u16 {
    return std.mem.readInt(u16, k[4..6], .big);
}
fn keyDstIp(k: FlowKey) Addr4 {
    return k[6..10].*;
}
fn keyDstPort(k: FlowKey) u16 {
    return std.mem.readInt(u16, k[10..12], .big);
}

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(linux.CLOCK.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), std.time.ns_per_ms);
}

fn seqBefore(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) < 0;
}

const TcpState = enum { syn_received, established, fin_wait, closing, closed };

const TcpFlow = struct {
    key: FlowKey,
    host_fd: i32,
    state: TcpState = .syn_received,
    /// isn is our initial send sequence number.
    isn: u32,
    /// rcv_nxt is the next sequence number expected from the guest.
    rcv_nxt: u32,
    /// snd_una is the oldest unacknowledged sequence number.
    snd_una: u32,
    /// snd_sent is the first sequence number not yet transmitted.
    snd_sent: u32,
    /// snd_nxt is the next sequence number we will use for new data.
    snd_nxt: u32,
    /// tx holds bytes in [snd_una, snd_nxt); tx_start indexes snd_una.
    tx: std.ArrayListUnmanaged(u8) = .empty,
    tx_start: usize = 0,
    /// from_host holds host bytes not yet accepted into tx.
    from_host: std.ArrayListUnmanaged(u8) = .empty,
    /// to_host holds guest bytes not yet written to the host socket.
    to_host: std.ArrayListUnmanaged(u8) = .empty,
    to_host_start: usize = 0,
    guest_wnd: u16 = 65535,
    /// read_paused is true while host reads are paused because from_host
    /// reached HOST_BUF_HIGH; cleared and re-armed once the guest drains it.
    read_paused: bool = false,
    /// in_read_host guards against re-entering readHost from pumpHostToGuest
    /// when a drain clears read_paused and resumes reading.
    in_read_host: bool = false,
    host_connected: bool = false,
    host_eof: bool = false,
    guest_fin: bool = false,
    fin_sent: bool = false,
    fin_acked: bool = false,
    fin_seq: u32 = 0,
    host_write_shutdown: bool = false,
    last_send_ms: i64 = 0,
    rto_ms: i64 = RTO_INIT_MS,
    last_activity_ms: i64 = 0,
};

const UdpFlow = struct {
    key: FlowKey,
    host_fd: i32,
    last_activity_ms: i64,
};

const FlowRef = union(enum) {
    tcp: *TcpFlow,
    udp: *UdpFlow,
};

const Proxy = struct {
    alloc: std.mem.Allocator,
    transport: Transport,
    stop_fd: i32,
    epfd: i32,
    cfg: Config,
    mss: usize,
    now: i64 = 0,
    /// Buffered host-byte water marks, per flow. Defaults to the module
    /// constants; overridable so tests can exercise backpressure with small
    /// buffers.
    host_buf_high: usize = HOST_BUF_HIGH,
    host_buf_low: usize = HOST_BUF_LOW,
    tcp: std.AutoHashMapUnmanaged(FlowKey, *TcpFlow) = .{},
    udp: std.AutoHashMapUnmanaged(FlowKey, *UdpFlow) = .{},
    by_fd: std.AutoHashMapUnmanaged(i32, FlowRef) = .{},
    /// dead holds removed TCP flows until the next tick frees them. Keeping the
    /// memory valid lets callers that may have aborted a flow safely inspect its
    /// state without a use-after-free.
    dead: std.ArrayListUnmanaged(*TcpFlow) = .empty,
    /// rx holds the packet just read from the tun; out is the scratch buffer
    /// replies are built in. They are separate because a reply is built while
    /// its trigger packet is still being parsed.
    rx: [MAX_PACKET]u8 = undefined,
    out: [MAX_PACKET]u8 = undefined,

    fn init(alloc: std.mem.Allocator, transport: Transport, stop_fd: i32, cfg: Config) !Proxy {
        const epfd = try checkRc(@intCast(linux.epoll_create1(linux.EPOLL.CLOEXEC)));
        errdefer _ = linux.close(epfd);

        try setNonblock(transport.fd);
        try epollAdd(epfd, transport.fd, linux.EPOLL.IN | linux.EPOLL.ET);
        try epollAdd(epfd, stop_fd, linux.EPOLL.IN | linux.EPOLL.ET);

        return .{
            .alloc = alloc,
            .transport = transport,
            .stop_fd = stop_fd,
            .epfd = epfd,
            .cfg = cfg,
            .mss = if (cfg.mtu > 40) cfg.mtu - 40 else 536,
            .now = nowMs(),
        };
    }

    fn deinit(self: *Proxy) void {
        var tit = self.tcp.iterator();
        while (tit.next()) |e| {
            _ = linux.close(e.value_ptr.*.host_fd);
            freeTcp(self.alloc, e.value_ptr.*);
        }
        self.tcp.deinit(self.alloc);
        var uit = self.udp.iterator();
        while (uit.next()) |e| {
            _ = linux.close(e.value_ptr.*.host_fd);
            self.alloc.destroy(e.value_ptr.*);
        }
        self.udp.deinit(self.alloc);
        for (self.dead.items) |f| freeTcp(self.alloc, f);
        self.dead.deinit(self.alloc);
        self.by_fd.deinit(self.alloc);
        _ = linux.close(self.epfd);
    }

    fn loop(self: *Proxy) !void {
        var events: [64]linux.epoll_event = undefined;
        while (true) {
            self.transport.flush();
            const n = linux.epoll_wait(self.epfd, &events, events.len, 200);
            if (linux.errno(n) == .INTR) continue;
            try check(n);
            self.now = nowMs();

            var i: usize = 0;
            while (i < n) : (i += 1) {
                const ev = events[i];
                const fd = ev.data.fd;
                if (fd == self.stop_fd) return;
                if (fd == self.transport.fd) {
                    self.onTransportReadable() catch {};
                    continue;
                }
                const ref = self.by_fd.get(fd) orelse continue;
                switch (ref) {
                    .tcp => |f| self.onTcpHostEvent(f, ev.events) catch self.abortTcp(f, true),
                    .udp => |f| self.onUdpHostEvent(f) catch {},
                }
            }
            self.tick() catch {};
        }
    }

    // ---- transport ingress/egress -------------------------------------------

    fn onTransportReadable(self: *Proxy) !void {
        while (true) {
            const n = (try self.transport.recv(&self.rx)) orelse return;
            self.handleIp(self.rx[0..n]) catch {};
        }
    }

    fn writeTransport(self: *Proxy, pkt: []const u8) void {
        self.logPacket(pkt);
        self.transport.send(pkt);
    }

    /// logPacket writes a one-line summary of an IPv4 packet to the configured
    /// sink. It is best-effort: logging never affects packet handling.
    fn logPacket(self: *Proxy, pkt: []const u8) void {
        if (self.cfg.log_fd < 0) return;
        var buf: [160]u8 = undefined;
        const line = formatSummary(&buf, pkt) orelse return;
        if (line.len + 1 > buf.len) return;
        buf[line.len] = '\n';
        const out = buf[0 .. line.len + 1];
        var off: usize = 0;
        while (off < out.len) {
            const n = linux.write(self.cfg.log_fd, out[off..].ptr, out.len - off);
            switch (linux.errno(n)) {
                .SUCCESS => off += n,
                .INTR => continue,
                else => return,
            }
        }
    }

    // ---- IPv4 dispatch ------------------------------------------------------

    fn handleIp(self: *Proxy, pkt: []const u8) !void {
        if (pkt.len < IP_HDR_LEN) return;
        const version = pkt[0] >> 4;
        if (version != 4) return; // IPv6 is not proxied yet.
        const ihl: usize = @as(usize, pkt[0] & 0x0f) * 4;
        if (ihl < IP_HDR_LEN or pkt.len < ihl) return;
        const total = std.mem.readInt(u16, pkt[2..4], .big);
        if (total < ihl or total > pkt.len) return;
        // Reject fragments: no reassembly in this cut.
        const fragoff = std.mem.readInt(u16, pkt[6..8], .big);
        if ((fragoff & 0x1fff) != 0) return;

        self.logPacket(pkt[0..total]);
        if (!self.cfg.forward) return;

        var src_ip: Addr4 = undefined;
        var dst_ip: Addr4 = undefined;
        @memcpy(&src_ip, pkt[12..16]);
        @memcpy(&dst_ip, pkt[16..20]);
        const proto = pkt[9];
        const payload = pkt[ihl..total];

        switch (proto) {
            IP_PROTO_ICMP => try self.handleIcmp(src_ip, dst_ip, payload),
            IP_PROTO_UDP => try self.handleUdp(src_ip, dst_ip, payload),
            IP_PROTO_TCP => try self.handleTcp(src_ip, dst_ip, payload),
            else => {},
        }
    }

    // ---- ICMP ---------------------------------------------------------------

    fn handleIcmp(self: *Proxy, src_ip: Addr4, dst_ip: Addr4, icmp: []const u8) !void {
        if (icmp.len < 8) return;
        if (icmp[0] != 8) return; // only echo request.
        const start = self.ipHeader(dst_ip, src_ip, IP_PROTO_ICMP, icmp.len);
        var out = self.out[start .. start + icmp.len];
        @memcpy(out, icmp);
        out[0] = 0; // echo reply
        out[2] = 0;
        out[3] = 0;
        std.mem.writeInt(u16, out[2..4], checksum(out), .big);
        self.writeTransport(self.out[0 .. start + icmp.len]);
    }

    // ---- UDP ----------------------------------------------------------------

    fn handleUdp(self: *Proxy, src_ip: Addr4, dst_ip: Addr4, udp: []const u8) !void {
        if (udp.len < UDP_HDR_LEN) return;
        const src_port = std.mem.readInt(u16, udp[0..2], .big);
        const dst_port = std.mem.readInt(u16, udp[2..4], .big);
        const payload = udp[UDP_HDR_LEN..];
        const key = flowKey(src_ip, src_port, dst_ip, dst_port);

        const flow = self.udp.get(key) orelse blk: {
            const host_dst = self.hostDst(dst_ip);
            const fd = try socketHost(linux.SOCK.DGRAM, host_dst, dst_port);
            const f = try self.alloc.create(UdpFlow);
            f.* = .{ .key = key, .host_fd = fd, .last_activity_ms = self.now };
            try self.udp.put(self.alloc, key, f);
            try self.by_fd.put(self.alloc, fd, .{ .udp = f });
            try epollAdd(self.epfd, fd, linux.EPOLL.IN | linux.EPOLL.ET);
            break :blk f;
        };
        flow.last_activity_ms = self.now;

        var off: usize = 0;
        while (off < payload.len) {
            const n = linux.write(flow.host_fd, payload[off..].ptr, payload.len - off);
            switch (linux.errno(n)) {
                .SUCCESS => off += n,
                .INTR => continue,
                // The host socket is non-blocking and full; the datagram is
                // best-effort, so drop it rather than spin.
                .AGAIN => return,
                else => return,
            }
        }
    }

    fn onUdpHostEvent(self: *Proxy, flow: *UdpFlow) !void {
        var buf: [65535]u8 = undefined;
        while (true) {
            const n = linux.read(flow.host_fd, &buf, buf.len);
            switch (linux.errno(n)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => return,
                else => return,
            }
            if (n == 0 or n > buf.len) return;
            flow.last_activity_ms = self.now;
            const src_ip = keyDstIp(flow.key);
            const dst_ip = keySrcIp(flow.key);
            const src_port = keyDstPort(flow.key);
            const dst_port = keySrcPort(flow.key);
            try self.sendUdp(src_ip, src_port, dst_ip, dst_port, buf[0..n]);
        }
    }

    fn sendUdp(self: *Proxy, src_ip: Addr4, src_port: u16, dst_ip: Addr4, dst_port: u16, payload: []const u8) !void {
        const ulen = UDP_HDR_LEN + payload.len;
        const start = self.ipHeader(src_ip, dst_ip, IP_PROTO_UDP, ulen);
        const udp = self.out[start .. start + ulen];
        std.mem.writeInt(u16, udp[0..2], src_port, .big);
        std.mem.writeInt(u16, udp[2..4], dst_port, .big);
        std.mem.writeInt(u16, udp[4..6], @intCast(ulen), .big);
        udp[6] = 0;
        udp[7] = 0;
        @memcpy(udp[8..], payload);
        std.mem.writeInt(u16, udp[6..8], transportChecksum(src_ip, dst_ip, IP_PROTO_UDP, udp), .big);
        self.writeTransport(self.out[0 .. start + ulen]);
    }

    // ---- TCP ----------------------------------------------------------------

    fn handleTcp(self: *Proxy, src_ip: Addr4, dst_ip: Addr4, tcp: []const u8) !void {
        if (tcp.len < TCP_HDR_LEN) return;
        const src_port = std.mem.readInt(u16, tcp[0..2], .big);
        const dst_port = std.mem.readInt(u16, tcp[2..4], .big);
        const seq = std.mem.readInt(u32, tcp[4..8], .big);
        const ack = std.mem.readInt(u32, tcp[8..12], .big);
        const doff: usize = @as(usize, tcp[12] >> 4) * 4;
        const flags = tcp[13];
        const wnd = std.mem.readInt(u16, tcp[14..16], .big);
        if (doff < TCP_HDR_LEN or tcp.len < doff) return;
        const payload = tcp[doff..];

        const key = flowKey(src_ip, src_port, dst_ip, dst_port);
        var flow = self.tcp.get(key);

        if (flow == null) {
            if ((flags & TCP_SYN) == 0) {
                // Unknown flow without SYN: reset it so the guest gives up quickly.
                try self.sendTcpRaw(dst_ip, dst_port, src_ip, src_port, 0, seq +% @as(u32, @intCast(payload.len)) +% @as(u32, if (flags & TCP_FIN != 0) 1 else 0), TCP_RST | TCP_ACK, &.{});
                return;
            }
            flow = try self.openTcp(key, dst_ip, dst_port, seq);
        }
        const f = flow.?;
        f.last_activity_ms = self.now;
        f.guest_wnd = wnd;

        if ((flags & TCP_RST) != 0) {
            self.abortTcp(f, false);
            return;
        }

        if ((flags & TCP_ACK) != 0) try self.processAck(f, ack);

        if ((flags & TCP_SYN) != 0) {
            // Duplicate SYN; re-send SYN-ACK.
            try self.sendTcpFlags(f, TCP_SYN | TCP_ACK, f.isn, f.rcv_nxt);
            return;
        }

        if (payload.len > 0) {
            if (seq == f.rcv_nxt) {
                try f.to_host.appendSlice(self.alloc, payload);
                f.rcv_nxt +%= @intCast(payload.len);
                try self.flushToHost(f);
                if (f.state == .closed) return;
                try self.sendTcpFlags(f, TCP_ACK, f.snd_nxt, f.rcv_nxt);
            } else {
                // Retransmit or out-of-order: re-acknowledge what we have.
                try self.sendTcpFlags(f, TCP_ACK, f.snd_nxt, f.rcv_nxt);
            }
        }

        if ((flags & TCP_FIN) != 0) {
            // The payload (if any) was already accepted above, so rcv_nxt now
            // points just past it; the FIN occupies the next sequence number.
            if (seq +% @as(u32, @intCast(payload.len)) == f.rcv_nxt) {
                f.rcv_nxt +%= 1;
                f.guest_fin = true;
                try self.flushToHost(f);
                if (f.state == .closed) return;
                try self.sendTcpFlags(f, TCP_ACK, f.snd_nxt, f.rcv_nxt);
                try self.maybeFinish(f);
            }
        }

        try self.pumpHostToGuest(f);
    }

    fn openTcp(self: *Proxy, key: FlowKey, dst_ip: Addr4, dst_port: u16, guest_seq: u32) !*TcpFlow {
        const host_dst = self.hostDst(dst_ip);
        const fd = try socketHost(linux.SOCK.STREAM, host_dst, dst_port);

        const f = try self.alloc.create(TcpFlow);
        var seed: [4]u8 = undefined;
        _ = linux.getrandom(&seed, seed.len, 0);
        const isn = std.mem.readInt(u32, &seed, .little);
        // The SYN consumes `isn`, so data starts at isn + 1.
        const snd_start = isn +% 1;
        f.* = .{
            .key = key,
            .host_fd = fd,
            .isn = isn,
            .rcv_nxt = guest_seq +% 1,
            .snd_una = snd_start,
            .snd_sent = snd_start,
            .snd_nxt = snd_start,
            .last_activity_ms = self.now,
        };
        errdefer self.alloc.destroy(f);

        try self.tcp.put(self.alloc, key, f);
        try self.by_fd.put(self.alloc, fd, .{ .tcp = f });
        try epollAdd(self.epfd, fd, linux.EPOLL.IN | linux.EPOLL.OUT | linux.EPOLL.ET);

        // Optimistically complete the handshake; host connect finishes async.
        // The SYN-ACK is sent by handleTcp's SYN branch so a new connection
        // does not emit the reply twice.
        return f;
    }

    fn processAck(self: *Proxy, f: *TcpFlow, ack: u32) !void {
        if (f.state == .closed) return;
        if (seqBefore(ack, f.snd_una) or seqBefore(f.snd_nxt, ack)) return;
        const acked: usize = @intCast(ack -% f.snd_una);
        if (acked == 0) return;
        f.snd_una = ack;
        if (f.fin_sent and !seqBefore(ack, f.fin_seq +% 1)) f.fin_acked = true;
        f.tx_start += acked;
        if (f.tx_start >= f.tx.items.len) {
            f.tx.clearRetainingCapacity();
            f.tx_start = 0;
        } else if (f.tx_start > 8192) {
            compact(&f.tx, &f.tx_start);
        }
        f.rto_ms = RTO_INIT_MS;
        if (seqBefore(f.snd_sent, f.snd_una)) f.snd_sent = f.snd_una;
        try self.maybeFinish(f);
        try self.pumpHostToGuest(f);
    }

    fn flushToHost(self: *Proxy, f: *TcpFlow) !void {
        if (f.state == .closed or !f.host_connected) return;
        while (f.to_host_start < f.to_host.items.len) {
            const data = f.to_host.items[f.to_host_start..];
            const n = linux.write(f.host_fd, data.ptr, data.len);
            switch (linux.errno(n)) {
                .SUCCESS => {
                    f.to_host_start += n;
                },
                .INTR => continue,
                .AGAIN => break,
                else => return self.abortTcp(f, true),
            }
        }
        if (f.to_host_start >= f.to_host.items.len) {
            f.to_host.clearRetainingCapacity();
            f.to_host_start = 0;
        } else if (f.to_host_start > 8192) {
            compact(&f.to_host, &f.to_host_start);
        }
    }

    /// pumpHostToGuest moves bytes read from the host socket into the transmit
    /// buffer within the guest's advertised window, then transmits any bytes
    /// that have not yet been sent.
    fn pumpHostToGuest(self: *Proxy, f: *TcpFlow) anyerror!void {
        if (f.state == .closed) return;
        const window: usize = @max(@as(usize, f.guest_wnd), 1);
        var consumed: usize = 0;
        while (f.from_host.items.len - consumed > 0) {
            const in_flight = f.tx.items.len - f.tx_start;
            if (in_flight >= window) break;
            const room = @min(window - in_flight, self.mss);
            const chunk = f.from_host.items[consumed..][0..@min(room, f.from_host.items.len - consumed)];
            try f.tx.appendSlice(self.alloc, chunk);
            f.snd_nxt +%= @intCast(chunk.len);
            consumed += chunk.len;
        }
        if (consumed > 0) {
            const rem = f.from_host.items.len - consumed;
            std.mem.copyForwards(u8, f.from_host.items[0..rem], f.from_host.items[consumed..]);
            f.from_host.shrinkRetainingCapacity(rem);
            if (f.read_paused and f.from_host.items.len <= self.host_buf_low) {
                f.read_paused = false;
                self.setTcpReadInterest(f, true);
                // Pull whatever arrived while paused. When this pump was called
                // from inside readHost (in_read_host set), the enclosing read
                // loop already covers it.
                if (!f.in_read_host) try self.readHost(f);
            }
        }

        // Send the not-yet-transmitted tail [snd_sent, snd_nxt).
        if (seqBefore(f.snd_sent, f.snd_nxt)) {
            const base = f.tx_start + @as(usize, @intCast(f.snd_sent -% f.snd_una));
            var off = base;
            while (off < f.tx.items.len) {
                const seg = f.tx.items[off..@min(off + self.mss, f.tx.items.len)];
                try self.sendTcpData(f, f.snd_una +% @as(u32, @intCast(off - f.tx_start)), f.rcv_nxt, seg);
                off += seg.len;
            }
            f.snd_sent = f.snd_nxt;
            f.last_send_ms = self.now;
        }
        try self.maybeFinish(f);
    }

    fn maybeFinish(self: *Proxy, f: *TcpFlow) !void {
        if (f.state == .closed) return;
        if (f.guest_fin and !f.host_write_shutdown and f.to_host.items.len == f.to_host_start) {
            _ = linux.shutdown(f.host_fd, linux.SHUT.WR);
            f.host_write_shutdown = true;
        }
        if (f.host_eof and !f.fin_sent and f.tx.items.len == f.tx_start and f.from_host.items.len == 0) {
            const seq = f.snd_nxt;
            f.snd_nxt +%= 1;
            f.fin_seq = seq;
            f.fin_acked = false;
            try self.sendTcpFlags(f, TCP_FIN | TCP_ACK, seq, f.rcv_nxt);
            f.snd_sent = f.snd_nxt;
            f.fin_sent = true;
            f.last_send_ms = self.now;
            f.rto_ms = RTO_INIT_MS;
            f.state = .fin_wait;
        }
    }

    fn onTcpHostEvent(self: *Proxy, f: *TcpFlow, events: u32) !void {
        if (f.state == .closed) return;
        if ((events & linux.EPOLL.OUT) != 0) {
            if (!f.host_connected) {
                var err: i32 = 0;
                var len: linux.socklen_t = @sizeOf(i32);
                _ = linux.getsockopt(f.host_fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&err), &len);
                if (err != 0) return self.abortTcp(f, true);
                f.host_connected = true;
            }
            try self.flushToHost(f);
            if (f.state == .closed) return;
        }
        if ((events & (linux.EPOLL.IN | linux.EPOLL.HUP | linux.EPOLL.ERR)) != 0) {
            try self.readHost(f);
        }
    }

    /// setTcpReadInterest re-arms (or masks) the host fd's epoll interest.
    /// Reads pause at HOST_BUF_HIGH and resume once the guest drains the buffer;
    /// EPOLL_CTL_MOD re-arms edge-triggered mode so host data already queued is
    /// delivered when interest returns.
    fn setTcpReadInterest(self: *Proxy, f: *TcpFlow, enabled: bool) void {
        if (f.state == .closed) return;
        const events: u32 = linux.EPOLL.OUT | linux.EPOLL.ET |
            (if (enabled) linux.EPOLL.IN else @as(u32, 0));
        var ev = linux.epoll_event{ .events = events, .data = .{ .fd = f.host_fd } };
        _ = linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_MOD, f.host_fd, &ev);
    }

    fn readHost(self: *Proxy, f: *TcpFlow) anyerror!void {
        if (f.state == .closed or f.read_paused or f.in_read_host) return;
        f.in_read_host = true;
        defer f.in_read_host = false;

        var buf: [65535]u8 = undefined;
        // Read while there is room below the high-water mark. When the mark is
        // hit, mask the host fd's EPOLLIN; pumpHostToGuest drains from_host and,
        // once it drops below the low mark, unmasks and calls back here.
        while (true) {
            var stop = false;
            while (f.from_host.items.len < self.host_buf_high) {
                const n = linux.read(f.host_fd, &buf, buf.len);
                switch (linux.errno(n)) {
                    .SUCCESS => {},
                    .INTR => continue,
                    .AGAIN => {
                        stop = true;
                        break;
                    },
                    else => return self.abortTcp(f, true),
                }
                if (n > buf.len) return self.abortTcp(f, true);
                if (n == 0) {
                    // EOF: nothing more will ever arrive; do not loop again.
                    f.host_eof = true;
                    stop = true;
                    break;
                }
                f.last_activity_ms = self.now;
                try f.from_host.appendSlice(self.alloc, buf[0..n]);
            }
            if (f.from_host.items.len >= self.host_buf_high) {
                f.read_paused = true;
                self.setTcpReadInterest(f, false);
            }
            try self.pumpHostToGuest(f);
            // Stop when nothing more can be pulled (EAGAIN/EOF) or we are at the
            // mark. Otherwise the drain freed room and we loop for more.
            if (stop or f.read_paused) return;
        }
    }

    fn abortTcp(self: *Proxy, f: *TcpFlow, send_rst: bool) void {
        if (send_rst and f.state != .closed) {
            self.sendTcpRaw(keyDstIp(f.key), keyDstPort(f.key), keySrcIp(f.key), keySrcPort(f.key), f.snd_nxt, f.rcv_nxt, TCP_RST | TCP_ACK, &.{}) catch {};
        }
        self.removeTcp(f);
    }

    fn removeTcp(self: *Proxy, f: *TcpFlow) void {
        if (f.state == .closed) return;
        f.state = .closed;
        _ = self.by_fd.remove(f.host_fd);
        _ = linux.close(f.host_fd);
        f.host_fd = -1;
        _ = self.tcp.remove(f.key);
        self.dead.append(self.alloc, f) catch {
            freeTcp(self.alloc, f);
        };
    }

    // ---- tick / reaping -----------------------------------------------------

    fn tick(self: *Proxy) !void {
        // Reap flows removed since the last tick now that no caller can still
        // hold a pointer into them.
        for (self.dead.items) |f| freeTcp(self.alloc, f);
        self.dead.clearRetainingCapacity();

        var expired: std.ArrayListUnmanaged(*TcpFlow) = .empty;
        defer expired.deinit(self.alloc);

        var it = self.tcp.iterator();
        while (it.next()) |e| {
            const f = e.value_ptr.*;
            if (f.tx.items.len > f.tx_start and self.now - f.last_send_ms >= f.rto_ms) {
                // Retransmit the whole unacknowledged region (go-back-N).
                const unacked = f.tx.items[f.tx_start..];
                var off: usize = 0;
                while (off < unacked.len) {
                    const seg = unacked[off..@min(off + self.mss, unacked.len)];
                    try self.sendTcpData(f, f.snd_una +% @as(u32, @intCast(off)), f.rcv_nxt, seg);
                    off += seg.len;
                }
                f.last_send_ms = self.now;
                f.rto_ms = @min(f.rto_ms * 2, RTO_MAX_MS);
            } else if (f.fin_sent and !f.fin_acked and self.now - f.last_send_ms >= f.rto_ms) {
                try self.sendTcpFlags(f, TCP_FIN | TCP_ACK, f.fin_seq, f.rcv_nxt);
                f.last_send_ms = self.now;
                f.rto_ms = @min(f.rto_ms * 2, RTO_MAX_MS);
            }
            if (self.now - f.last_activity_ms > TCP_IDLE_MS) try expired.append(self.alloc, f);
        }
        for (expired.items) |f| self.removeTcp(f);

        var uexpired: std.ArrayListUnmanaged(*UdpFlow) = .empty;
        defer uexpired.deinit(self.alloc);
        var uit = self.udp.iterator();
        while (uit.next()) |e| {
            if (self.now - e.value_ptr.*.last_activity_ms > UDP_IDLE_MS) try uexpired.append(self.alloc, e.value_ptr.*);
        }
        for (uexpired.items) |f| {
            _ = self.by_fd.remove(f.host_fd);
            _ = linux.close(f.host_fd);
            _ = self.udp.remove(f.key);
            self.alloc.destroy(f);
        }
    }

    // ---- packet construction ------------------------------------------------

    /// ipHeader writes a 20-byte IPv4 header at the front of self.out and
    /// returns its length. The caller writes the transport header/body after it.
    fn ipHeader(self: *Proxy, src_ip: Addr4, dst_ip: Addr4, proto: u8, payload_len: usize) usize {
        const total = IP_HDR_LEN + payload_len;
        const hdr = self.out[0..IP_HDR_LEN];
        @memset(hdr, 0);
        hdr[0] = 0x45;
        std.mem.writeInt(u16, hdr[2..4], @intCast(total), .big);
        std.mem.writeInt(u16, hdr[4..6], @truncate(@as(u64, @bitCast(self.now))), .big);
        std.mem.writeInt(u16, hdr[6..8], 0x4000, .big); // don't fragment
        hdr[8] = 64;
        hdr[9] = proto;
        @memcpy(hdr[12..16], &src_ip);
        @memcpy(hdr[16..20], &dst_ip);
        std.mem.writeInt(u16, hdr[10..12], checksum(hdr), .big);
        return IP_HDR_LEN;
    }

    fn sendTcpFlags(self: *Proxy, f: *TcpFlow, flags: u8, seq: u32, ack: u32) !void {
        try self.sendTcpRaw(keyDstIp(f.key), keyDstPort(f.key), keySrcIp(f.key), keySrcPort(f.key), seq, ack, flags, &.{});
    }

    fn sendTcpData(self: *Proxy, f: *TcpFlow, seq: u32, ack: u32, payload: []const u8) !void {
        try self.sendTcpRaw(keyDstIp(f.key), keyDstPort(f.key), keySrcIp(f.key), keySrcPort(f.key), seq, ack, TCP_ACK | TCP_PSH, payload);
    }

    fn sendTcpRaw(self: *Proxy, src_ip: Addr4, src_port: u16, dst_ip: Addr4, dst_port: u16, seq: u32, ack: u32, flags: u8, payload: []const u8) !void {
        const is_syn = (flags & TCP_SYN) != 0;
        const opts_len: usize = if (is_syn) 4 else 0;
        const tcp_len = TCP_HDR_LEN + opts_len + payload.len;
        const start = self.ipHeader(src_ip, dst_ip, IP_PROTO_TCP, tcp_len);
        const tcp = self.out[start .. start + tcp_len];
        std.mem.writeInt(u16, tcp[0..2], src_port, .big);
        std.mem.writeInt(u16, tcp[2..4], dst_port, .big);
        std.mem.writeInt(u32, tcp[4..8], seq, .big);
        std.mem.writeInt(u32, tcp[8..12], ack, .big);
        tcp[12] = @intCast(((TCP_HDR_LEN + opts_len) / 4) << 4);
        tcp[13] = flags;
        std.mem.writeInt(u16, tcp[14..16], 65535, .big);
        std.mem.writeInt(u16, tcp[16..18], 0, .big);
        std.mem.writeInt(u16, tcp[18..20], 0, .big);
        if (is_syn) {
            // MSS option
            tcp[20] = 2;
            tcp[21] = 4;
            std.mem.writeInt(u16, tcp[22..24], @intCast(self.mss), .big);
        }
        @memcpy(tcp[TCP_HDR_LEN + opts_len ..], payload);
        std.mem.writeInt(u16, tcp[16..18], transportChecksum(src_ip, dst_ip, IP_PROTO_TCP, tcp), .big);
        self.writeTransport(self.out[0 .. start + tcp_len]);
    }

    /// hostDst rewrites the container's gateway address to host loopback so the
    /// guest can reach services bound on the host.
    fn hostDst(self: *Proxy, dst_ip: Addr4) Addr4 {
        if (std.mem.eql(u8, &dst_ip, &self.cfg.peer)) return .{ 127, 0, 0, 1 };
        return dst_ip;
    }
};

// ---- helpers ---------------------------------------------------------------

fn freeTcp(alloc: std.mem.Allocator, f: *TcpFlow) void {
    f.tx.deinit(alloc);
    f.from_host.deinit(alloc);
    f.to_host.deinit(alloc);
    alloc.destroy(f);
}

fn setNonblock(fd: i32) !void {
    const flags: usize = @intCast(try checkRc(linux.fcntl(fd, linux.F.GETFL, 0)));
    try check(linux.fcntl(fd, linux.F.SETFL, flags | @as(usize, @intCast(linux.SOCK.NONBLOCK))));
}

fn epollAdd(epfd: i32, fd: i32, events: u32) !void {
    var ev = linux.epoll_event{ .events = events, .data = .{ .fd = fd } };
    try check(linux.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, fd, &ev));
}

fn socketHost(sock_type: u32, ip: Addr4, port: u16) !i32 {
    const rc = linux.socket(linux.AF.INET, sock_type | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    try check(rc);
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);

    var addr: linux.sockaddr.in = .{ .family = linux.AF.INET, .port = 0, .addr = 0 };
    addr.port = std.mem.nativeToBig(u16, port);
    @memcpy(std.mem.asBytes(&addr.addr), &ip);
    const crc = linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in));
    // A nonblocking TCP connect returns EINPROGRESS; completion or failure is
    // reported later via EPOLLOUT/SO_ERROR. UDP connects immediately.
    switch (linux.errno(crc)) {
        .SUCCESS, .INPROGRESS => {},
        else => return error.ConnectionFailed,
    }
    return fd;
}

fn compact(list: *std.ArrayListUnmanaged(u8), start: *usize) void {
    if (start.* == 0) return;
    const rem = list.items.len - start.*;
    std.mem.copyForwards(u8, list.items[0..rem], list.items[start.*..]);
    list.shrinkRetainingCapacity(rem);
    start.* = 0;
}

fn addBytes(sum0: u32, data: []const u8) u32 {
    var sum = sum0;
    var i: usize = 0;
    while (i + 1 < data.len) : (i += 2) {
        sum += (@as(u32, data[i]) << 8) | data[i + 1];
    }
    if (i < data.len) sum += @as(u32, data[i]) << 8;
    return sum;
}

fn fold(sum0: u32) u16 {
    var sum = sum0;
    while ((sum >> 16) != 0) sum = (sum & 0xffff) + (sum >> 16);
    return @truncate(~sum);
}

fn checksum(data: []const u8) u16 {
    return fold(addBytes(0, data));
}

fn transportChecksum(src_ip: Addr4, dst_ip: Addr4, proto: u8, seg: []const u8) u16 {
    var sum: u32 = 0;
    sum = addBytes(sum, &src_ip);
    sum = addBytes(sum, &dst_ip);
    sum += proto;
    sum += @as(u32, @intCast(seg.len));
    sum = addBytes(sum, seg);
    return fold(sum);
}

fn check(rc: usize) !void {
    const err = linux.errno(rc);
    if (err == .SUCCESS) return;
    return switch (err) {
        .AGAIN => error.WouldBlock,
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .INVAL => error.InvalidArgument,
        else => error.Unexpected,
    };
}

/// tcpFlagsText renders the set TCP flags as compact letters (S/A/F/R/P).
fn tcpFlagsText(buf: []u8, flags: u8) []const u8 {
    var n: usize = 0;
    if (flags & TCP_SYN != 0) {
        buf[n] = 'S';
        n += 1;
    }
    if (flags & TCP_ACK != 0) {
        buf[n] = 'A';
        n += 1;
    }
    if (flags & TCP_FIN != 0) {
        buf[n] = 'F';
        n += 1;
    }
    if (flags & TCP_RST != 0) {
        buf[n] = 'R';
        n += 1;
    }
    if (flags & TCP_PSH != 0) {
        buf[n] = 'P';
        n += 1;
    }
    return buf[0..n];
}

/// formatSummary renders a one-line summary of an IPv4 packet:
/// `tcp 10.0.2.15:40000 -> 1.1.1.1:80 len=0 flags=S`. It returns null for a
/// packet it cannot summarize (short, non-IPv4, or truncated headers), so
/// logging is a no-op for anything the proxy would not otherwise handle.
fn formatSummary(buf: []u8, pkt: []const u8) ?[]const u8 {
    if (pkt.len < IP_HDR_LEN) return null;
    if (pkt[0] >> 4 != 4) return null;
    const ihl: usize = @as(usize, pkt[0] & 0x0f) * 4;
    if (ihl < IP_HDR_LEN or pkt.len < ihl) return null;
    const total = std.mem.readInt(u16, pkt[2..4], .big);
    if (total < ihl or total > pkt.len) return null;

    const src_ip = pkt[12..16];
    const dst_ip = pkt[16..20];
    const proto = pkt[9];
    const body = pkt[ihl..total];

    switch (proto) {
        IP_PROTO_TCP => {
            if (body.len < TCP_HDR_LEN) return null;
            const sport = std.mem.readInt(u16, body[0..2], .big);
            const dport = std.mem.readInt(u16, body[2..4], .big);
            const doff: usize = @as(usize, body[12] >> 4) * 4;
            if (doff < TCP_HDR_LEN or body.len < doff) return null;
            var fb: [8]u8 = undefined;
            const flags = tcpFlagsText(&fb, body[13]);
            return std.fmt.bufPrint(buf, "tcp {d}.{d}.{d}.{d}:{d} -> {d}.{d}.{d}.{d}:{d} len={d} flags={s}", .{
                src_ip[0],       src_ip[1], src_ip[2], src_ip[3], sport,
                dst_ip[0],       dst_ip[1], dst_ip[2], dst_ip[3], dport,
                body.len - doff, flags,
            }) catch null;
        },
        IP_PROTO_UDP => {
            if (body.len < UDP_HDR_LEN) return null;
            const sport = std.mem.readInt(u16, body[0..2], .big);
            const dport = std.mem.readInt(u16, body[2..4], .big);
            return std.fmt.bufPrint(buf, "udp {d}.{d}.{d}.{d}:{d} -> {d}.{d}.{d}.{d}:{d} len={d}", .{
                src_ip[0],              src_ip[1], src_ip[2], src_ip[3], sport,
                dst_ip[0],              dst_ip[1], dst_ip[2], dst_ip[3], dport,
                body.len - UDP_HDR_LEN,
            }) catch null;
        },
        IP_PROTO_ICMP => {
            if (body.len < 4) return null;
            const kind = switch (body[0]) {
                0 => "echo-reply",
                3 => "dest-unreachable",
                8 => "echo-request",
                11 => "time-exceeded",
                else => null,
            };
            if (kind) |k| {
                return std.fmt.bufPrint(buf, "icmp {d}.{d}.{d}.{d} -> {d}.{d}.{d}.{d} {s} len={d}", .{
                    src_ip[0], src_ip[1], src_ip[2], src_ip[3],
                    dst_ip[0], dst_ip[1], dst_ip[2], dst_ip[3],
                    k,         body.len,
                }) catch null;
            }
            return std.fmt.bufPrint(buf, "icmp {d}.{d}.{d}.{d} -> {d}.{d}.{d}.{d} type={d} len={d}", .{
                src_ip[0], src_ip[1], src_ip[2], src_ip[3],
                dst_ip[0], dst_ip[1], dst_ip[2], dst_ip[3],
                body[0],   body.len,
            }) catch null;
        },
        else => return std.fmt.bufPrint(buf, "ip proto={d} {d}.{d}.{d}.{d} -> {d}.{d}.{d}.{d} len={d}", .{
            proto,
            src_ip[0],
            src_ip[1],
            src_ip[2],
            src_ip[3],
            dst_ip[0],
            dst_ip[1],
            dst_ip[2],
            dst_ip[3],
            body.len,
        }) catch null,
    }
}

fn checkRc(rc: usize) !i32 {
    try check(rc);
    return @intCast(rc);
}

test "checksum roundtrip" {
    const hdr = [_]u8{ 0x45, 0x00, 0x00, 0x28, 0x00, 0x00, 0x40, 0x00, 0x40, 0x06, 0, 0, 10, 0, 2, 15, 10, 0, 2, 2 };
    var copy: [20]u8 = undefined;
    @memcpy(&copy, &hdr);
    const ck = checksum(&hdr);
    std.mem.writeInt(u16, copy[10..12], ck, .big);
    try std.testing.expectEqual(@as(u16, 0), checksum(&copy));
}

test "flow key roundtrip" {
    const k = flowKey(.{ 10, 0, 2, 15 }, 4242, .{ 1, 1, 1, 1 }, 443);
    try std.testing.expectEqualSlices(u8, &.{ 10, 0, 2, 15 }, &keySrcIp(k));
    try std.testing.expectEqual(@as(u16, 4242), keySrcPort(k));
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1 }, &keyDstIp(k));
    try std.testing.expectEqual(@as(u16, 443), keyDstPort(k));
}

// buildPacket assembles an IPv4 header + `body` for formatSummary tests.
fn buildPacket(dst_ip: Addr4, proto: u8, body: []const u8) [60]u8 {
    var pkt: [60]u8 = @splat(0);
    const total = IP_HDR_LEN + body.len;
    pkt[0] = 0x45;
    std.mem.writeInt(u16, pkt[2..4], @intCast(total), .big);
    pkt[8] = 64;
    pkt[9] = proto;
    @memcpy(pkt[12..16], &[_]u8{ 10, 0, 2, 15 });
    @memcpy(pkt[16..20], &dst_ip);
    @memcpy(pkt[IP_HDR_LEN..total], body);
    return pkt;
}

test "formatSummary tcp" {
    var body: [TCP_HDR_LEN]u8 = @splat(0);
    std.mem.writeInt(u16, body[0..2], 40000, .big);
    std.mem.writeInt(u16, body[2..4], 80, .big);
    body[12] = 5 << 4;
    body[13] = TCP_SYN;
    const pkt = buildPacket(.{ 1, 1, 1, 1 }, IP_PROTO_TCP, &body);
    var buf: [160]u8 = undefined;
    const line = formatSummary(&buf, pkt[0 .. IP_HDR_LEN + body.len]).?;
    try std.testing.expectEqualStrings("tcp 10.0.2.15:40000 -> 1.1.1.1:80 len=0 flags=S", line);
}

test "formatSummary udp" {
    var body: [UDP_HDR_LEN + 4]u8 = @splat(0);
    std.mem.writeInt(u16, body[0..2], 5353, .big);
    std.mem.writeInt(u16, body[2..4], 53, .big);
    const pkt = buildPacket(.{ 8, 8, 8, 8 }, IP_PROTO_UDP, &body);
    var buf: [160]u8 = undefined;
    const line = formatSummary(&buf, pkt[0 .. IP_HDR_LEN + body.len]).?;
    try std.testing.expectEqualStrings("udp 10.0.2.15:5353 -> 8.8.8.8:53 len=4", line);
}

test "formatSummary icmp" {
    var body: [8]u8 = @splat(0);
    body[0] = 8;
    const pkt = buildPacket(.{ 1, 1, 1, 1 }, IP_PROTO_ICMP, &body);
    var buf: [160]u8 = undefined;
    const line = formatSummary(&buf, pkt[0 .. IP_HDR_LEN + body.len]).?;
    try std.testing.expectEqualStrings("icmp 10.0.2.15 -> 1.1.1.1 echo-request len=8", line);
}

test "formatSummary rejects short and non-ipv4" {
    var buf: [160]u8 = undefined;
    try std.testing.expect(formatSummary(&buf, &[_]u8{ 0x45, 0 }) == null);
    var pkt6: [40]u8 = @splat(0);
    pkt6[0] = 0x60;
    try std.testing.expect(formatSummary(&buf, &pkt6) == null);
}

/// makePair returns a connected AF_UNIX stream socketpair (the tun/stop fds
/// and host sockets the proxy tests use).
fn makePair() ![2]std.posix.fd_t {
    var fds: [2]i32 = undefined;
    try check(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &fds));
    return .{ fds[0], fds[1] };
}

/// closePair closes both ends of a socketpair.
fn closePair(pair: [2]std.posix.fd_t) void {
    _ = linux.close(pair[0]);
    _ = linux.close(pair[1]);
}

/// testProxy creates a Proxy (allocating through `pool`) backed by a socketpair
/// standing in for the tun and stop fds, for tests that only exercise flow
/// bookkeeping and buffering.
fn testProxy(pool: *Pool) !struct { proxy: Proxy, wake: [2]std.posix.fd_t } {
    const wake = try makePair();
    errdefer closePair(wake);
    const proxy = try Proxy.init(pool.allocator(), tunTransport(wake[0]), wake[1], .{
        .ip = .{ 10, 0, 2, 15 },
        .peer = .{ 10, 0, 2, 2 },
        .mtu = 1500,
    });
    return .{ .proxy = proxy, .wake = wake };
}

/// addTestFlow registers a fresh TcpFlow on `host_fd` in the proxy maps and
/// epoll set, returning it. It allocates through the proxy's own allocator so
/// the maps and the flow are freed consistently.
fn addTestFlow(proxy: *Proxy, host_fd: std.posix.fd_t, port: u16) !*TcpFlow {
    const alloc = proxy.alloc;
    // Production host sockets are non-blocking; match that so readHost's read
    // loop stops on EAGAIN instead of blocking the test.
    try setNonblock(host_fd);
    const key = flowKey(.{ 10, 0, 2, 15 }, port, .{ 1, 1, 1, 1 }, 443);
    const f = try alloc.create(TcpFlow);
    f.* = .{
        .key = key,
        .host_fd = host_fd,
        .isn = 0,
        .rcv_nxt = 0,
        .snd_una = 0,
        .snd_sent = 0,
        .snd_nxt = 0,
        .last_activity_ms = 0,
    };
    try proxy.tcp.put(alloc, key, f);
    try proxy.by_fd.put(alloc, host_fd, .{ .tcp = f });
    try epollAdd(proxy.epfd, host_fd, linux.EPOLL.IN | linux.EPOLL.OUT | linux.EPOLL.ET);
    return f;
}

test "pool recycles freed buffers instead of carving new ones" {
    const alloc = std.testing.allocator;
    var pool = Pool.init(alloc, 1 << 20);
    defer pool.deinit();
    const a = pool.allocator();

    const first = try a.alloc(u8, 100);
    const addr = first.ptr;
    const used_after_alloc = pool.used;
    a.free(first);

    // A same-class request must reuse the freed block, not carve new memory.
    const second = try a.alloc(u8, 120);
    try std.testing.expectEqual(addr, second.ptr);
    try std.testing.expectEqual(used_after_alloc, pool.used);
    a.free(second);
}

test "pool caps its footprint" {
    const alloc = std.testing.allocator;
    var pool = Pool.init(alloc, 64 * 1024);
    defer pool.deinit();
    const a = pool.allocator();

    const a1 = try a.alloc(u8, 32 * 1024);
    const a2 = try a.alloc(u8, 32 * 1024);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 32 * 1024));
    // Freeing returns the blocks to the pool, so the next allocation fits again.
    a.free(a1);
    const a3 = try a.alloc(u8, 32 * 1024);
    a.free(a2);
    a.free(a3);
}

test "proxy frees flow buffers and maps (no leak)" {
    const alloc = std.testing.allocator;
    var pool = Pool.init(alloc, 1 << 20);
    defer pool.deinit();
    var t = try testProxy(&pool);
    defer closePair(t.wake);
    const proxy = &t.proxy;
    defer proxy.deinit();

    const hp = try makePair();
    defer _ = linux.close(hp[1]);

    const f = try addTestFlow(proxy, hp[0], 40000);
    try f.from_host.appendSlice(proxy.alloc, "hello world");
    try f.tx.appendSlice(proxy.alloc, "transmit");
    try f.to_host.appendSlice(proxy.alloc, "pending");

    // removeTcp closes the host fd and queues the flow; tick reaps it.
    proxy.removeTcp(f);
    try proxy.tick();
}

test "readHost caps buffered bytes and pauses, then resumes when drained" {
    const alloc = std.testing.allocator;
    var pool = Pool.init(alloc, 1 << 20);
    defer pool.deinit();
    var t = try testProxy(&pool);
    defer closePair(t.wake);
    const proxy = &t.proxy;
    defer proxy.deinit();
    proxy.host_buf_high = 512;
    proxy.host_buf_low = 256;

    const hp = try makePair();
    defer _ = linux.close(hp[1]);
    const payload = @as([4096]u8, @splat(0xAB));
    var written: usize = 0;
    while (written < payload.len) {
        const w = linux.write(hp[1], payload[written..].ptr, payload.len - written);
        if (linux.errno(w) != .SUCCESS) break;
        written += w;
    }

    const f = try addTestFlow(proxy, hp[0], 40000);
    // A small guest window keeps most of the payload buffered after the pump,
    // so the pause survives.
    f.guest_wnd = 1000;

    try proxy.readHost(f);
    // Reads stop at the high-water mark (allowing for one read's worth of
    // overshoot) and the flow pauses with data still buffered.
    try std.testing.expect(f.read_paused);
    try std.testing.expect(f.from_host.items.len > proxy.host_buf_low);

    // Once the guest acknowledges the in-flight bytes (freeing tx) and the
    // buffer is below the low-water mark, the next pump resumes host reads
    // (and, with room now above the buffer, does not immediately re-pause).
    f.tx.clearRetainingCapacity();
    f.tx_start = 0;
    proxy.host_buf_high = 8192;
    proxy.host_buf_low = 8192;
    try proxy.pumpHostToGuest(f);
    try std.testing.expect(!f.read_paused);
}
