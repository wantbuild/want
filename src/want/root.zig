const std = @import("std");
pub const wantfs = @import("wantfs");
const sys = @import("sys");
const stores = @import("stores");
const myc = @import("mycelium");
const spore = @import("spore");
const zigcelium = @import("zigcelium");
const myccanon = @import("myccanon");
const pathset = @import("pathset.zig");

const buildm = @import("build.zig");

pub const ModuleConfig = buildm.ModuleConfig;
pub const Module = buildm.Module;
pub const Plan = buildm.Plan;
pub const Target = buildm.Target;
pub const MODULE_CONFIG_PATH = buildm.MODULE_CONFIG_PATH;
pub const renderDiags = buildm.renderDiags;
pub const planFromWire = buildm.planFromWire;
pub const PathSet = pathset.PathSet;
pub const Pipeline = @import("pipeline.zig").Pipeline;

const spore_exec = sys.exec.spore;

// StdLib is the want standard library: a JSONSource whose keys are package
// paths relative to the top-level stdlib/ (e.g. "build/build.sp") and whose
// values are the package sources. It is exposed from the want module (not
// spore_stdlib) so `run` can hand it to a spore Builder alongside the
// worktree source and the spore stdlib.
pub const StdLib = spore.JSONSource.init(@import("stdlib").json);

/// View mounts the current working directory and returns the worktree snapshot
/// along with the `_/`-prefixed target path for `path`.
const View = struct {
    snap: sys.Handle,
    target: []u8,

    fn deinit(self: *View, allocator: std.mem.Allocator) void {
        allocator.free(self.target);
        self.snap.deinit();
    }
};

fn view(io: std.Io, bsys: *sys.System, path: []const u8) !View {
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    const wt = try bsys.addDir(dir);
    var snap = try wt.view(io, null);
    errdefer snap.deinit();

    // The worktree root lives under the "_/" namespace so user files can't
    // collide with the standard library's top-level packages. The source's
    // prefix strips "_/" before the unprefixed root is queried.
    const target = try std.fmt.allocPrint(bsys.alloc, "_/{s}", .{path});
    errdefer bsys.alloc.free(target);

    return .{ .snap = snap, .target = target };
}

/// assembleCtx builds the build context namespace `run` hands to a spore
/// program's `main`: the well-known keys (`sys`, `stdin`, `stdout`, `stderr`,
/// `cwd`) mapped to their interned ports. `cwd` is a host_rw port for the
/// current working directory, so scripts can bind-mount it into containers.
/// When `net` is set, a `net/<ifname>` entry is added whose `net` port carries
/// that backend, so scripts can hand networking to a specific container task.
/// The spore side marshals the same shape (`ns.NS` is
/// `List (Product String AnyValue)`).
pub fn assembleCtx(io: std.Io, bsys: *sys.System, wo: stores.WO, net: ?NetSpec) !myccanon.NS {
    // The cwd port binds the current working directory by its absolute host
    // path, so containers can bind-mount it (the shim resolves host_ro/host_rw
    // mounts against the host filesystem before entering the container).
    var cwd_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer cwd_dir.close(io);
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPath(cwd_dir, io, &cwd_buf);
    const known = [_]struct { key: []const u8, port: sys.Resource }{
        .{ .key = "sys", .port = .sys },
        .{ .key = "stdin", .port = .{ .stdin = std.Io.File.stdin() } },
        .{ .key = "stdout", .port = .{ .stdout = std.Io.File.stdout() } },
        .{ .key = "stderr", .port = .{ .stderr = std.Io.File.stderr() } },
        .{ .key = "cwd", .port = .{ .host_rw = cwd_buf[0..cwd_len] } },
        // /dev/null so containers whose payloads spawn children with
        // ignore-stdio (e.g. zig's linker driver) can bind it at /dev/null.
        .{ .key = "devnull", .port = .{ .host_rw = "/dev/null" } },
    };
    var entries: [known.len + 1]myccanon.NSEntry = undefined;
    var n: usize = known.len;
    for (known, 0..) |k, i| {
        const token = try bsys.add_port(k.port);
        // The sys (JobCtx) port is unwrapped by build.sp as
        // `(Port JobReq JobResp)`, so annotate it with that canonical
        // descriptor; the other well-known ports are opaque `Port(Unit, Unit)`.
        const value = if (std.mem.eql(u8, k.key, "sys"))
            try sys.exec.sysPortAnyValue(io, wo, token)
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
            .value = try marshalNetBackend(bsys, io, wo, spec),
        };
        n += 1;
    }
    // The namespace entries marshal as myccanon's canonical NS shape so the
    // value's descriptor matches the spore stdlib's ns.NS exactly.
    return try myccanon.makeNS(io, wo, entries[0..n]);
}

