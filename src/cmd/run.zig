const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");
const stores = @import("stores");
const spore = @import("spore");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");
const want = @import("want");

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
            if (!try spore.renderTaskFailure(io, allocator, store, value, w, .{})) {
                try w.writeAll("error: ");
                try myc.print.AnyValue(w, io, allocator, store, value);
            }
        },
    }
    try w.writeAll("\n");
    try stdout_writer.flush();
}
