const std = @import("std");
const builtin = @import("builtin");
const sys = @import("../sys/root.zig");
const myc = @import("mycelium");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const lmdb = @import("lmdb");

pub const linux = @import("linux/linux.zig");
pub const wasm = @import("wasm/wasm.zig");
pub const mvm = @import("mvm/mvm.zig");
pub const download = @import("download/download.zig");
pub const spore = @import("spore/spore.zig");
pub const wantfs = @import("wantfs/wantfs.zig");
pub const Cache = @import("cache.zig").Cache;

/// task_marshaller is the single Marshaller used to marshal and unmarshal
/// every executor's Task input. Its `annotated_types` list makes each task
/// input's top-level struct/union a myccanon Struct/TaggedUnion, so a spore
/// program can address the task's fields by name. The sys.Task envelope
/// itself stays a plain Product.
pub const task_marshaller: zigcelium.Marshaller = .{ .annotated_types = &.{
    linux.CSpawnTask,
    wasm.Task,
    mvm.ApplyTask,
    spore.Task,
    download.FileTask,
    download.TreeTask,
    download.OCIImageTask,
    wantfs.PickTask,
} };

const Linux = linux;
const Wasm = wasm;
const Mvm = mvm;
const Download = download;
const Spore = spore;
const Wantfs = wantfs;

const ExecutorKind = enum { linux, wasm, mvm, download, spore, wantfs };

const sub_executors = .{
    .{ .kind = .linux, .Exec = Linux.Executor },
    .{ .kind = .wasm, .Exec = Wasm.Executor },
    .{ .kind = .mvm, .Exec = Mvm.Executor },
    .{ .kind = .download, .Exec = Download.Executor },
    .{ .kind = .spore, .Exec = Spore.Executor },
    .{ .kind = .wantfs, .Exec = Wantfs.Executor },
};

const OpRoute = struct { cid: stores.CID, kind: ExecutorKind };

const op_route_count = blk: {
    var n: usize = 0;
    for (sub_executors) |e| {
        n += e.Exec.op_names.len;
    }
    break :blk n;
};

fn buildOpRoutes() [op_route_count]OpRoute {
    @setEvalBranchQuota(2_000_000);
    var routes: [op_route_count]OpRoute = undefined;
    var i: usize = 0;
    for (sub_executors) |e| {
        for (e.Exec.op_names) |name| {
            routes[i] = .{ .cid = stores.hash(name), .kind = e.kind };
            i += 1;
        }
    }
    return routes;
}

const op_routes = buildOpRoutes();

// subRuntimeDir creates and opens {parent}/{name}, the private runtime
// directory handed to a single sub-executor.
fn subRuntimeDir(io: std.Io, parent: std.Io.Dir, name: []const u8) !std.Io.Dir {
    try parent.createDirPath(io, name);
    return try parent.openDir(io, name, .{});
}

// Failure is the marshalled form of an application error produced by a Job. It
// is carried in sys.Result.err. Sub-executors may instead return their own
// err AnyValue; this top-level Failure type is used by the combined Executor
// when a sub-executor bubbles a zig error that turns out to be an application
// error rather than a system one.
pub const Failure = struct {
    code: myc.String,
    message: myc.String,
    trace: myc.String,
};