/// wantStdLibSegment renders the embedded want stdlib (StdLib) into a wantfs.Segment
/// in `wo`, so `run` can hand it to the spore runner alongside the worktree
/// source. The spore stdlib is appended automatically by the Builder.
fn wantStdLibSegment(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO) !wantfs.Segment {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, StdLib.data, .{});
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.NotJSONObject,
    };

    var keys = std.ArrayList([]const u8).empty;
    defer keys.deinit(allocator);
    var it = obj.iterator();
    while (it.next()) |kv| {
        if (!std.mem.endsWith(u8, kv.key_ptr.*, ".sp")) continue;
        try keys.append(allocator, kv.key_ptr.*);
    }
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    // The Writer requires paths in strictly increasing byte order, so the
    // sorted key list is written in order.
    var writer = wantfs.Writer.init(allocator, wo);
    defer writer.deinit();
    for (keys.items) |path| {
        try writer.putFile(io, path, 0o100644, obj.get(path).?.string);
    }
    return try writer.flush(io);
}

/// NetBackend is the `want run --net <name>:<backend>` choice.
pub const NetBackend = enum { internet, private, stdout, loopback };

/// NetSpec is a parsed `--net <name>:<backend>` argument.
pub const NetSpec = struct {
    name: []const u8,
    backend: NetBackend,
};

/// marshalNetBackend turns a CLI net choice into the annotated backend value
/// bound at `net/<name>` in the context. `internet` and `stdout` each intern a
/// capability port (`.internet` and `.stdout` respectively); `private` and
/// `loopback` need none.
fn marshalNetBackend(bsys: *sys.System, io: std.Io, wo: stores.WO, spec: NetSpec) !myc.AnyValue {
    const Backend = sys.exec.linux.CSpawnTask.NetBackend;
    const backend: Backend = switch (spec.backend) {
        .internet => .{ .internet = try bsys.add_port(.{ .internet = {} }) },
        .private => .private,
        .loopback => .loopback,
        .stdout => .{ .log = try bsys.add_port(.{ .stdout = std.Io.File.stdout() }) },
    };
    return try sys.exec.task_marshaller.makeAnyValue(Backend, io, wo, backend);
}

/// run compiles and runs the spore program at `path` (in the current working
/// directory), handing its `main` a build context namespace (`assembleCtx`)
/// populated with the sys, stdin, stdout, and stderr ports. When `net` is set,
/// a `net/<ifname>` entry carries that backend so scripts can attach it to a
/// specific container. Imports resolve against the worktree (under `_/`), the
/// embedded want stdlib, and the spore stdlib. It mirrors `view`/`run` in
/// src/cmd/spore.zig.
pub fn run(io: std.Io, bsys: *sys.System, path: []const u8, net: ?NetSpec) !void {
    const allocator = bsys.alloc;
    var v = try view(io, bsys, path);
    defer v.deinit(allocator);

    const ro = v.snap.ro;
    const wo = v.snap.wo();

    const stdlib_seg = try wantStdLibSegment(allocator, io, wo);
    const task = spore_exec.RunTask{
        .srcs = &.{
            .{ .prefix = "_/", .root = v.snap.segment() },
            .{ .prefix = "", .root = stdlib_seg },
        },
        .path = v.target,
        .ns = try assembleCtx(io, bsys, wo, net),
    };
    const spawned = try spore_exec.spawnRun(io, bsys, ro, wo, task);
    const job = spawned[1];
    const result = try job.await();

    // Printing the returned value is a CLI concern; the ops never write to the
    // shared stdout. The value's blobs live in the system store.
    const store = bsys.fsstore.rw().ro();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;
    switch (result) {
        .ok => |value| try myc.print.AnyValue(w, io, allocator, store, value),
        .err => |value| {
            try w.writeAll("error: ");
            try myc.print.AnyValue(w, io, allocator, store, value);
        },
    }
    try w.writeAll("\n");
    try stdout_writer.flush();
}

