//! zio runtime smoke tests: the integration surface `want` depends on.
//!
//! These exercise the dependency itself, not want: task scheduling and
//! synchronization, the blocking path plain OS threads take, child processes
//! and TCP through the runtime's networking. All connections are loopback and
//! no test performs a name lookup, so the suite is hermetic: it never touches
//! /etc/hosts, resolv.conf, or any DNS server.
//!
//! Every test runs under runBounded: the body runs on its own OS thread (the
//! thread that calls Runtime.init, so it is the runtime's main executor just
//! as in production) and the test fails with error.TestTimeout when the body
//! has not finished within a minute. A wedged runtime therefore fails the
//! suite instead of hanging `zig build test` forever.
//!
//! The process-wide io lives in src/cmd/main.zig; this root declares zio's
//! compile-time options because zio reads them from `@import("root")`.

const std = @import("std");
const zio = @import("zio");

const Io = std.Io;

/// zio_options is zio's compile-time configuration, read from the root module.
pub const zio_options: zio.Options = .{ .scheduling = .work_stealing };

/// timeout_s is how long each bounded test body gets before the test fails.
const timeout_s = 60;

/// rt_options are the runtime options every smoke test uses: the tests
/// resolve no names at all, and the platform resolver keeps zio's built-in
/// resolver (which reads /etc/hosts and /etc/resolv.conf on first use) out of
/// the test path.
const rt_options: zio.RuntimeOptions = .{ .dns = .{ .custom_resolver = false } };


/// runBounded runs one test body on its own OS thread and fails the test with
/// error.TestTimeout when it has not finished within `timeout_s`.
///
/// The body thread calls Runtime.init itself, so it becomes the runtime's main
/// executor exactly as in production; the test thread only polls a flag and
/// never waits on the runtime. A deadlocked body (a lost wake, a blocking path
/// that never returns) thus fails the step instead of hanging it for hours;
/// the wedged thread dies when the test runner exits the process.
fn runBounded(comptime f: anytype, args: anytype, name: []const u8) !void {
    const Ctx = struct {
        args: @TypeOf(args),
        err: ?anyerror = null,
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            if (@call(.auto, f, self.args)) |_| {} else |err| self.err = err;
            self.done.store(true, .release);
        }
    };
    var ctx: Ctx = .{ .args = args };
    const thread = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
    // The test thread has no runtime of its own, so it clocks and sleeps on
    // the std global single-threaded io (the same static singleton zio's own
    // fallback paths use).
    const clock_io = std.Io.Threaded.global_single_threaded.io();
    const start_ns = std.Io.Timestamp.toNanoseconds(std.Io.Timestamp.now(clock_io, .awake));
    const timeout_ns: i96 = @as(i96, timeout_s) * 1_000_000_000;
    while (!ctx.done.load(.acquire)) {
        const now_ns = std.Io.Timestamp.toNanoseconds(std.Io.Timestamp.now(clock_io, .awake));
        if (now_ns - start_ns >= timeout_ns) {
            std.debug.print("zio smoke test '{s}' timed out after {d}s\n", .{ name, timeout_s });
            return error.TestTimeout;
        }
        std.Io.sleep(clock_io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    thread.join();
    if (ctx.err) |err| return err;
}

fn addOne(x: u32) u32 {
    return x + 1;
}

fn bump(io: Io, m: *Io.Mutex, n: *u32) void {
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        m.lockUncancelable(io);
        n.* += 1;
        m.unlock(io);
    }
}

test "runtime: tasks, groups, and contended mutexes" {
    try runBounded(tasksBody, .{}, "tasks, groups, and contended mutexes");
}

fn tasksBody() anyerror!void {
    var rt = try zio.Runtime.init(std.testing.allocator, rt_options);
    defer rt.deinit();
    const io = rt.io();

    var n: u32 = 0;
    var m: Io.Mutex = .init;
    const Bump = struct {
        fn run(io2: Io, m2: *Io.Mutex, n2: *u32) void {
            bump(io2, m2, n2);
        }
    };
    var group: Io.Group = .init;
    for (0..4) |_| group.async(io, Bump.run, .{ io, &m, &n });
    try group.await(io);
    try std.testing.expectEqual(@as(u32, 400), n);

    var handle = try rt.spawn(addOne, .{41});
    try std.testing.expectEqual(@as(u32, 42), handle.join());
}

test "runtime: futures and Select inside a task" {
    try runBounded(futuresBody, .{}, "futures and Select inside a task");
}

fn futuresBody() anyerror!void {
    const H = struct {
        fn run(io: Io) !void {
            var fut = io.async(addOne, .{9});
            try std.testing.expectEqual(@as(u32, 10), fut.await(io));

            const Race = union(enum) { first: u32, second: u32 };
            var storage: [2]Race = undefined;
            var sel = std.Io.Select(Race).init(io, &storage);
            sel.async(.first, addOne, .{100});
            sel.async(.second, addOne, .{200});
            const first = try sel.await();
            switch (first) {
                .first, .second => {},
            }
            sel.cancelDiscard();
        }
    };

    var rt = try zio.Runtime.init(std.testing.allocator, rt_options);
    defer rt.deinit();
    var handle = try rt.spawn(H.run, .{rt.io()});
    try handle.join();
}

test "runtime: process.run inside a task" {
    try runBounded(processBody, .{}, "process.run inside a task");
}