// isSystemError reports whether a bubbled zig error is a *system* error (io,
// async, network, cancellation, memory, or process/OS plumbing) that should
// keep propagating as a real error, as opposed to an application error which
// gets marshalled into a sys.Result.err Failure. Everything not matched here
// is treated as an application error. The list mirrors the std.Io error sets
// (Io.UnexpectedError || Io.Cancelable || posix/fs || net/socket) plus want's
// own system-level plumbing errors.
fn isSystemError(err: anyerror) bool {
    return switch (err) {
        // std.Io cancellation and unstarted work.
        error.Canceled,
        error.NotStarted,
        error.IoCanceled,
        // Memory.
        error.OutOfMemory,
        error.NoMemory,
        error.SystemResources,
        // Filesystem / OS.
        error.FileNotFound,
        error.PathNotFound,
        error.IsDir,
        error.NotDir,
        error.AccessDenied,
        error.PermissionDenied,
        error.BadFileDescriptor,
        error.ResourceBusy,
        error.FileBusy,
        error.DeviceBusy,
        error.InputOutput,
        error.EndOfStream,
        error.UnexpectedEof,
        error.ShortRead,
        error.WriteFailed,
        error.ReadOnlyFileSystem,
        error.NoSpaceLeft,
        error.PathTooLong,
        error.PathAlreadyExists,
        error.OffsetTooLarge,
        error.OutOfRange,
        error.WouldBlock,
        error.BrokenPipe,
        error.BadPathName,
        error.NameTooLong,
        error.FileTooBig,
        error.SymLinkLoop,
        error.CrossDevice,
        error.NoDevice,
        error.SystemFdQuotaExceeded,
        error.ProcessFdQuotaExceeded,
        error.ResourceLimitReached,
        // Network / sockets.
        error.ConnectionPending,
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.HostUnreachable,
        error.NetworkUnreachable,
        error.NetworkDown,
        error.SocketUnconnected,
        error.AddressUnavailable,
        error.AddressInUse,
        error.AddressNotAvailable,
        error.Timeout,
        error.Unexpected,
        // Process / OS plumbing.
        error.ForkFailed,
        error.PipeFailed,
        error.SyscallFailed,
        error.SetHostnameFailed,
        error.InotifyInitFailed,
        error.InotifyAddWatchFailed,
        error.ProcessNotFound,
        => true,
        else => false,
    };
}

// appAnyValue marshals an application error into a Failure AnyValue, ready to be
// stored in sys.Result.err.
fn appFailure(jc: *sys.JobCtx, err: anyerror) !myc.AnyValue {
    const io = jc.io;
    const wo = jc.store.wo();
    const f = Failure{
        .code = try zigcelium.marshal([]const u8, io, wo, @errorName(err)),
        .message = try zigcelium.marshal([]const u8, io, wo, ""),
        .trace = try zigcelium.marshal([]const u8, io, wo, ""),
    };
    return try zigcelium.makeAnyValue(Failure, io, wo, f);
}

// catchSystemError inspects a sub-executor result: system errors are rethrown,
// application errors are marshalled into Result.err.
fn catchSystemError(jc: *sys.JobCtx, r: anyerror!sys.Result) anyerror!sys.Result {
    return r catch |err| {
        if (isSystemError(err)) return err;
        return .{ .err = try appFailure(jc, err) };
    };
}