/// spawnBuild is the `want build` entrypoint. It snapshots the current working
/// directory into a wantfs tree and loads the module: the root WANT file is
/// parsed into a ModuleConfig through spore's Builder.evalScript, and the tree
/// is filtered down to the .want/.wants planning files. The plan/make phases
/// are not implemented yet, so the parsed config is logged for now.
pub fn spawnBuild(jsys: *sys.System) !void {
    const io = jsys.io;
    const alloc = jsys.alloc;

    var v = try view(io, jsys, "");
    defer v.deinit(alloc);

    // The snapshot's blobs live in its own store, so reads and writes (the
    // parsed config and the filtered planning tree) go through that store's
    // RW handle.
    const rw = v.snap.rw();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();

    var mod = buildm.Module.load(io, alloc, rw, v.snap.segment(), &diags) catch |err| {
        if (err != error.NotAModule and err != error.InvalidModuleConfig) return err;
        switch (err) {
            error.NotAModule => std.log.err("not a module: no WANT file at the root of the current directory", .{}),
            error.InvalidModuleConfig => std.log.err("not a module: the WANT file is not a valid module config", .{}),
            else => unreachable,
        }
        if (diags.count() > 0) {
            // Re-read the WANT source so the diagnostics carry line/column
            // positions. If the re-read fails, fall back to the bare
            // diagnostics render (byte offsets only).
            const rendered = if (wantfs.readFileAlloc(io, alloc, rw.ro(), v.snap.segment(), buildm.MODULE_CONFIG_PATH)) |src| blk: {
                defer alloc.free(src);
                break :blk try buildm.renderDiags(alloc, src, &diags);
            } else |_| try diags.render(alloc);
            defer alloc.free(rendered);
            std.log.err("{s}", .{rendered});
        }
        return err;
    };
    defer mod.modcfg.deinit(alloc);

    std.log.info("parsed module config: {d} ignore prefixes", .{mod.modcfg.ignore.len});
    for (mod.modcfg.ignore) |prefix| {
        std.log.info("ignore: {s}", .{prefix});
    }

    // Spawn the plan op as a Job, then await its completion. The op's own
    // success log appears between the two lines (it runs inside the Job).
    const spawned = try spawnPlan(jsys, v.snap.ro, v.snap.wo(), mod.cfgfs);
    std.log.info("spawned want.plan job {s}", .{spawned[0].toString()});

    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |val| val,
        .err => return error.PlanFailed,
    };
    // Unwrap the wire Plan; its blobs live in the job's (system) store, so
    // unwrap against that. The wire Plan's dst string specs are then
    // converted into the rich PathSet form.
    var wire = try sys.exec.task_marshaller.unwrapAnyValue(
        sys.exec.want_exec.Plan,
        io,
        alloc,
        jsys.fsstore.rw().ro(),
        got,
    );
    defer wire.deinit(alloc);
    var planned = try buildm.planFromWire(alloc, wire);
    defer planned.deinit(alloc);
    std.log.info("want.plan job done: plan has {d} target(s)", .{planned.targets.len});
}

/// spawnPlan marshals a want.plan task over `cfgfs` and schedules it on the
/// system, returning the job's fully-qualified id and handle. The task blobs
/// are posted to the snapshot store (`wo`), the store `cfgfs` already lives
/// in; System.spawn syncs them into the job's own store.
fn spawnPlan(jsys: *sys.System, ro: stores.RO, wo: stores.WO, cfgfs: wantfs.Segment) !struct { sys.FQJobID, *sys.Job } {
    const io = jsys.io;
    const task = sys.exec.want_exec.PlanTask{ .cfgfs = cfgfs };
    const op_name = try zigcelium.marshal([]const u8, io, wo, sys.exec.want_exec.OP_PLAN);
    const input = try sys.exec.task_marshaller.makeAnyValue(sys.exec.want_exec.PlanTask, io, wo, task);
    return jsys.spawn(ro, .{ .op_name = op_name, .input = input });
}
