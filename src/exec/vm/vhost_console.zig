//! vhost_console.zig is a vhost-user-console backend: crosvm attaches a guest
//! virtio-console device to it (via `--vhost-user type=console,socket=...`)
//! and the backend moves the bytes the guest writes to each port into a job
//! log stream.
//!
//! Multiport virtio-console is what makes per-stream logs possible: the
//! backend advertises VIRTIO_CONSOLE_F_MULTIPORT and the driver's
//! `/dev/vportXpY` devices appear with the names the backend assigns over the
//! control queue. We expose one port called "stdout" and one called "stderr";
//! the guest's init opens the named ports and dup2s them onto the process's
//! fds.
//!
//! The wire protocol is the standard vhost-user one (the transport lives in
//! vhost_user.zig). Multiport queue layout, from the virtio spec:
//!
//!   queue 0/1: port 0 receive/transmit
//!   queue 2/3: control receive/transmit
//!   queue 4/5: port 1 receive/transmit
//!
//! Only the transmit queues carry data we care about, and the control pair
//! drives the multiport handshake: the driver sends DEVICE_READY, the backend
//! replies DEVICE_ADD + PORT_NAME for every port, the driver answers
//! PORT_READY per port, and the backend replies PORT_OPEN. A single epoll
//! loop services the connection, the queue kicks, and the stop eventfd.
const std = @import("std");
const linux = std.os.linux;
const vh = @import("vhost_user.zig");

/// Virtio console features.
const VIRTIO_CONSOLE_F_MULTIPORT: u64 = 1 << 1;
const VIRTIO_F_VERSION_1: u64 = 1 << 32;

/// The ports we expose, in id order: port 0 is "stdout", port 1 "stderr".
const PORT_NAMES = [_][]const u8{ "stdout", "stderr" };
const NUM_PORTS: usize = PORT_NAMES.len;
const NUM_QUEUES: usize = 2 + 2 * NUM_PORTS;

/// Multiport queue indices. Port 0 is special-cased by the spec; the control
/// queues and the remaining ports follow.
const Q_CONTROL_RX: usize = 2;
const Q_CONTROL_TX: usize = 3;

fn rxQueue(port: usize) usize {
    return if (port == 0) 0 else 2 + 2 * port;
}
fn txQueue(port: usize) usize {
    return rxQueue(port) + 1;
}

/// Virtio console control events (virtio spec).
const VIRTIO_CONSOLE_DEVICE_READY: u16 = 0;
const VIRTIO_CONSOLE_DEVICE_ADD: u16 = 1;
const VIRTIO_CONSOLE_PORT_READY: u16 = 3;
const VIRTIO_CONSOLE_PORT_OPEN: u16 = 6;
const VIRTIO_CONSOLE_PORT_NAME: u16 = 7;

/// Control responses are tiny (8-byte header plus a port name).
const MAX_CONTROL: usize = 64;

/// Config is one console backend: the log writer for each port, in id order.
pub const Config = struct {
    writers: [NUM_PORTS]*std.Io.Writer,
};

/// Pending is one queued control response not yet delivered to the driver.
const Pending = struct {
    len: usize = 0,
    buf: [MAX_CONTROL]u8 = undefined,
};

