//! vhost_user.zig holds the parts of a vhost-user device frontend that are the
//! same for every backend: the message transport (a 12-byte native-endian
//! header `{u32 request; u32 flags; u32 size}`, `size` bytes of payload, and
//! any file descriptors in SCM_RIGHTS ancillary data), the guest-memory table
//! from SET_MEM_TABLE, and split-virtqueue access. The device-specific
//! backends (vhost_net, vhost_console) own their vrings and data paths and use
//! these primitives.
//!
//! vhost_net predates this module and still carries its own copies of these
//! primitives; it should migrate here so the two backends share one transport.
const std = @import("std");
const linux = std.os.linux;

/// VHOST_USER_F_PROTOCOL_FEATURES: the backend understands the protocol
/// feature bits and will exchange them via GET/SET_PROTOCOL_FEATURES.
pub const VHOST_USER_F_PROTOCOL_FEATURES: u64 = 1 << 30;

/// vhost-user protocol features we may advertise.
pub const VHOST_USER_PROTOCOL_F_MQ: u64 = 1 << 0;
pub const VHOST_USER_PROTOCOL_F_CONFIG: u64 = 1 << 9;

/// vhost-user config space is offset 0x100..0x1000 in the protocol's world.
pub const VHOST_USER_CONFIG_OFFSET: u32 = 0x100;
pub const VHOST_USER_CONFIG_SIZE: u32 = 0x1000;

/// The maximum number of guest memory regions we accept in SET_MEM_TABLE.
pub const MAX_MEM_REGIONS: usize = 32;