fn processBody() anyerror!void {
    const H = struct {
        fn run(io: Io, out: *bool) !void {
            const res = try std.process.run(std.heap.page_allocator, io, .{
                .argv = &.{ "/bin/echo", "zio child" },
            });
            defer std.heap.page_allocator.free(res.stdout);
            defer std.heap.page_allocator.free(res.stderr);
            if (!std.mem.eql(u8, res.stdout, "zio child\n")) return error.BadStdout;
            out.* = true;
        }
    };

    var rt = try zio.Runtime.init(std.testing.allocator, rt_options);
    defer rt.deinit();
    var ok = false;
    var handle = try rt.spawn(H.run, .{ rt.io(), &ok });
    try handle.join();
    try std.testing.expect(ok);
}

test "runtime: http server and tcp client inside tasks" {
    try runBounded(httpBody, .{}, "http server and tcp client inside tasks");
}

fn httpBody() anyerror!void {
    const H = struct {
        fn accept(io: Io, server: *Io.net.Server) void {
            const stream = server.accept(io) catch return;
            defer stream.close(io);
            var rbuf: [1024]u8 = undefined;
            var wbuf: [1024]u8 = undefined;
            var reader = stream.reader(io, &rbuf);
            var writer = stream.writer(io, &wbuf);
            var http: std.http.Server = .init(&reader.interface, &writer.interface);
            var req = http.receiveHead() catch return;
            req.respond("hello from zio\n", .{ .status = .ok, .keep_alive = false }) catch return;
        }

        /// client speaks HTTP/1.0 over a raw IpAddress connection. It must not
        /// go through HostName.connect: that path consults the DNS resolver
        /// (and so /etc/hosts, resolv.conf, and the network), which a hermetic
        /// smoke test must not depend on.
        fn client(io: Io, addr: Io.net.IpAddress, out: *bool) !void {
            var stream = try addr.connect(io, .{ .mode = .stream });
            defer stream.close(io);
            var rbuf: [2048]u8 = undefined;
            var wbuf: [512]u8 = undefined;
            var reader = stream.reader(io, &rbuf);
            var writer = stream.writer(io, &wbuf);
            try writer.interface.writeAll("GET / HTTP/1.0\r\nHost: want\r\n\r\n");
            try writer.interface.flush();

            const resp = try reader.interface.allocRemaining(std.testing.allocator, .limited(4096));
            defer std.testing.allocator.free(resp);
            if (!std.mem.startsWith(u8, resp, "HTTP/1.")) return error.BadStatus;
            if (std.mem.indexOf(u8, resp, "hello from zio") == null) return error.BadBody;
            out.* = true;
        }
    };

    var rt = try zio.Runtime.init(std.testing.allocator, rt_options);
    defer rt.deinit();
    const io = rt.io();

    var server = try (try Io.net.IpAddress.parseLiteral("127.0.0.1:0")).listen(io, .{});
    defer server.deinit(io);
    const addr = server.socket.address;

    var accept_fut = try io.concurrent(H.accept, .{ io, &server });
    defer _ = accept_fut.cancel(io);

    var ok = false;
    var handle = try rt.spawn(H.client, .{ io, addr, &ok });
    try handle.join();
    try std.testing.expect(ok);
}

test "runtime: plain OS threads get the blocking path" {
    try runBounded(foreignThreadBody, .{}, "plain OS threads get the blocking path");
}

fn foreignThreadBody() anyerror!void {
    const Queue = Io.Queue([64]u8);
    const H = struct {
        fn run(io: Io, dir: Io.Dir, q: *Queue) void {
            worker(io, dir, q) catch |err| {
                std.debug.print("foreign thread failed: {s}\n", .{@errorName(err)});
            };
        }

        fn worker(io: Io, dir: Io.Dir, q: *Queue) !void {
            try dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "from foreign thread" });
            var buf: [64]u8 = undefined;
            const data = try dir.readFile(io, "hello.txt", &buf);
            try std.testing.expectEqualStrings("from foreign thread", data);

            var elem: [64]u8 = @splat(0);
            @memcpy(elem[0..7], "changed");
            _ = q.putUncancelable(io, &.{elem}, 1) catch {};
        }
    };

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var rt = try zio.Runtime.init(std.testing.allocator, rt_options);
    defer rt.deinit();
    const io = rt.io();

    var queue_buf: [4][64]u8 = undefined;
    const q = try std.testing.allocator.create(Queue);
    defer std.testing.allocator.destroy(q);
    q.* = Queue.init(&queue_buf);

    const thread = try std.Thread.spawn(.{}, H.run, .{ io, tmp.dir, q });
    var items: [1][64]u8 = undefined;
    const n = try q.get(io, &items, 1);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("changed", std.mem.sliceTo(&items[0], 0));
    thread.join();
}

test "runtime: blockingIo async/await from a plain OS thread" {
    try runBounded(blockingIoBody, .{}, "blockingIo async/await from a plain OS thread");
}

fn blockingIoBody() anyerror!void {
    const H = struct {
        fn run(io: Io, out: *bool) void {
            worker(io, out) catch |err| {
                std.debug.print("blocking thread failed: {s}\n", .{@errorName(err)});
            };
        }

        fn worker(io: Io, out: *bool) !void {
            var fut = io.async(addOne, .{41});
            if (fut.await(io) != 42) return error.BadResult;
            out.* = true;
        }
    };

    var rt = try zio.Runtime.init(std.testing.allocator, rt_options);
    defer rt.deinit();

    var ok = false;
    const thread = try std.Thread.spawn(.{}, H.run, .{ rt.blockingIo(), &ok });
    thread.join();
    try std.testing.expect(ok);
}