const Backend = struct {
    alloc: std.mem.Allocator,
    cfg: Config,
    mem: vh.GuestMem,
    vrings: [NUM_QUEUES]vh.Vring = @splat(.{}),
    pending: std.ArrayListUnmanaged(Pending) = .empty,
    epfd: i32 = -1,

    fn deinit(self: *Backend) void {
        for (&self.vrings) |*v| v.close();
        self.mem.deinit();
        self.pending.deinit(self.alloc);
    }

    /// pushControl queues a control response for the driver.
    fn pushControl(self: *Backend, id: u32, event: u16, value: u16, data: []const u8) void {
        var p: Pending = .{};
        std.mem.writeInt(u32, p.buf[0..4], id, .little);
        std.mem.writeInt(u16, p.buf[4..6], event, .little);
        std.mem.writeInt(u16, p.buf[6..8], value, .little);
        const n = @min(data.len, MAX_CONTROL - 8);
        @memcpy(p.buf[8 .. 8 + n], data[0..n]);
        p.len = 8 + n;
        self.pending.append(self.alloc, p) catch {};
    }

    fn handleControlEvent(self: *Backend, id: u32, event: u16, value: u16) void {
        switch (event) {
            VIRTIO_CONSOLE_DEVICE_READY => {
                if (value != 1) return;
                for (PORT_NAMES, 0..) |name, i| {
                    const port: u32 = @intCast(i);
                    self.pushControl(port, VIRTIO_CONSOLE_DEVICE_ADD, 0, &.{});
                    self.pushControl(port, VIRTIO_CONSOLE_PORT_NAME, 0, name);
                }
            },
            VIRTIO_CONSOLE_PORT_READY => {
                if (value != 1) return;
                self.pushControl(id, VIRTIO_CONSOLE_PORT_OPEN, 1, &.{});
            },
            else => {},
        }
    }

    /// flushControlRx drains pending control responses into the driver's
    /// control receive queue, one message per offered buffer.
    fn flushControlRx(self: *Backend) void {
        const v = &self.vrings[Q_CONTROL_RX];
        while (self.pending.items.len > 0) {
            const head = v.popAvail(&self.mem) orelse break;
            const d = v.descAt(&self.mem, head) orelse break;
            if (d.flags & vh.VRING_DESC_F_WRITE == 0) {
                v.addUsed(&self.mem, head, 0);
                continue;
            }
            const dst = self.mem.regionForGpa(d.addr) orelse {
                v.addUsed(&self.mem, head, 0);
                continue;
            };
            const p = self.pending.orderedRemove(0);
            const n = @min(p.len, @as(usize, d.len));
            @memcpy(dst[0..n], p.buf[0..n]);
            v.addUsed(&self.mem, head, @intCast(n));
        }
    }

    fn drainControlTx(self: *Backend) void {
        const v = &self.vrings[Q_CONTROL_TX];
        while (v.popAvail(&self.mem)) |head| {
            var bytes: [MAX_CONTROL]u8 = undefined;
            var total: usize = 0;
            var idx = head;
            var hops: usize = 0;
            while (hops < v.num and hops < 8) : (hops += 1) {
                const d = v.descAt(&self.mem, idx) orelse break;
                if (d.flags & vh.VRING_DESC_F_WRITE != 0) break;
                const src = self.mem.regionForGpa(d.addr) orelse break;
                const n = @min(@as(usize, d.len), bytes.len - total);
                @memcpy(bytes[total .. total + n], src[0..n]);
                total += n;
                if (d.flags & vh.VRING_DESC_F_NEXT == 0) break;
                idx = d.next;
            }
            v.addUsed(&self.mem, head, @intCast(total));
            if (total < 8) continue;
            const id = std.mem.readInt(u32, bytes[0..4], .little);
            const event = std.mem.readInt(u16, bytes[4..6], .little);
            const value = std.mem.readInt(u16, bytes[6..8], .little);
            self.handleControlEvent(id, event, value);
        }
        self.flushControlRx();
    }

    /// drainPort writes every available guest->host buffer for `port` to its
    /// log. Writing each descriptor's bytes straight through avoids copying a
    /// chain into a temporary.
    fn drainPort(self: *Backend, port: usize) void {
        const v = &self.vrings[txQueue(port)];
        const writer = self.cfg.writers[port];
        while (v.popAvail(&self.mem)) |head| {
            var total: usize = 0;
            var idx = head;
            var hops: usize = 0;
            while (hops < v.num and hops < 64) : (hops += 1) {
                const d = v.descAt(&self.mem, idx) orelse break;
                if (d.flags & vh.VRING_DESC_F_WRITE != 0) break;
                const src = self.mem.regionForGpa(d.addr) orelse break;
                const n: usize = d.len;
                writer.writeAll(src[0..n]) catch {};
                total += n;
                if (d.flags & vh.VRING_DESC_F_NEXT == 0) break;
                idx = d.next;
            }
            v.addUsed(&self.mem, head, @intCast(total));
        }
        // The log writer is buffered; make the guest's bytes readable now
        // rather than only when the job flushes its logs at teardown.
        writer.flush() catch {};
    }

    fn drainKick(self: *Backend, fd: i32) void {
        var count: u64 = 0;
        _ = linux.read(fd, std.mem.asBytes(&count).ptr, 8);
        if (fd == self.vrings[Q_CONTROL_TX].kick_fd) {
            self.drainControlTx();
            return;
        }
        for (0..NUM_PORTS) |port| {
            if (fd == self.vrings[txQueue(port)].kick_fd) {
                self.drainPort(port);
                return;
            }
        }
    }

    /// drainAll flushes every port's transmit queue. Called when the frontend
    /// goes away or the run stops: the guest may have kicked its last bytes
    /// just before either, and the epoll loop must not drop them.
    fn drainAll(self: *Backend) void {
        for (0..NUM_PORTS) |port| self.drainPort(port);
    }

    /// sendConfig serves GET_CONFIG: the request payload is the 12-byte
    /// VhostUserConfig followed by `size` placeholder bytes, and the reply is
    /// the same header followed by the requested slice of the console config.
    fn sendConfig(self: *Backend, conn: i32, request: u32, body: []const u8) !void {
        _ = self;
        if (body.len < 12) return error.ShortMessage;
        const offset = std.mem.readInt(u32, body[0..4], .little);
        const size = std.mem.readInt(u32, body[4..8], .little);
        const flags = std.mem.readInt(u32, body[8..12], .little);
        if (size > body.len - 12) return error.ShortMessage;

        // virtio_console_config: cols u16, rows u16, max_nr_ports u32,
        // emerg_wr u32. Nothing else is populated (F_SIZE is not offered).
        var config: [12]u8 = @splat(0);
        std.mem.writeInt(u32, config[4..8], NUM_PORTS, .little);

        var data: [64]u8 = @splat(0);
        const dev_off: usize = if (offset >= vh.VHOST_USER_CONFIG_OFFSET) offset - vh.VHOST_USER_CONFIG_OFFSET else offset;
        if (dev_off < config.len) {
            const n = @min(size, config.len - dev_off);
            @memcpy(data[0..n], config[dev_off .. dev_off + n]);
        }

        var msg: [12 + 12 + 64]u8 = undefined;
        std.mem.writeInt(u32, msg[0..4], request, .little);
        std.mem.writeInt(u32, msg[4..8], vh.VERSION_FLAG | vh.REPLY_FLAG, .little);
        std.mem.writeInt(u32, msg[8..12], 12 + size, .little);
        std.mem.writeInt(u32, msg[12..16], offset, .little);
        std.mem.writeInt(u32, msg[16..20], size, .little);
        std.mem.writeInt(u32, msg[20..24], flags, .little);
        if (size > 0) @memcpy(msg[24 .. 24 + size], data[0..size]);
        try vh.sendMessage(conn, msg[0 .. 24 + size]);
    }

    fn handleConn(self: *Backend, conn: i32) !void {
        var buf: [4096]u8 = undefined;
        var fds: [vh.MAX_MEM_REGIONS]i32 = undefined;
        const r = try vh.recvMessage(conn, &buf, &fds);
        if (r.n < 12) return error.ShortMessage;
        const request = std.mem.readInt(u32, buf[0..4], .little);
        const size = std.mem.readInt(u32, buf[8..12], .little);
        if (r.n < 12 + size) return error.ShortMessage;
        const body = buf[12 .. 12 + size];
        const req: vh.Req = @fromBackingInt(@intCast(request));

        switch (req) {
            // SET_* requests are not acknowledged: REPLY_ACK is not negotiated,
            // so crosvm never sets need_reply and never reads a reply.
            .set_owner, .reset_owner, .set_features, .set_protocol_features => {},
            .get_features => try vh.sendU64Reply(conn, request, VIRTIO_F_VERSION_1 | vh.VHOST_USER_F_PROTOCOL_FEATURES | VIRTIO_CONSOLE_F_MULTIPORT),
            .get_protocol_features => try vh.sendU64Reply(conn, request, vh.VHOST_USER_PROTOCOL_F_MQ | vh.VHOST_USER_PROTOCOL_F_CONFIG),
            .set_mem_table => try self.mem.handleMemTable(body, fds[0..r.nfds]),
            .set_vring_num => {
                if (body.len >= 8) {
                    const index = std.mem.readInt(u32, body[0..4], .little);
                    if (index < NUM_QUEUES) self.vrings[index].num = std.mem.readInt(u32, body[4..8], .little);
                }
            },
            .set_vring_addr => {
                if (body.len < 40) return error.ShortMessage;
                const index = std.mem.readInt(u32, body[0..4], .little);
                if (index < NUM_QUEUES) {
                    const v = &self.vrings[index];
                    v.desc_addr = std.mem.readInt(u64, body[8..16], .little);
                    v.used_addr = std.mem.readInt(u64, body[16..24], .little);
                    v.avail_addr = std.mem.readInt(u64, body[24..32], .little);
                }
            },
            .set_vring_base, .set_vring_enable => {
                if (body.len >= 8) {
                    const index = std.mem.readInt(u32, body[0..4], .little);
                    const num = std.mem.readInt(u32, body[4..8], .little);
                    if (index < NUM_QUEUES) {
                        if (req == .set_vring_base) {
                            self.vrings[index].last_avail = @intCast(num);
                        } else {
                            self.vrings[index].enabled = num == 1;
                        }
                    }
                }
            },
            .set_vring_kick, .set_vring_call, .set_vring_err => {
                if (body.len >= 4 and r.nfds >= 1) {
                    const index = std.mem.readInt(u32, body[0..4], .little);
                    if (index < NUM_QUEUES) {
                        const v = &self.vrings[index];
                        if (req == .set_vring_kick) {
                            if (v.kick_fd >= 0) _ = linux.close(v.kick_fd);
                            v.kick_fd = fds[0];
                            vh.epollAdd(self.epfd, v.kick_fd, linux.EPOLL.IN) catch {};
                        } else if (req == .set_vring_call) {
                            if (v.call_fd >= 0) _ = linux.close(v.call_fd);
                            v.call_fd = fds[0];
                        } else {
                            _ = linux.close(fds[0]);
                        }
                    } else {
                        _ = linux.close(fds[0]);
                    }
                }
            },
            .get_vring_base => try vh.sendU64Reply(conn, request, 0),
            .get_queue_num => try vh.sendU64Reply(conn, request, NUM_QUEUES),
            .get_config => try self.sendConfig(conn, request, body),
            .set_config => {},
            else => {},
        }
    }
};

