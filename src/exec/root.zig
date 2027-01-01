const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");

pub const host = @import("host/host.zig");
/// host_enabled gates the legacy host.cspawn executor route. Its code and
/// tests stay in the tree so the backend can be re-enabled in one place, but
/// production builds do not register host.cspawn or open its state dir.
pub const host_enabled = false;
pub const mvm = @import("mvm/mvm.zig");
pub const io_exec = @import("io/io.zig");
pub const spore = @import("spore/spore.zig");
pub const vm = @import("vm/root.zig");
pub const SporeCompilation = @import("spore/compilation.zig").JobCompilation;
pub const want_exec = @import("want/want.zig");

/// task_marshaller is the single Marshaller used to marshal and unmarshal
/// every executor's task input and result. Structs/unions/enums are always
/// annotated as myccanon Struct/TaggedUnion/Enum, recursively, so a spore
/// program can address any nested field by name. The job envelope is the one
/// exception: `sys.Task` and its `myccanon.SmallString` op name stay plain
/// (DESIGN: a Task is `(Product SmallString AnyValue)`), matching the plain
/// shape build.sp casts to before sending a task through the sys port.
pub const task_marshaller: zigcelium.Marshaller = .{
    .do_not_annotate = &.{ sys.Task, myccanon.SmallString },
    .marshalRefOpaque = wantfs.ref_opaque,
};

/// JobPort is the typed jobs-system port: the mycelium Port whose motor is
/// JobReq and sensor JobResp. It is the descriptor the spore stdlib names as
/// build.JobCtx, carried by both the build context and download.checked's
/// callback context. The motor/sensor are the *marshaled* JobReq/JobResp
/// types (task_marshaller's mapping), so the typed port is itself a mycelium
/// value the descriptor machinery can resolve.
pub const JobPort = myc.Port(
    task_marshaller.typeOfMarshal(mvm.JobReq),
    task_marshaller.typeOfMarshal(mvm.JobResp),
);

/// HttpPort is the typed mvm HTTP port: the mycelium Port whose motor is
/// ClientReq and sensor ClientResp. It is the descriptor the spore stdlib's
/// `want:net/http` package names as `http.Client`.
pub const HttpPort = mvm.HttpPort;

/// sysPortAnyValue wraps a Ctx (`sys`) port token in an AnyValue typed as
/// the canonical `(Port JobReq JobResp)`. build.sp's `jobctx` unwraps the sys
/// context entry with that type, and AnyValue unwrap checks the carried
/// descriptor, so the host must annotate the port with the same descriptor the
/// spore stdlib names (rather than an opaque `Port(void, void)`).
pub fn sysPortAnyValue(io: std.Io, wo: stores.WO, token: myc.Port(void, void)) !myc.AnyValue {
    const jr_at = try zigcelium.deriveAnyType(task_marshaller.typeOfMarshal(mvm.JobReq), io, wo);
    const jp_at = try zigcelium.deriveAnyType(task_marshaller.typeOfMarshal(mvm.JobResp), io, wo);
    const port_at = try myc.AnyType.init(myc.PortType, io, wo, .{ .motor = jr_at, .sensor = jp_at });
    const bytes = std.mem.asBytes(&token);
    // A Port descriptor carries refs, so the value blob's salt is the cid of
    // posting the port type (values.storeKey), matching AnyValue.init.
    const cid = try wo.post(io, port_at.ref.cid, bytes[0 .. myc.PORT_BITS / 8]);
    return .{ .ref = .{ .cid = cid }, ._type = port_at };
}

const Host = host;
const Mvm = mvm;
const Io = io_exec;
const Spore = spore;
const Vm = vm;

const ExecutorKind = enum { host, mvm, io, spore, want, vm };

const sub_executors = .{
    .{ .kind = .host, .Exec = Host.Executor },
    .{ .kind = .mvm, .Exec = Mvm.Executor },
    .{ .kind = .io, .Exec = Io.Executor },
    .{ .kind = .spore, .Exec = Spore.Executor },
    .{ .kind = .want, .Exec = want_exec.Executor },
    .{ .kind = .vm, .Exec = Vm.Executor },
};

const OpRoute = struct { cid: stores.CID, kind: ExecutorKind };

const op_route_count = blk: {
    var n: usize = 0;
    for (sub_executors) |e| {
        if (!host_enabled and e.kind == .host) continue;
        n += e.Exec.op_names.len;
    }
    break :blk n;
};

fn buildOpRoutes() [op_route_count]OpRoute {
    @setEvalBranchQuota(2_000_000);
    var routes: [op_route_count]OpRoute = undefined;
    var i: usize = 0;
    for (sub_executors) |e| {
        if (!host_enabled and e.kind == .host) continue;
        for (e.Exec.op_names) |name| {
            routes[i] = .{ .cid = stores.hash(0, name), .kind = e.kind };
            i += 1;
        }
    }
    return routes;
}

