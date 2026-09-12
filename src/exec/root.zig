const std = @import("std");
const sys = @import("../sys/root.zig");
const myc = @import("mycelium");
const stores = @import("stores");
const zigcelium = @import("zigcelium");

pub const linux = @import("linux/linux.zig");
pub const wasm = @import("wasm/wasm.zig");
pub const mvm = @import("mvm/mvm.zig");
pub const download = @import("download/download.zig");
pub const spore = @import("spore/spore.zig");
pub const wantfs = @import("wantfs/wantfs.zig");
pub const Cache = @import("cache.zig").Cache;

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
    linux: Linux.Executor = .{},
    wasm: Wasm.Executor = .{},
    mvm: Mvm.Executor = .{},
    download: Download.Executor = .{},
    spore: Spore.Executor = .{},
    wantfs: Wantfs.Executor = .{},

    // cache is a handle to the persistent task cache opened by the System.
    // It is optional (null when no cache is configured) and is not yet
    // consulted by exec; the check/write wiring is a follow-up.
    cache: ?*Cache = null,

    pub fn init() Executor {
        return .{};
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !sys.Result {
        const cid = task.op_name.ref.cid;
        for (op_routes) |r| {
            if (r.cid == cid) {
                const result = switch (r.kind) {
                    .linux => self.linux.exec(jc, task),
                    .wasm => self.wasm.exec(jc, task),
                    .mvm => self.mvm.exec(jc, task),
                    .download => self.download.exec(jc, task),
                    .spore => self.spore.exec(jc, task),
                    .wantfs => self.wantfs.exec(jc, task),
                };
                return catchSystemError(jc, result);
            }
        }
        return error.UnknownOp;
    }
};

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