/// serve accepts one frontend connection, negotiates the console device, and
/// runs it until `stop_fd` is readable. It is started as a thread by the
/// executor.
pub fn serve(alloc: std.mem.Allocator, listener_fd: i32, cfg: Config, stop_fd: i32) !void {
    const conn = (try vh.waitAccept(listener_fd, stop_fd)) orelse return;
    defer _ = linux.close(conn);

    const epfd = try vh.checkRc(@intCast(linux.epoll_create1(linux.EPOLL.CLOEXEC)));
    defer _ = linux.close(epfd);

    var backend = Backend{
        .alloc = alloc,
        .cfg = cfg,
        .mem = .{ .alloc = alloc },
        .epfd = epfd,
    };
    defer backend.deinit();

    try vh.epollAdd(epfd, conn, linux.EPOLL.IN);
    try vh.epollAdd(epfd, stop_fd, linux.EPOLL.IN);

    var events: [16]linux.epoll_event = undefined;
    while (true) {
        const n = linux.epoll_wait(epfd, &events, events.len, -1);
        if (linux.errno(n) == .INTR) continue;
        if (n <= 0) continue;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const fd = events[i].data.fd;
            if (fd == stop_fd) {
                // The guest may have written and kicked right before it
                // stopped. Drain every port once more before returning so the
                // last bytes reach the logs.
                backend.drainAll();
                return;
            }
            if (fd == conn) {
                backend.handleConn(conn) catch |err| switch (err) {
                    error.PeerClosed, error.RecvFailed, error.SendFailed => {
                        backend.drainAll();
                        return;
                    },
                    else => return err,
                };
                continue;
            }
            backend.drainKick(fd);
        }
    }
}

test {
    std.testing.refAllDecls(@This());
}
