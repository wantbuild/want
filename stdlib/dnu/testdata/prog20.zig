//! prog20 is two dnu environments that speak virtio-fs to each other over a
//! shared region, with QEMU none the wiser. Role 0 is the device: it runs the
//! `Server` over an in-memory `Service` and answers FUSE requests. Role 1 is
//! the driver: it runs the `Client`, performs a small set of FUSE operations,
//! and checks the replies.
//!
//! The ring and the request/response buffers live in the shared region, so the
//! descriptor addresses are the same in both environments. There is no MMIO
//! transport: the driver parks on the used ring header with `std.Io` futexes
//! and the device polls the available ring, yielding a timeslice each pass so
//! the driver and the first process run on the same hart. `tryServeOne` wakes
//! the driver's used word after each completion.

const std = @import("std");
const user = @import("dnu/user");
const svc = @import("dnu/svc");
const virtio = user.dev.virtio;

pub const std_options: std.Options = .{ .page_size_min = 4096, .page_size_max = 4096 };

/// shared_base is where the test maps the shared region in every environment.
const shared_base: usize = 0x3_0000_0000;
/// num is the request ring's size, in descriptors.
const num: u16 = 32;

/// Header offsets in the shared region.
const off_client_done = 0;
const off_ring = 64;
const ring_bytes = std.mem.alignForward(usize, virtio.Queue.size(num), 16);
const off_req = off_ring + ring_bytes;
const req_bytes = 4096;
const off_resp = off_req + req_bytes;
const resp_bytes = 4096;

/// heap backs the device's in-memory filesystem.
var heap: [64 * 1024]u8 align(16) = undefined;

fn main(init: user.Init) !void {
    if (init.regs[10] == 0) return device(init);
    return driver(init);
}

/// device is the virtio-fs backend: it serves the in-memory filesystem until
/// the driver says it is done.
fn device(init: user.Init) !void {
    const ring = (@as([*]u8, @ptrFromInt(shared_base + off_ring)))[0..virtio.Queue.size(num)];
    const done: *u32 = @ptrFromInt(shared_base + off_client_done);

    var fba = std.heap.FixedBufferAllocator.init(&heap);
    var mem = try svc.virtiofs.Memory.init(fba.allocator());
    var server = try svc.virtiofs.Server.init(mem.service(), ring, num);

    // The device polls the ring, yielding a timeslice each pass so the driver
    // and the first process run on the same hart. A driver parked on the used
    // word is woken by `tryServeOne`; the device never parks on the available
    // word, so the two ends cannot sleep through each other's wake.
    var served: u32 = 0;
    while (@atomicLoad(u32, done, .acquire) == 0) {
        while (server.tryServeOne(init.io)) served += 1;
        const cur = @atomicLoad(u32, done, .acquire);
        _ = user.awaitUnit(user.Watch32.init(@constCast(done), cur ^ 1).any());
    }

    if (init.stderr) |stderr| {
        var w = stderr;
        try w.print("virtiofs device: {d} requests\nvirtiofs dev done\n", .{served});
        try w.flush();
    }
    user.exit(0);
}

/// driver is the virtio-fs front end: it runs FUSE operations over the ring
/// and checks the filesystem's replies.
fn driver(init: user.Init) !void {
    const ring = (@as([*]u8, @ptrFromInt(shared_base + off_ring)))[0..virtio.Queue.size(num)];
    const req = (@as([*]u8, @ptrFromInt(shared_base + off_req)))[0..req_bytes];
    const resp = (@as([*]u8, @ptrFromInt(shared_base + off_resp)))[0..resp_bytes];

    const queue = try virtio.Queue.init(ring, num);
    var client = svc.virtiofs.Client.init(queue, req, resp, shared_base + off_req, shared_base + off_resp);
    try client.start(init.io);

    const root = svc.virtiofs.root_nodeid;
    _ = try client.getattr(init.io, root);
    const d = try client.mkdir(init.io, root, "d", 0o755);
    const co = try client.create(init.io, d.nodeid, "f", 1, 0o644);
    if (try client.write(init.io, co.entry.nodeid, co.open.fh, 0, "hello") != 5) user.exit(0x10);
    const got = try client.read(init.io, co.entry.nodeid, co.open.fh, 0, 5);
    if (!std.mem.eql(u8, got, "hello")) user.exit(0x11);
    _ = try client.statfs(init.io, root);
    try client.release(init.io, co.entry.nodeid, co.open.fh);

    // Tell the device there is nothing more, then wake the available ring so
    // a device that did park returns.
    const done: *u32 = @ptrFromInt(shared_base + off_client_done);
    @atomicStore(u32, done, 1, .release);
    init.io.futexWake(u32, client.queue.availWord(), std.math.maxInt(u32));

    if (init.stderr) |stderr| {
        var w = stderr;
        try w.print("virtiofs driver: ok\n", .{});
        try w.flush();
    }
    user.exit(0);
}

comptime {
    user.entrypoint(&main);
}