const op_routes = buildOpRoutes();

// subStateDir creates and opens {parent}/{name}, the private state
// directory handed to a single sub-executor.
fn subStateDir(io: std.Io, parent: std.Io.Dir, name: []const u8) !std.Io.Dir {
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
fn appFailure(jc: *sys.Ctx, err: anyerror) !myc.AnyValue {
    const io = jc.io;
    const wo = jc.store.wo();
    const f = Failure{
        .code = try zigcelium.marshal([]const u8, io, wo, @errorName(err)),
        .message = try zigcelium.marshal([]const u8, io, wo, ""),
        .trace = try zigcelium.marshal([]const u8, io, wo, ""),
    };
    return try task_marshaller.makeAnyValue(Failure, io, wo, f);
}

// catchSystemError inspects a sub-executor result: system errors are rethrown,
// application errors are marshalled into Result.err.
fn catchSystemError(jc: *sys.Ctx, r: anyerror!sys.Result) anyerror!sys.Result {
    return r catch |err| {
        if (isSystemError(err)) return err;
        return .{ .err = try appFailure(jc, err) };
    };
}

/// Executor is the concrete executor behind sys.exec.Backend: it owns one
/// sub-executor per op family. `create` heap-allocates one and returns the
/// sys.exec.Executor wrapper (which owns the task cache and single-flight
/// map); the System opens the wrapper's state (init callback) and closes it on
/// deinit.
pub const Executor = struct {
    io: std.Io,
    alloc: std.mem.Allocator,

    /// state_dir is the exec state directory ({sys_state_dir}/exec). Every
    /// sub-executor gets its own directory beneath it.
    state_dir: std.Io.Dir = undefined,
    host: Host.Executor = undefined,
    mvm: Mvm.Executor = undefined,
    io_exec: Io.Executor = undefined,
    spore: Spore.Executor = undefined,
    want: want_exec.Executor = undefined,
    vm: Vm.Executor = undefined,

    /// initialized reports whether create's allocation has had its state
    /// opened, so a failed open can be cleaned up without closing untouched
    /// handles.
    initialized: bool = false,

    /// create allocates the concrete Executor and returns the sys.exec.Executor
    /// wrapper System.init takes. The wrapper owns the cache/single-flight
    /// state; the backend callbacks below open and release the concrete state.
    pub fn create(io: std.Io, alloc: std.mem.Allocator) !sys.Executor {
        const self = try alloc.create(Executor);
        errdefer alloc.destroy(self);
        self.* = .{ .io = io, .alloc = alloc };
        return sys.Executor.wrap(alloc, io, .{
            .userdata = self,
            .io = io,
            .init = initImpl,
            .deinit = deinitImpl,
            .exec = execImpl,
            .usesCache = usesCacheImpl,
        });
    }

    /// concrete returns the Executor behind a wrapper from create. Tests use
    /// it to reach the sub-executor state directly; the pointer stays owned by
    /// the executor.
    pub fn concrete(execs: sys.Executor) *Executor {
        return @ptrCast(@alignCast(execs.backend.userdata));
    }

    fn initImpl(userdata: *anyopaque, dir: std.Io.Dir, git: wantfs.GitImporter.Cache) anyerror!void {
        const self: *Executor = @ptrCast(@alignCast(userdata));
        return self.initState(dir, git);
    }

    fn initState(self: *Executor, state_dir: std.Io.Dir, git: wantfs.GitImporter.Cache) !void {
        const io = self.io;

        self.state_dir = state_dir;
        errdefer self.state_dir.close(io);
        if (comptime host_enabled) {
            self.host = Host.Executor.init(try subStateDir(io, state_dir, "host"));
            errdefer self.host.state_dir.close(io);
        }
        self.mvm = Mvm.Executor.init(try subStateDir(io, state_dir, "mvm"), self.alloc);
        errdefer self.mvm.state_dir.close(io);
        const io_dir = try subStateDir(io, state_dir, "io");
        self.io_exec = Io.Executor.init(io_dir, git) catch |err| {
            io_dir.close(io);
            return err;
        };
        errdefer self.io_exec.state_dir.close(io);
        self.spore = Spore.Executor.init(try subStateDir(io, state_dir, "spore"));
        errdefer self.spore.state_dir.close(io);
        self.want = want_exec.Executor.init(try subStateDir(io, state_dir, "want"), &self.mvm);
        errdefer self.want.state_dir.close(io);
        self.vm = Vm.Executor.init(try subStateDir(io, state_dir, "vm"));
        errdefer self.vm.state_dir.close(io);
        self.initialized = true;
    }

    fn deinitImpl(userdata: *anyopaque) void {
        const self: *Executor = @ptrCast(@alignCast(userdata));
        if (self.initialized) self.deinitState();
        self.alloc.destroy(self);
    }

    fn deinitState(self: *Executor) void {
        if (comptime host_enabled) self.host.state_dir.close(self.io);
        self.mvm.deinit();
        self.mvm.state_dir.close(self.io);
        self.io_exec.deinit();
        self.io_exec.state_dir.close(self.io);
        self.spore.state_dir.close(self.io);
        self.want.state_dir.close(self.io);
        self.vm.state_dir.close(self.io);
        self.state_dir.close(self.io);
    }

    fn execImpl(userdata: *anyopaque, system: *sys.System, jc: *sys.Ctx, task: sys.Task) anyerror!sys.Result {
        const self: *Executor = @ptrCast(@alignCast(userdata));
        return self.exec(system, jc, task);
    }

    pub fn exec(self: *Executor, system: *sys.System, jc: *sys.Ctx, task: sys.Task) !sys.Result {
        // Copy the packed field out before slicing: a pointer into the packed
        // Task cannot coerce to a normal pointer in Zig 0.17.
        const task_op_name = task.op_name;
        const cid = stores.hash(0, task_op_name.str());
        for (op_routes) |r| {
            if (r.cid != cid) continue;
            const result = switch (r.kind) {
                .host => if (comptime host_enabled) self.host.exec(jc, task) else error.UnknownOp,
                .mvm => self.mvm.exec(jc, task),
                .io => self.io_exec.exec(system, jc, task),
                .spore => self.spore.exec(jc, task),
                .want => self.want.exec(system, jc, task),
                .vm => self.vm.exec(jc, task),
            };
            // Application errors are marshalled into Result.err here, so the
            // cache wrapper only ever sees a Result or a genuine system error.
            return catchSystemError(jc, result);
        }
        return error.UnknownOp;
    }

    fn usesCacheImpl(userdata: *anyopaque, jc: *sys.Ctx, op: []const u8, task: sys.Task) bool {
        _ = userdata;
        return taskUsesCache(jc, op, task);
    }
};

/// ALLOW_NON_HERMETIC opts out of the hermeticity requirement at the
/// composite-op boundary: when true, a want.build or want.plan result, and an
/// mvm.apply that its caller marks allow_non_hermetic (the build's target and
/// dep-proc applies), is cached even if its subtree read a cache mount (see
/// Executor.exec and taskUsesCache). The leaf op that actually read the mount
/// is still never cached, so it is recomputed whenever the composite that
/// wraps it misses; the composites themselves stay reusable, so a target whose
/// declared inputs did not change does not re-run just because the enclosing
/// module tree did. This trades soundness for speed: a warm build may return a
/// result derived from a previous run's cache-mount state. It is a
/// compile-time switch because it changes the meaning of already-stored cached
/// results.
pub const ALLOW_NON_HERMETIC = true;

// taskUsesCache reports whether `task` declares a cache mount and is therefore
// non-hermetic: its result can depend on state that persists across runs, so
// reusing a prior result (or storing this one for later) is unsound. The
// host.cspawn and vm.amd64 tasks carry mounts; every other op returns false.
fn taskUsesCache(jc: *sys.Ctx, op: []const u8, task: sys.Task) bool {
    // Native jobs bypass the cache wrapper entirely (Job.run calls their
    // callback directly), but reject the op here too so a native task can
    // never be served from cache if it ever reaches the executor: every run
    // shares the same synthetic Unit task.
    if (std.mem.eql(u8, op, sys.NATIVE_RUN_OP)) return true;
    if (comptime host_enabled) {
        if (std.mem.eql(u8, op, Host.Executor.OP_CSPAWN)) {
            return Host.taskUsesCache(jc.io, jc.allocator, jc.store.ro(), task);
        }
    }
    if (std.mem.eql(u8, op, Vm.OP_AMD64) or std.mem.eql(u8, op, Vm.OP_AMD64_U)) {
        return Vm.taskUsesCache(jc.io, jc.allocator, jc.store.ro(), task);
    }
    return false;
}

test {
    _ = @import("host/host.zig");
    _ = @import("mvm/mvm.zig");
    _ = @import("io/io.zig");
    _ = @import("spore/spore.zig");
    _ = @import("spore/compilation.zig");
    _ = @import("want/want.zig");
    _ = @import("vm/root.zig");
}

test "executor returns a pre-seeded cached download result" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // The op is cacheable, but the task's input is inert: if the cache misses,
    // execution fails the job instead of hitting the network, so the test
    // stays hermetic either way.
    const op_list = try myccanon.SmallString.init("download.file");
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
    const ok = switch (res) {
        .ok => |ok| ok,
        .err => return error.Unexpected,
    };

    // The cached value (not a fresh download) must be returned, and the
    // result must name the job that originally produced it.
    try std.testing.expectEqual(cached.ref.cid, ok.value.ref.cid);
    try std.testing.expectEqual(cached._type.ref.cid, ok.value._type.ref.cid);
    try std.testing.expectEqual(seeded_fqid, ok.computed_by.?);
}
