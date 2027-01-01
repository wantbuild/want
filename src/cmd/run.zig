const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");
const stores = @import("stores");
const spore = @import("spore");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");
const want = @import("want");
const zigcelium = @import("zigcelium");
const publish = @import("publish");

const spore_exec = exec.spore;

/// Source is a snapshot of a workspace tree to run a program against: the
/// store its blobs live in and the tree itself. The caller (Workspace, or
/// gitSource) owns the worktree behind it and must keep it alive for the
/// duration.
pub const Source = struct {
    ro: stores.RO,
    segment: wantfs.Segment,
};

/// Stdio is the host stdio behind the run context's stdin/stdout/stderr ports.
/// The ports carry borrowed interface pointers, so the caller owns the
/// File.Reader/File.Writer values and must keep them alive and unmoved for as
/// long as the context's ports are used (the run).
pub const Stdio = struct {
    stdin: *std.Io.Reader,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
};

/// assembleCtx builds the context namespace `run` hands to a spore program's
/// `main`: the well-known keys (`sys`, `stdin`, `stdout`, `stderr`, `cwd`)
/// mapped to their interned ports. `stdio` supplies the host streams the
/// stdio ports resolve to; the caller keeps them alive for the run. `cwd` is an
/// fs port for the current working directory, so scripts can bind-mount it into
/// containers. When `net` is set, a `net/<ifname>` entry is added whose `net`
/// port carries that backend, so scripts can hand networking to a specific
/// container task. The spore side marshals the same shape (`ns.NS` is
/// `List (Product String AnyValue)`).
pub fn assembleCtx(io: std.Io, bsys: *sys.System, wo: stores.WO, net: ?NetSpec, stdio: Stdio) !myccanon.NS {
    // The cwd port holds the current working directory open, so containers can
    // bind-mount it. add_port dups the handle, so closing the local dir here
    // leaves the port's copy valid.
    var cwd_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer cwd_dir.close(io);
    var devnull = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{});
    defer devnull.close(io);
    const known = [_]struct { key: []const u8, port: sys.Capability }{
        .{ .key = "sys", .port = .sys },
        .{ .key = "stdin", .port = .{ .bytes_in = stdio.stdin } },
        .{ .key = "stdout", .port = .{ .bytes_out = stdio.stdout } },
        .{ .key = "stderr", .port = .{ .bytes_out = stdio.stderr } },
        .{ .key = "cwd", .port = .{ .fs = sys.Capability.FS.init(cwd_dir, true) } },
        // /dev/null so containers whose payloads spawn children with
        // ignore-stdio (e.g. zig's linker driver) can bind it at /dev/null.
        .{ .key = "devnull", .port = .{ .fs = sys.Capability.FS.init(devnull, true) } },
    };
    var entries: [known.len + 1]myccanon.NSEntry = undefined;
    var n: usize = known.len;
    for (known, 0..) |k, i| {
        const token = try bsys.add_port(k.port);
        // The sys (JobCtx) port is unwrapped by build.sp as
        // `(Port JobReq JobResp)`, so annotate it with that canonical
        // descriptor; the other well-known ports are opaque `Port(Unit, Unit)`.
        const value = if (std.mem.eql(u8, k.key, "sys"))
            try exec.sysPortAnyValue(io, wo, token)
        else
            try myc.AnyValue.init(myc.Port(void, void), io, wo, token);
        entries[i] = .{
            .key = try myc.String.init(io, wo, k.key),
            .value = value,
        };
    }
    if (net) |spec| {
        var key_buf: [8 + std.os.linux.IFNAMESIZE]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "net/{s}", .{spec.name});
        entries[n] = .{
            .key = try myc.String.init(io, wo, key),
            .value = try marshalNetBackend(bsys, io, wo, spec, stdio),
        };
        n += 1;
    }
    // The namespace entries marshal as myccanon's canonical NS shape so the
    // value's descriptor matches the spore stdlib's ns.NS exactly.
    return try myccanon.makeNS(io, wo, entries[0..n]);
}