pub const Executor = struct {
    /// runtime_dir is the exec runtime directory ({sys_runtime_dir}/exec).
    /// Every sub-executor gets its own directory beneath it.
    runtime_dir: std.Io.Dir,
    linux: Linux.Executor,
    wasm: Wasm.Executor,
    mvm: Mvm.Executor,
    download: Download.Executor,
    spore: Spore.Executor,
    wantfs: Wantfs.Executor,

    // cache is a handle to the persistent task cache opened by the System.
    // It is optional (null when no cache is configured). Ops matched by
    // shouldCache consult it before executing and store their successful
    // results in it afterwards.
    cache: Cache,

    pub fn init(io: std.Io, lmdb_env: lmdb.Environment, runtime_dir: std.Io.Dir) !Executor {
        const cache = try Cache.init(lmdb_env);
        return .{
            .runtime_dir = runtime_dir,
            .linux = Linux.Executor.init(try subRuntimeDir(io, runtime_dir, "linux")),
            .wasm = Wasm.Executor.init(try subRuntimeDir(io, runtime_dir, "wasm")),
            .mvm = Mvm.Executor.init(try subRuntimeDir(io, runtime_dir, "mvm")),
            .download = Download.Executor.init(try subRuntimeDir(io, runtime_dir, "download")),
            .spore = Spore.Executor.init(try subRuntimeDir(io, runtime_dir, "spore")),
            .wantfs = Wantfs.Executor.init(try subRuntimeDir(io, runtime_dir, "wantfs")),
            .cache = cache,
        };
    }

    pub fn deinit(self: *Executor, io: std.Io) void {
        self.cache.deinit();
        self.linux.runtime_dir.close(io);
        self.wasm.runtime_dir.close(io);
        self.mvm.runtime_dir.close(io);
        self.download.runtime_dir.close(io);
        self.spore.runtime_dir.close(io);
        self.wantfs.runtime_dir.close(io);
        self.runtime_dir.close(io);
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !sys.Result {
        const cid = task.op_name.ref.cid;
        for (op_routes) |r| {
            if (r.cid != cid) continue;

            var op_buf: [128]u8 = undefined;
            const op = opName(jc, task, &op_buf);

            if (shouldCache(op)) {
                const hit = self.cache.get(jc.io, task) catch |err| blk: {
                    logCacheError("get", err);
                    break :blk null;
                };
                if (hit) |entry| {
                    logCacheHit(op, entry.fqid);
                    return .{ .ok = entry.result };
                }
            }

            const result = switch (r.kind) {
                .linux => self.linux.exec(jc, task),
                .wasm => self.wasm.exec(jc, task),
                .mvm => self.mvm.exec(jc, task),
                .download => self.download.exec(jc, task),
                .spore => self.spore.exec(jc, task),
                .wantfs => self.wantfs.exec(jc, task),
            };
            const handled = try catchSystemError(jc, result);

            // Cache store: only successful results are cached (the Cache
            // contract), and only for ops matched by shouldCache. Best-effort:
            // a failed write does not fail the job.
            if (handled == .ok and shouldCache(op)) {
                self.cache.put(jc.io, task, jc.job.fqid, handled.ok) catch |err| {
                    logCacheError("put", err);
                };
            }
            return handled;
        }
        return error.UnknownOp;
    }
};

// shouldCache reports whether results for op `op` should be cached. Only
// download ops are cached for now: a download is a pure function of its
// (urls, hash, algo) input and is content-verified, so replaying a cached
// result is safe and skips the network fetch.
pub fn shouldCache(op: []const u8) bool {
    for (download.Executor.op_names) |name| {
        if (std.mem.eql(u8, op, name)) return true;
    }
    return false;
}

// opName resolves the task's op name bytes into `buf`. Best-effort: an
// unresolvable name yields the empty slice, which is never cacheable.
fn opName(jc: *sys.JobCtx, task: sys.Task, buf: []u8) []const u8 {
    const len = myc.readString(jc.io, jc.job.input_store, task.op_name, buf) catch 0;
    return buf[0..len];
}

// logCacheHit logs the use of a cached value at info level. Routine
// diagnostics; skipped in test builds like the per-job logs (see Job.logStart).
fn logCacheHit(op: []const u8, fqid: sys.FQJobID) void {
    if (comptime builtin.is_test) return;
    const hex = fqid.toString();
    std.log.info("cache hit: op={s} produced_by={s}", .{ op, hex[0..] });
}

fn logCacheError(kind: []const u8, err: anyerror) void {
    std.log.warn("cache {s} failed: {s}", .{ kind, @errorName(err) });
}

test {
    _ = @import("wasm/wasm.zig");
    _ = @import("linux/linux.zig");
    _ = @import("mvm/mvm.zig");
    _ = @import("download/download.zig");
    _ = @import("download/download_test.zig");
    _ = @import("spore/spore.zig");
    _ = @import("wantfs/wantfs.zig");
    _ = @import("cache.zig");
}

test "shouldCache matches only download ops" {
    for (download.Executor.op_names) |name| {
        try std.testing.expect(shouldCache(name));
    }
    for ([_][]const u8{
        "",
        "download",
        "download.files",
        "linux.exec",
        "wasm.run",
        "mvm.exec",
        "spore.run",
        "wantfs.pick",
    }) |name| {
        try std.testing.expect(!shouldCache(name));
    }
}

test "executor returns a pre-seeded cached download result" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    // The op is cacheable, but the task's input is inert: if the cache misses,
    // execution fails the job instead of hitting the network, so the test
    // stays hermetic either way.
    const op_list = try zigcelium.marshal([]const u8, std.testing.io, wo, "download.file");
    const input = try zigcelium.makeAnyValue([]const u8, std.testing.io, wo, @as([]const u8, "input"));
    const task = sys.Task{ .op_name = op_list, .input = input };

    // Pre-seed the cache with a successful result for the task, as if a
    // previous run had produced it.
    const cached = try zigcelium.makeAnyValue([]const u8, std.testing.io, wo, @as([]const u8, "cached root"));
    const seeded_fqid = sys.FQJobID{ .created_at = 1, .random = 2 };
    try system.execs.cache.put(std.testing.io, task, seeded_fqid, cached);

    const spawned = try system.spawn(rw.ro(), task);
    const job = spawned[1];

    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v,
        .err => return error.Unexpected,
    };

    // The cached value (not a fresh download) must be returned.
    try std.testing.expectEqual(cached.ref.cid, got.ref.cid);
    try std.testing.expectEqual(cached._type.ref.cid, got._type.ref.cid);
}