/// crosvm's request codes (FrontendReq).
pub const Req = enum(u32) {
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

/// MsgHeader is the 12-byte vhost-user message header. flags: version=1 in
/// bits 0..1, is_reply bit 2, need_reply bit 3.
pub const MsgHeader = extern struct {
    request: u32,
    flags: u32,
    size: u32,
};

pub const REPLY_FLAG: u32 = 4;
pub const VERSION_FLAG: u32 = 1;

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
pub fn recvMessage(sock: i32, buf: []u8, fds: []i32) !struct { n: usize, nfds: usize } {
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
        switch (std.posix.errno(n)) {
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
pub fn readExact(sock: i32, buf: []u8) !void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = linux.read(sock, buf[off..].ptr, buf.len - off);
        switch (std.posix.errno(n)) {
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
pub fn sendMessage(sock: i32, buf: []const u8) !void {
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
        switch (std.posix.errno(n)) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.SendFailed,
        }
    }
}

/// sendU64Reply sends a reply header plus an 8-byte value (VhostUserU64).
pub fn sendU64Reply(sock: i32, request: u32, value: u64) !void {
    var msg: [12 + 8]u8 = undefined;
    const hdr = MsgHeader{ .request = request, .flags = VERSION_FLAG | REPLY_FLAG, .size = 8 };
    std.mem.writeInt(u32, msg[0..4], hdr.request, .little);
    std.mem.writeInt(u32, msg[4..8], hdr.flags, .little);
    std.mem.writeInt(u32, msg[8..12], hdr.size, .little);
    std.mem.writeInt(u64, msg[12..20], value, .little);
    try sendMessage(sock, &msg);
}

/// unwrapU64 reads a VhostUserU64 payload.
pub fn unwrapU64(buf: []const u8) !u64 {
    if (buf.len < 8) return error.ShortMessage;
    return std.mem.readInt(u64, buf[0..8], .little);
}

// ---- guest memory ---------------------------------------------------------

/// MemRegion is one mapped guest memory region from SET_MEM_TABLE. `base` is
/// our own mapping of the region, corresponding to guest physical address
/// `gpa`.
pub const MemRegion = struct {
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

/// GuestMem is the guest-memory table: the regions mapped by SET_MEM_TABLE and
/// the address translations the vring walk needs.
pub const GuestMem = struct {
    alloc: std.mem.Allocator,
    regions: std.ArrayListUnmanaged(MemRegion) = .empty,

    pub fn deinit(self: *GuestMem) void {
        for (self.regions.items) |r| {
            std.posix.munmap(@alignCast(r.base[0..r.size]));
        }
        self.regions.deinit(self.alloc);
    }

    pub fn handleMemTable(self: *GuestMem, body: []const u8, fds: []i32) !void {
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
            try self.regions.append(self.alloc, .{ .gpa = gpa, .user_addr = user_addr, .size = size, .base = map.ptr });
        }
    }

    /// regionForGpa translates a guest physical address to a host pointer, or
    /// null when the address falls outside every mapped region.
    pub fn regionForGpa(self: *GuestMem, gpa: u64) ?[*]u8 {
        for (self.regions.items) |r| {
            if (gpa >= r.gpa and gpa < r.gpa + r.size) {
                const off: usize = @intCast(gpa - r.gpa);
                return r.base + off;
            }
        }
        return null;
    }

    /// regionForUser translates a frontend userspace address (the form the
    /// vring base addresses arrive in) to a host pointer.
    pub fn regionForUser(self: *GuestMem, user: u64) ?[*]u8 {
        for (self.regions.items) |r| {
            if (user >= r.user_addr and user < r.user_addr + r.size) {
                const off: usize = @intCast(user - r.user_addr);
                return r.base + off;
            }
        }
        return null;
    }

    pub fn ptrAtUser(self: *GuestMem, user: u64, comptime T: type) ?*T {
        const p = self.regionForUser(user) orelse return null;
        return @ptrCast(@alignCast(p));
    }
};

// ---- split virtqueue ------------------------------------------------------

/// Virtio descriptor flags.
pub const VRING_DESC_F_NEXT: u16 = 1;
pub const VRING_DESC_F_WRITE: u16 = 2;

/// VringDesc is one split-virtqueue descriptor, all little-endian in guest
/// memory.
pub const VringDesc = extern struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,
};

/// Vring is one split virtqueue: its geometry in guest physical addresses, the
/// eventfds the frontend handed us, and our cursor into the available ring.
pub const Vring = struct {
    num: u32 = 0,
    desc_addr: u64 = 0,
    avail_addr: u64 = 0,
    used_addr: u64 = 0,
    kick_fd: i32 = -1,
    call_fd: i32 = -1,
    enabled: bool = false,
    last_avail: u16 = 0,

    pub fn close(self: *Vring) void {
        if (self.kick_fd >= 0) _ = linux.close(self.kick_fd);
        if (self.call_fd >= 0) _ = linux.close(self.call_fd);
    }

    /// popAvail removes the next available descriptor head from the ring and
    /// advances the cursor. Null means the queue is drained or not yet set up.
    pub fn popAvail(self: *Vring, mem: *GuestMem) ?u16 {
        if (!self.enabled or self.num == 0 or self.avail_addr == 0 or self.desc_addr == 0) return null;
        const avail = mem.regionForUser(self.avail_addr) orelse return null;
        const avail_idx = readU16(avail, 2);
        if (self.last_avail == avail_idx) return null;
        const ring_off = 4 + @as(usize, self.last_avail % @as(u16, @intCast(self.num))) * 2;
        const head = readU16(avail, ring_off);
        self.last_avail +%= 1;
        return head;
    }

    pub fn descAt(self: *Vring, mem: *GuestMem, idx: u16) ?*VringDesc {
        return mem.ptrAtUser(self.desc_addr + @as(u64, idx) * @sizeOf(VringDesc), VringDesc);
    }

    /// addUsed returns a descriptor head to the used ring and kicks the queue.
    pub fn addUsed(self: *Vring, mem: *GuestMem, head: u16, len: u32) void {
        const used = mem.regionForUser(self.used_addr) orelse return;
        const used_idx = readU16(used, 2);
        const elem_off = 4 + @as(usize, used_idx % @as(u16, @intCast(self.num))) * 8;
        std.mem.writeInt(u32, used[elem_off..][0..4], head, .little);
        std.mem.writeInt(u32, used[elem_off + 4 ..][0..4], len, .little);
        writeU16(used, 2, used_idx +% 1);
        if (self.call_fd >= 0) {
            var one: u64 = 1;
            _ = linux.write(self.call_fd, std.mem.asBytes(&one).ptr, 8);
        }
    }
};

pub fn readU16(p: [*]u8, off: usize) u16 {
    const ptr: *volatile u16 = @ptrFromInt(@intFromPtr(p) + off);
    return ptr.*;
}

pub fn writeU16(p: [*]u8, off: usize, v: u16) void {
    const ptr: *volatile u16 = @ptrFromInt(@intFromPtr(p) + off);
    ptr.* = v;
}

// ---- small OS helpers -----------------------------------------------------

pub fn makeEventfd() !i32 {
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (std.posix.errno(rc) != .SUCCESS) return error.EventfdFailed;
    return @intCast(rc);
}

/// makeWakeFd is the eventfd a caller signals to stop a `serve` thread and its
/// workers. It is public so the executor owns the stop side.
pub fn makeWakeFd() !i32 {
    return makeEventfd();
}

/// wake writes one to an eventfd, waking anything waiting on it.
pub fn wake(fd: i32) void {
    var one: u64 = 1;
    _ = linux.write(fd, std.mem.asBytes(&one).ptr, 8);
}

/// listenUnix creates a listening AF_UNIX stream socket bound to `path`. The
/// caller passes the returned fd to the backend and closes it when done.
pub fn listenUnix(path: []const u8) !i32 {
    const raw = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (std.posix.errno(raw) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(raw);
    errdefer _ = linux.close(fd);

    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len);
    if (std.posix.errno(linux.bind(fd, @ptrCast(&addr), len)) != .SUCCESS) return error.BindFailed;
    if (std.posix.errno(linux.listen(fd, 4)) != .SUCCESS) return error.ListenFailed;
    return fd;
}

fn acceptFd(listener: i32) !i32 {
    while (true) {
        const rc = linux.accept4(listener, null, null, linux.SOCK.CLOEXEC);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => return error.AcceptFailed,
        }
    }
}

/// waitAccept blocks until the frontend connects or the stop eventfd is
/// signalled, returning the connection fd or null on stop. It polls rather
/// than blocking in accept so a VM that never connects can still be cancelled.
pub fn waitAccept(listener: i32, stop_fd: i32) !?i32 {
    var fds = [_]linux.pollfd{
        .{ .fd = listener, .events = linux.POLL.IN },
        .{ .fd = stop_fd, .events = linux.POLL.IN },
    };
    while (true) {
        const n = linux.poll(&fds, fds.len, -1);
        switch (std.posix.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.PollFailed,
        }
        if (fds[1].revents != 0) return null;
        if (fds[0].revents != 0) return try acceptFd(listener);
    }
}

pub fn checkRc(rc: usize) !i32 {
    if (std.posix.errno(rc) != .SUCCESS) return error.SystemCallFailed;
    return @intCast(rc);
}

pub fn epollAdd(epfd: i32, fd: i32, events: u32) !void {
    var ev = linux.epoll_event{ .events = events, .data = .{ .fd = fd } };
    _ = try checkRc(linux.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, fd, &ev));
}

test {}