/// NetBackend is the `want host-run --net <name>:<backend>` choice.
pub const NetBackend = enum { internet, private, stdout, loopback };

/// NetSpec is a parsed `--net <name>:<backend>` argument.
pub const NetSpec = struct {
    name: []const u8,
    backend: NetBackend,
};

/// marshalNetBackend turns a CLI net choice into the annotated backend value
/// bound at `net/<name>` in the context. `internet` and `stdout` each intern a
/// capability port (`.internet` and `.bytes_out` respectively; the log backend
/// writes through the context's stdout stream); `private` and `loopback` need
/// none.
fn marshalNetBackend(bsys: *sys.System, io: std.Io, wo: stores.WO, spec: NetSpec, stdio: Stdio) !myc.AnyValue {
    const Backend = exec.vm.NetBackend;
    const backend: Backend = switch (spec.backend) {
        .internet => .{ .internet = try bsys.add_port(.{ .internet = {} }) },
        .private => .private,
        .loopback => .loopback,
        .stdout => .{ .log = try bsys.add_port(.{ .bytes_out = stdio.stdout }) },
    };
    return try exec.task_marshaller.makeAnyValue(Backend, io, wo, backend);
}

/// run compiles and runs the spore program at `path` (in the current working
/// directory), handing its `main` a context namespace (`assembleCtx`)
/// populated with the sys, stdin, stdout, and stderr ports. When `net` is set,
/// a `net/<ifname>` entry carries that backend so scripts can attach it to a
/// specific container. Imports resolve against the worktree (unnamed, so
/// module-relative paths work unqualified), the embedded want stdlib
/// (`want:`), and the spore stdlib (`core:`). `source` is a snapshot of the
/// caller's workspace.
pub fn run(io: std.Io, bsys: *sys.System, source: Source, path: []const u8, net: ?NetSpec) !void {
    const allocator = bsys.alloc;

    const ro = source.ro;
    const wo = bsys.store.rw().wo();

    // The context's stdio ports borrow these interfaces, so they must stay
    // alive (and unmoved) for the whole run. Reads and writes go through them,
    // keeping the port semantics independent of the host fd numbers.
    var ctx_stdin_buf: [4096]u8 = undefined;
    var ctx_stdin = std.Io.File.Reader.init(.stdin(), io, &ctx_stdin_buf);
    var ctx_stdout_buf: [4096]u8 = undefined;
    var ctx_stdout = std.Io.File.Writer.init(.stdout(), io, &ctx_stdout_buf);
    var ctx_stderr_buf: [4096]u8 = undefined;
    var ctx_stderr = std.Io.File.Writer.init(.stderr(), io, &ctx_stderr_buf);
    const stdio = Stdio{
        .stdin = &ctx_stdin.interface,
        .stdout = &ctx_stdout.interface,
        .stderr = &ctx_stderr.interface,
    };

    const stdlib_seg = try want.STDLIB_WANTFS(allocator, io, wo);
    const task = spore_exec.RunTask{
        .srcs = &.{
            .{ .prefix = "", .root = source.segment },
            .{ .prefix = "want:", .root = stdlib_seg },
        },
        .path = path,
        .ns = try assembleCtx(io, bsys, wo, net, stdio),
    };
    const spawned = try spore_exec.spawnRun(io, bsys, ro, wo, task);
    const job = spawned[1];
    const result = try job.await();

    // The program's writes went through the buffered context writers; flush
    // them so they land before the result line below.
    ctx_stdout.interface.flush() catch {};
    ctx_stderr.interface.flush() catch {};

    // Printing the returned value is a CLI concern; the ops never write to the
    // shared stdout. The value's blobs live in the system store.
    const store = bsys.store.rw().ro();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;
    switch (result) {
        .ok => |ok| try myc.print.AnyValue(w, io, allocator, store, ok.value),
        .err => |value| {
            try w.writeAll("error: ");
            if (!try spore.renderTaskFailure(io, allocator, store, value, w, .{})) {
                try w.writeAll("job failed");
            }
        },
    }
    try w.writeAll("\n");
    try stdout_writer.flush();
}

