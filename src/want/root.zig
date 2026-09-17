const std = @import("std");
pub const wantfs = @import("wantfs");
const sys = @import("sys");
const stores = @import("stores");
const myc = @import("mycelium");
const spore = @import("spore");
const zigcelium = @import("zigcelium");
const want_init = @embedFile("embedded/want-init.wasm");

const wasm = sys.exec.wasm;
const spore_exec = sys.exec.spore;
const mvm = sys.exec.mvm;

// StdLib is the want standard library: a JSONSource whose keys are package
// paths relative to the top-level stdlib/ (e.g. "build/build.sp") and whose
// values are the package sources. It is exposed from the want module (not
// spore_stdlib) so `run` can hand it to a spore Builder alongside the
// worktree source and the spore stdlib.
pub const StdLib = spore.JSONSource.init(@import("stdlib").json);

pub const ModuleConfig = struct {
    deps: struct { prefix: []const u8, root: wantfs.Root },
};

/// Module is a thing to build all at once.
pub const Module = struct {
    /// src is the input to a build.
    src: wantfs.Root,
    cfg: ModuleConfig,
};

/// Target is a thing to be computed when building a Module
pub const Target = struct {
    dst: wantfs.PathSet,
    from: union(enum(u2)) {
        want: myc.Proc(spore.NS, myc.AnyValue),
        wants: myc.Proc(spore.NS, myc.Unit),
    },
};

/// Plan is the set of things that need to be built in order to completely
/// build a Module
pub const Plan = struct {
    derived: []const Target,

    /// query finds the first index of a Target that intersects with q.
    /// query can be called repeatedly, incrementing start_at = idx + 1
    /// start_at should be 0 initially to scan the whole list.
    pub fn query(p: Plan, q: wantfs.PathSet, start_at: u32) ?u32 {
        if (start_at >= p.derived.len) return null;
        for (p.derived, 0..) |target, idx| {
            if (target.dst.intersects(q)) return idx;
        }
        return null;
    }
};

pub const Output = struct {
    input: Module,
    plan: Plan,
    target_outputs: []const wantfs.Root,
};

/// build spawns the want-init wasm binary (built from src/want/init.zig)
/// through the host wasm executor, the same path production takes. It mirrors
/// the "want-init runs on the wasm executor" test in src/want/test.zig.
pub fn build(bsys: *sys.System) !void {
    const io = bsys.io;
    const wasm_bytes = want_init;

    const rw = bsys.fsstore.rw();
    const wo = rw.wo();

    var writer = wantfs.Writer.init(bsys.alloc, wo);
    defer writer.deinit();
    const root = try writer.flush(io);
    const root_val = try sys.exec.task_marshaller.makeAnyValue(wantfs.Root, io, wo, root);

    const op_name = try zigcelium.marshal([]const u8, io, wo, "wasm.run");
    const exec_task = wasm.Task{
        .wasm_binary = wasm_bytes,
        .input = root_val,
    };
    const input = try exec_task.toAnyValue(io, wo);

    const task = sys.Task{
        .op_name = op_name,
        .input = input,
    };

    const spawned = try bsys.spawn(rw.ro(), task);
    const job = spawned[1];
    _ = try job.await();
}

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
/// The spore side marshals the same shape (`ns.NS` is
/// `List (Product String AnyValue)`).
pub fn assembleCtx(io: std.Io, bsys: *sys.System, wo: stores.WO) !mvm.NS {
    // The cwd port binds the current working directory by its absolute host
    // path, so containers can bind-mount it (the shim resolves host_ro/host_rw
    // mounts against the host filesystem before entering the container).
    var cwd_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer cwd_dir.close(io);
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.realPath(cwd_dir, io, &cwd_buf);
    const known = [_]struct { key: []const u8, port: sys.Post }{
        .{ .key = "sys", .port = .sys },
        .{ .key = "stdin", .port = .{ .stdin = std.Io.File.stdin() } },
        .{ .key = "stdout", .port = .{ .stdout = std.Io.File.stdout() } },
        .{ .key = "stderr", .port = .{ .stderr = std.Io.File.stderr() } },
        .{ .key = "cwd", .port = .{ .host_rw = cwd_buf[0..cwd_len] } },
        // /dev/null so containers whose payloads spawn children with
        // ignore-stdio (e.g. zig's linker driver) can bind it at /dev/null.
        .{ .key = "devnull", .port = .{ .host_rw = "/dev/null" } },
    };
    var entries: [known.len]mvm.NSEntry = undefined;
    for (known, 0..) |k, i| {
        const myc_port = try bsys.add_port(k.port);
        // AnyValue.init (not makeAnyValue) so the Port descriptor closure is
        // posted to `wo`, letting the run op resolve it after syncing stores.
        entries[i] = .{
            .key = try myc.String.init(io, wo, k.key),
            .value = try myc.AnyValue.init(myc.Port(void, void), io, wo, myc_port),
        };
    }
    return try zigcelium.marshal([]mvm.NSEntry, io, wo, entries[0..]);
}

/// wantStdLibRoot renders the embedded want stdlib (StdLib) into a wantfs.Root
/// in `wo`, so `run` can hand it to the spore runner alongside the worktree
/// source. The spore stdlib is appended automatically by the Builder.
fn wantStdLibRoot(allocator: std.mem.Allocator, io: std.Io, wo: stores.WO) !wantfs.Root {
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

/// run compiles and runs the spore program at `path` (in the current working
/// directory), handing its `main` a build context namespace (`assembleCtx`)
/// populated with the sys, stdin, stdout, and stderr ports. Imports resolve
/// against the worktree (under `_/`), the embedded want stdlib, and the spore
/// stdlib. It mirrors `view`/`run` in src/cmd/spore.zig.
pub fn run(io: std.Io, bsys: *sys.System, path: []const u8) !void {
    const allocator = bsys.alloc;
    var v = try view(io, bsys, path);
    defer v.deinit(allocator);

    const ro = v.snap.ro;
    const wo = v.snap.wo();

    const stdlib_root = try wantStdLibRoot(allocator, io, wo);
    const task = spore_exec.Task{
        .srcs = &.{
            .{ .prefix = "_/", .root = v.snap.root() },
            .{ .prefix = "", .root = stdlib_root },
        },
        .path = v.target,
        .ns = try assembleCtx(io, bsys, wo),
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