/// RunCtx is the state a `want run` native job carries: the volume to pull and
/// the host streams behind the procedure's stdin/stdout/stderr.
const RunCtx = struct {
    url: []const u8,
    stdio: Stdio,
};

/// nativeRun is the body of `want run`'s root job: it pulls the procedure,
/// builds the three-entry context namespace, and applies the procedure to it
/// through an mvm.apply child, forwarding that child's result.
fn nativeRun(userdata: *anyopaque, jc: *sys.Ctx) anyerror!sys.Result {
    const rc: *RunCtx = @ptrCast(@alignCast(userdata));
    const io = jc.io;
    const bsys = jc.system();
    const wo = jc.store.wo();

    const proc = try publish.pull(io, jc.allocator, wo, rc.url);

    // The volume contract is an AnyValue cell. `want run` expects that cell to
    // unwrap to a Proc[ns.NS, Unit]; reject anything else before running it.
    const ProcT = myc.Proc(myccanon.NS, myc.Unit);
    _ = proc.unwrap(ProcT, io, jc.store.ro()) catch |err| switch (err) {
        error.AnyValueUnwrapFail => return error.ExpectedProcType,
        else => return err,
    };

    const stdin_token = try bsys.add_port(.{ .bytes_in = rc.stdio.stdin });
    defer bsys.drop_port(stdin_token);
    const stdout_token = try bsys.add_port(.{ .bytes_out = rc.stdio.stdout });
    defer bsys.drop_port(stdout_token);
    const stderr_token = try bsys.add_port(.{ .bytes_out = rc.stdio.stderr });
    defer bsys.drop_port(stderr_token);

    // stdout/stderr are Port(String, Unit), so the procedure writes bytes
    // directly to the host streams. stdin is an inert Port(Unit, Unit) until
    // the VM's bytes_in capability is wired.
    const entries = [_]myccanon.NSEntry{
        .{
            .key = try myc.String.init(io, wo, "stdin"),
            .value = try portAnyValue(io, wo, myc.Unit, myc.Unit, stdin_token),
        },
        .{
            .key = try myc.String.init(io, wo, "stdout"),
            .value = try portAnyValue(io, wo, myc.String, myc.Unit, stdout_token),
        },
        .{
            .key = try myc.String.init(io, wo, "stderr"),
            .value = try portAnyValue(io, wo, myc.String, myc.Unit, stderr_token),
        },
    };
    const ns = try myccanon.makeNS(io, wo, entries[0..]);
    const input = try bsys.makeAnyValue(myccanon.NS, io, ns);

    const apply = exec.mvm.ApplyTask{ .main = proc, .input = input };
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(exec.mvm.OP_APPLY),
        .input = try exec.task_marshaller.makeAnyValue(exec.mvm.ApplyTask, io, wo, apply),
    };
    const id = try jc.spawn(task, jc.budget);
    try jc.start(id);
    const fut = try jc.future(id);
    return fut.await(io);
}

/// portAnyValue wraps a port token under an arbitrary `Port(Motor, Sensor)`
/// descriptor. The token from System.add_port is typed `Port(void, void)`; the
/// AnyValue's descriptor is what a spore program unwraps, so it must name the
/// motor/sensor types the port is used with (String/Unit for a stream).
fn portAnyValue(io: std.Io, wo: stores.WO, comptime Motor: type, comptime Sensor: type, token: sys.System.MycPort) !myc.AnyValue {
    const at = try zigcelium.deriveAnyType(myc.Port(Motor, Sensor), io, wo);
    const bytes = std.mem.asBytes(&token);
    const cid = try wo.post(io, at.ref.cid, bytes[0 .. myc.PORT_BITS / 8]);
    return .{ .ref = .{ .cid = cid }, ._type = at };
}

/// runUrl pulls and runs the procedure volume at `url` with `stdio` as its
/// stdin/stdout/stderr. The work runs as a native root job (System.runNative),
/// so the procedure's mvm.apply is an ordinary child job.
pub fn runUrl(bsys: *sys.System, url: []const u8, stdio: Stdio) !sys.Result {
    var rc = RunCtx{ .url = url, .stdio = stdio };
    const spawned = try bsys.runNative(.{ .userdata = &rc, .run = nativeRun });
    return spawned[1].await();
}

/// reportResult writes a failed run's Failure to `w`; a successful run has
/// nothing to print (the procedure's output already went through its stdout
/// port).
pub fn reportResult(io: std.Io, a: std.mem.Allocator, store: stores.RO, w: *std.Io.Writer, result: sys.Result) !void {
    switch (result) {
        .ok => {},
        .err => |value| {
            try w.writeAll("error: ");
            if (!try spore.renderTaskFailure(io, a, store, value, w, .{})) try w.writeAll("job failed");
            try w.writeAll("\n");
        },
    }
}

test "want run pulls a proc volume over HTTP and executes it" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // Compile a Proc[ns.NS, Unit] that writes through its stdout port into a
    // separate store, so the run has to pull its blobs over HTTP.
    var server = stores.Mem.init(alloc);
    defer server.deinit();

    const src =
        \\ns = (#import "core:ns")
        \\\(ctx: ns.NS) Unit {
        \\    out = (#unwrap (#Port String Unit) ((ns.get ctx "stdout") 1))
        \\    (#interact out "hello from want run")
        \\}
    ;
    var session = try spore.Session.init(alloc, &.{}, .{ .store = server.rw() });
    defer session.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();
    const ProcT = myc.Proc(myccanon.NS, myc.Unit);
    const pkg = try session.buildScript(ProcT, &diags, io, alloc, src);
    const proc = try spore.packageMain(ProcT, &diags, io, alloc, alloc, server.ro(), server.wo(), pkg);
    const av = try zigcelium.makeAnyValue(ProcT, io, server.wo(), proc);
    var cell_root = av;
    const cell: []const u8 = myc.asBytes(myc.AnyValue, &cell_root);

    const volume = publish.HTTPVolumeServer.init(server.ro(), cell);
    var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var fut = try io.concurrent(publish.HTTPVolumeServer.serveListener, .{ volume, io, alloc, &listener });
    defer _ = fut.cancel(io) catch {};

    // Capture the procedure's stdout; keep stderr off the test runner's.
    var out_file = try tmp.dir.createFile(io, "run-out.txt", .{});
    defer out_file.close(io);
    var out_buf: [4096]u8 = undefined;
    var out_writer = std.Io.File.Writer.init(out_file, io, &out_buf);
    var err_file = try tmp.dir.createFile(io, "run-err.txt", .{});
    defer err_file.close(io);
    var err_buf: [1024]u8 = undefined;
    var err_writer = std.Io.File.Writer.init(err_file, io, &err_buf);
    var stdin = std.Io.Reader.fixed("");
    const stdio = Stdio{
        .stdin = &stdin,
        .stdout = &out_writer.interface,
        .stderr = &err_writer.interface,
    };

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    const result = try runUrl(&system, url, stdio);
    switch (result) {
        .ok => {},
        .err => |value| {
            try reportResult(io, alloc, system.store.rw().ro(), &err_writer.interface, .{ .err = value });
            try err_writer.interface.flush();
            return error.RunFailed;
        },
    }
    try out_writer.interface.flush();

    var read_buf: [128]u8 = undefined;
    const got = try tmp.dir.readFile(io, "run-out.txt", &read_buf);
    try std.testing.expectEqualStrings("hello from want run", got);
}
