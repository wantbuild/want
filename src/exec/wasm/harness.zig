const std = @import("std");
const builtin = @import("builtin");
pub const stores = @import("stores");
pub const myc = @import("mycelium");
pub const zigcelium = @import("zigcelium");
pub const wantfs = @import("wantfs");

// CID represents a 256-bit content identifier matching stores.CID
pub const CID = stores.CID;

comptime {
    if (builtin.cpu.arch != .wasm32 and builtin.cpu.arch != .wasm64) {
        @compileError("harness.zig must be compiled for a WebAssembly target");
    }
}

extern "env" fn sys_spawn(op_name_ptr: [*]const u8, op_name_len: u32, input_ptr: [*]const u8, out_job_id_ptr: [*]u32) u32;
extern "env" fn sys_inspect(job_id: u32, out_ptr: [*]u8) u32;
extern "env" fn sys_cancel(job_id: u32) u32;
extern "env" fn sys_await_any(watching_ptr: [*]const u32, len: u32, out_job_id_ptr: [*]u32) u32;
extern "env" fn sys_post(data_ptr: [*]const u8, data_len: u32, out_cid_ptr: [*]u8) u32;
extern "env" fn sys_get(cid_ptr: [*]const u8, out_buf_ptr: [*]u8, out_buf_len: u32, out_len_ptr: [*]u32) u32;
extern "env" fn sys_log(name_ptr: [*]const u8, name_len: u32, data_ptr: [*]const u8, data_len: u32) u32;
extern "env" fn sys_task(op_name_ptr: [*]u8, max_op_name_len: u32, out_op_name_len_ptr: [*]u32, out_input_ptr: [*]u8) u32;
extern "env" fn sys_output(tag: u32, any_value_ptr: [*]const u8) u32;

pub const JobID = u32;

pub const JobState = enum(u8) {
    running = 0,
    done = 1,
};

pub const Result = union(enum) {
    ok: myc.AnyValue,
    err: myc.AnyValue,
};

pub const Error = error{
    SyscallFailed,
};

pub const Task = struct {
    op_name: []const u8,
    input: myc.AnyValue,

    pub fn init(op_name: []const u8, input: myc.AnyValue) Task {
        return .{
            .op_name = op_name,
            .input = input,
        };
    }
};

pub const Job = struct {
    id: JobID,
    harness: *Harness,

    pub fn inspect(self: Job) !JobState {
        return self.harness.inspect(self.id);
    }

    pub fn isDone(self: Job) !bool {
        const state = try self.inspect();
        return state == .done;
    }

    pub fn cancel(self: Job) !void {
        return self.harness.cancel(self.id);
    }

    /// Wait until this specific job has completed.
    pub fn wait(self: Job) !void {
        _ = try self.harness.awaitAny(&.{self.id});
    }
};

pub const Harness = struct {
    stderr_writer: std.Io.File.Writer = .{
        .io = undefined,
        .interface = std.Io.File.Writer.initInterface(&.{}),
        .file = .stderr(),
        .mode = .streaming,
    },
    task_op_name_buf: [256]u8 = undefined,

    pub fn init() Harness {
        var h = Harness{};
        h.stderr_writer.io = h.io();
        return h;
    }

    /// task returns the Task of the current Job (not a child Job).
    pub fn task(self: *Harness) Task {
        var op_name_len: u32 = 0;
        var input: myc.AnyValue = undefined;
        const input_bytes = std.mem.asBytes(&input);
        const op_len_ptr: [*]u32 = @ptrCast(&op_name_len);
        const err = sys_task(
            &self.task_op_name_buf,
            @intCast(self.task_op_name_buf.len),
            op_len_ptr,
            input_bytes.ptr,
        );
        if (err != 0) @panic("sys_task failed");
        return .{
            .op_name = self.task_op_name_buf[0..op_name_len],
            .input = input,
        };
    }

    pub fn io(self: *Harness) std.Io {
        return .{
            .userdata = self,
            .vtable = &io_vtable,
        };
    }

    pub fn store(self: *Harness) stores.RW {
        return .{
            .ptr = self,
            .getFn = storeGet,
            .postFn = storePost,
            .hashFn = stores.hash,
            .existsFn = storeExists,
        };
    }

    /// Spawn a sub Job from a Task.
    pub fn spawn(self: *Harness, t: Task) !Job {
        return self.spawnOp(t.op_name, t.input);
    }

    /// Spawn a sub Job from an op name and an AnyValue input.
    pub fn spawnOp(self: *Harness, op_name: []const u8, input: myc.AnyValue) !Job {
        var job_id: u32 = undefined;
        const job_id_ptr: [*]u32 = @ptrCast(&job_id);
        const input_bytes = std.mem.asBytes(&input);
        const err = sys_spawn(op_name.ptr, @intCast(op_name.len), input_bytes.ptr, job_id_ptr);
        if (err != 0) return error.SyscallFailed;
        return Job{ .id = job_id, .harness = self };
    }

    /// Low-level spawn from raw input bytes.
    pub fn spawnRaw(self: *Harness, op_name: []const u8, input_bytes: []const u8) !JobID {
        _ = self;
        var job_id: u32 = undefined;
        const job_id_ptr: [*]u32 = @ptrCast(&job_id);
        const err = sys_spawn(op_name.ptr, @intCast(op_name.len), input_bytes.ptr, job_id_ptr);
        if (err != 0) return error.SyscallFailed;
        return job_id;
    }

    pub fn inspect(self: *Harness, job_id: JobID) !JobState {
        _ = self;
        var out: u8 = 0;
        const out_ptr: [*]u8 = @ptrCast(&out);
        const err = sys_inspect(job_id, out_ptr);
        if (err != 0) return error.SyscallFailed;
        return @fromBackingInt(@intCast(out));
    }

    pub fn isDone(self: *Harness, job_id: JobID) !bool {
        const state = try self.inspect(job_id);
        return state == .done;
    }

    pub fn cancel(self: *Harness, job_id: JobID) !void {
        _ = self;
        const err = sys_cancel(job_id);
        if (err != 0) return error.SyscallFailed;
    }

    /// Wait until at least one watched job is done and return its id. A job
    /// that is already done is returned immediately.
    pub fn awaitAny(self: *Harness, watching: []const JobID) !JobID {
        _ = self;
        var job_id: u32 = undefined;
        const job_id_ptr: [*]u32 = @ptrCast(&job_id);
        const err = sys_await_any(watching.ptr, @intCast(watching.len), job_id_ptr);
        if (err != 0) return error.SyscallFailed;
        return job_id;
    }

    /// Wait for every job to complete.
    pub fn awaitAll(self: *Harness, jobs: []const Job) !void {
        _ = self;
        for (jobs) |job| {
            try job.wait();
        }
    }

    pub fn post(self: *Harness, key: stores.CID, data: []const u8) !CID {
        _ = self;
        _ = key; // TODO: need to send key over syscall.
        var cid: CID = undefined;
        const out_cid_ptr: [*]u8 = @ptrCast(std.mem.asBytes(&cid));
        const err = sys_post(data.ptr, @intCast(data.len), out_cid_ptr);
        if (err != 0) return error.SyscallFailed;
        return cid;
    }

    pub fn get(self: *Harness, cid: CID, out_buf: []u8) !u32 {
        _ = self;
        var out_len: u32 = 0;
        const out_len_ptr: [*]u32 = @ptrCast(&out_len);
        const cid_bytes = std.mem.asBytes(&cid);
        const err = sys_get(@ptrCast(cid_bytes.ptr), out_buf.ptr, @intCast(out_buf.len), out_len_ptr);
        if (err != 0) return error.SyscallFailed;
        return out_len;
    }

    /// log writes `data` to the job's log stream named `name`.
    pub fn log(self: *Harness, name: []const u8, data: []const u8) !void {
        _ = self;
        const err = sys_log(name.ptr, @intCast(name.len), data.ptr, @intCast(data.len));
        if (err != 0) return error.SyscallFailed;
    }

    /// output sets the Job's output Result (either .ok or .err with an AnyValue).
    pub fn output(self: *Harness, res: Result) !void {
        _ = self;
        const tag: u32 = switch (res) {
            .ok => 0,
            .err => 1,
        };
        const av = switch (res) {
            .ok => |val| val,
            .err => |val| val,
        };
        const av_bytes = std.mem.asBytes(&av);
        const err = sys_output(tag, av_bytes.ptr);
        if (err != 0) return error.SyscallFailed;
    }
};

fn storeGet(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
    _ = io;
    const self: *Harness = @ptrCast(@alignCast(ptr));
    return self.get(cid, buf);
}

fn storePost(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const []const u8) anyerror!stores.CID {
    _ = io;
    const self: *Harness = @ptrCast(@alignCast(ptr));
    if (data.len == 1) return self.post(key, data[0]);
    const a = std.heap.wasm_allocator;
    const buf = try stores.join(a, data);
    defer a.free(buf);
    return self.post(key, buf);
}

fn storeExists(ptr: *anyopaque, io: std.Io, cids: []const stores.CID) anyerror!bool {
    _ = io;
    const self: *Harness = @ptrCast(@alignCast(ptr));
    for (cids) |cid| {
        var dummy: [1]u8 = undefined;
        _ = self.get(cid, &dummy) catch return false;
    }
    return true;
}

// -----------------------------------------------------------------------------
// std.Io minimal implementation for WebAssembly
// -----------------------------------------------------------------------------

fn vtableCrashHandler(_: ?*anyopaque) void {}

fn vtableAsync(
    userdata: ?*anyopaque,
    result: []u8,
    result_alignment: std.mem.Alignment,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) ?*std.Io.AnyFuture {
    _ = userdata;
    _ = result_alignment;
    _ = context_alignment;
    start(context.ptr, result.ptr);
    return null;
}

fn vtableConcurrent(
    userdata: ?*anyopaque,
    result_len: usize,
    result_alignment: std.mem.Alignment,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) std.Io.ConcurrentError!*std.Io.AnyFuture {
    _ = userdata;
    _ = result_len;
    _ = result_alignment;
    _ = context;
    _ = context_alignment;
    _ = start;
    return error.ConcurrencyUnavailable;
}

fn vtableAwait(
    userdata: ?*anyopaque,
    any_future: *std.Io.AnyFuture,
    result: []u8,
    result_alignment: std.mem.Alignment,
) void {
    _ = userdata;
    _ = any_future;
    _ = result;
    _ = result_alignment;
}

fn vtableCancel(
    userdata: ?*anyopaque,
    any_future: *std.Io.AnyFuture,
    result: []u8,
    result_alignment: std.mem.Alignment,
) void {
    _ = userdata;
    _ = any_future;
    _ = result;
    _ = result_alignment;
}

fn vtableGroupAsync(
    userdata: ?*anyopaque,
    group: *std.Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) void {
    _ = userdata;
    _ = group;
    _ = context_alignment;
    start(context.ptr);
}

fn vtableGroupConcurrent(
    userdata: ?*anyopaque,
    group: *std.Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) std.Io.ConcurrentError!void {
    _ = userdata;
    _ = group;
    _ = context;
    _ = context_alignment;
    _ = start;
    return error.ConcurrencyUnavailable;
}

fn vtableGroupAwait(userdata: ?*anyopaque, group: *std.Io.Group, token: *anyopaque) std.Io.Cancelable!void {
    _ = userdata;
    _ = group;
    _ = token;
}

fn vtableGroupCancel(userdata: ?*anyopaque, group: *std.Io.Group, token: *anyopaque) void {
    _ = userdata;
    _ = group;
    _ = token;
}

fn vtableRecancel(userdata: ?*anyopaque) void {
    _ = userdata;
}

fn vtableSwapCancelProtection(userdata: ?*anyopaque, new: std.Io.CancelProtection) std.Io.CancelProtection {
    _ = userdata;
    return new;
}

fn vtableCheckCancel(userdata: ?*anyopaque) std.Io.Cancelable!void {
    _ = userdata;
}

fn vtableFutexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
    _ = userdata;
    _ = ptr;
    _ = expected;
    _ = timeout;
}

fn vtableFutexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
    _ = userdata;
    _ = ptr;
    _ = expected;
}

fn vtableFutexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
    _ = userdata;
    _ = ptr;
    _ = max_waiters;
}

fn vtableOperate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
    _ = userdata;
    _ = operation;
    return error.Canceled;
}

fn vtableBatchAwaitAsync(userdata: ?*anyopaque, batch: *std.Io.Batch) std.Io.Cancelable!void {
    _ = userdata;
    _ = batch;
}

fn vtableBatchAwaitConcurrent(userdata: ?*anyopaque, batch: *std.Io.Batch, timeout: std.Io.Timeout) std.Io.Batch.AwaitConcurrentError!void {
    _ = userdata;
    _ = batch;
    _ = timeout;
    return error.ConcurrencyUnavailable;
}

fn vtableBatchCancel(userdata: ?*anyopaque, batch: *std.Io.Batch) void {
    _ = userdata;
    _ = batch;
}

fn vtableDirCreateDir(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, permissions: std.Io.Dir.Permissions) std.Io.Dir.CreateDirError!void {
    _ = userdata;
    _ = dir;
    _ = path;
    _ = permissions;
    return error.AccessDenied;
}

fn vtableDirCreateDirPath(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, permissions: std.Io.Dir.Permissions) std.Io.Dir.CreateDirPathError!std.Io.Dir.CreatePathStatus {
    _ = userdata;
    _ = dir;
    _ = path;
    _ = permissions;
    return error.AccessDenied;
}

fn vtableDirCreateDirPathOpen(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, permissions: std.Io.Dir.Permissions, options: std.Io.Dir.OpenOptions) std.Io.Dir.CreateDirPathOpenError!std.Io.Dir {
    _ = userdata;
    _ = dir;
    _ = path;
    _ = permissions;
    _ = options;
    return error.AccessDenied;
}

fn vtableDirOpenDir(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
    _ = userdata;
    _ = dir;
    _ = path;
    _ = options;
    return error.FileNotFound;
}

fn vtableDirStat(userdata: ?*anyopaque, dir: std.Io.Dir) std.Io.Dir.StatError!std.Io.Dir.Stat {
    _ = userdata;
    _ = dir;
    return error.AccessDenied;
}

fn vtableDirStatFile(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.StatFileOptions) std.Io.Dir.StatFileError!std.Io.File.Stat {
    _ = userdata;
    _ = dir;
    _ = path;
    _ = options;
    return error.FileNotFound;
}

fn vtableDirAccess(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.AccessOptions) std.Io.Dir.AccessError!void {
    _ = userdata;
    _ = dir;
    _ = path;
    _ = options;
    return error.FileNotFound;
}

fn vtableDirCreateFile(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
    _ = userdata;
    _ = dir;
    _ = path;
    _ = options;
    return error.AccessDenied;
}

fn vtableDirCreateFileAtomic(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileAtomicOptions) std.Io.Dir.CreateFileAtomicError!std.Io.File.Atomic {
    _ = userdata;
    _ = dir;
    _ = path;
    _ = options;
    return error.AccessDenied;
}

fn vtableDirOpenFile(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
    _ = userdata;
    _ = dir;
    _ = path;
    _ = options;
    return error.FileNotFound;
}

fn vtableDirClose(userdata: ?*anyopaque, dirs: []const std.Io.Dir) void {
    _ = userdata;
    _ = dirs;
}

fn vtableDirRead(userdata: ?*anyopaque, reader: *std.Io.Dir.Reader, entries: []std.Io.Dir.Entry) std.Io.Dir.Reader.Error!usize {
    _ = userdata;
    _ = reader;
    _ = entries;
    return 0;
}

fn vtableDirRealPath(userdata: ?*anyopaque, dir: std.Io.Dir, out_buffer: []u8) std.Io.Dir.RealPathError!usize {
    _ = userdata;
    _ = dir;
    _ = out_buffer;
    return error.FileNotFound;
}

fn vtableDirRealPathFile(userdata: ?*anyopaque, dir: std.Io.Dir, path_name: []const u8, out_buffer: []u8) std.Io.Dir.RealPathFileError!usize {
    _ = userdata;
    _ = dir;
    _ = path_name;
    _ = out_buffer;
    return error.FileNotFound;
}

fn vtableDirDeleteFile(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteFileError!void {
    _ = userdata;
    _ = dir;
    _ = path;
    return error.FileNotFound;
}

fn vtableDirDeleteDir(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteDirError!void {
    _ = userdata;
    _ = dir;
    _ = path;
    return error.FileNotFound;
}

fn vtableDirRename(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_sub_path: []const u8, new_dir: std.Io.Dir, new_sub_path: []const u8) std.Io.Dir.RenameError!void {
    _ = userdata;
    _ = old_dir;
    _ = old_sub_path;
    _ = new_dir;
    _ = new_sub_path;
    return error.FileNotFound;
}

fn vtableDirRenamePreserve(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_sub_path: []const u8, new_dir: std.Io.Dir, new_sub_path: []const u8) std.Io.Dir.RenamePreserveError!void {
    _ = userdata;
    _ = old_dir;
    _ = old_sub_path;
    _ = new_dir;
    _ = new_sub_path;
    return error.FileNotFound;
}

fn vtableDirSymLink(userdata: ?*anyopaque, dir: std.Io.Dir, target_path: []const u8, sym_link_path: []const u8, flags: std.Io.Dir.SymLinkFlags) std.Io.Dir.SymLinkError!void {
    _ = userdata;
    _ = dir;
    _ = target_path;
    _ = sym_link_path;
    _ = flags;
    return error.AccessDenied;
}

fn vtableDirReadLink(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, buffer: []u8) std.Io.Dir.ReadLinkError!usize {
    _ = userdata;
    _ = dir;
    _ = sub_path;
    _ = buffer;
    return error.FileNotFound;
}

fn vtableDirSetOwner(userdata: ?*anyopaque, dir: std.Io.Dir, uid: ?std.Io.File.Uid, gid: ?std.Io.File.Gid) std.Io.Dir.SetOwnerError!void {
    _ = userdata;
    _ = dir;
    _ = uid;
    _ = gid;
    return error.AccessDenied;
}

fn vtableDirSetFileOwner(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, uid: ?std.Io.File.Uid, gid: ?std.Io.File.Gid, options: std.Io.Dir.SetFileOwnerOptions) std.Io.Dir.SetFileOwnerError!void {
    _ = userdata;
    _ = dir;
    _ = sub_path;
    _ = uid;
    _ = gid;
    _ = options;
    return error.AccessDenied;
}

fn vtableDirSetPermissions(userdata: ?*anyopaque, dir: std.Io.Dir, permissions: std.Io.Dir.Permissions) std.Io.Dir.SetPermissionsError!void {
    _ = userdata;
    _ = dir;
    _ = permissions;
    return error.AccessDenied;
}

fn vtableDirSetFilePermissions(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, permissions: std.Io.File.Permissions, options: std.Io.Dir.SetFilePermissionsOptions) std.Io.Dir.SetFilePermissionsError!void {
    _ = userdata;
    _ = dir;
    _ = sub_path;
    _ = permissions;
    _ = options;
    return error.AccessDenied;
}

fn vtableDirSetTimestamps(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, options: std.Io.Dir.SetTimestampsOptions) std.Io.Dir.SetTimestampsError!void {
    _ = userdata;
    _ = dir;
    _ = sub_path;
    _ = options;
    return error.AccessDenied;
}

fn vtableDirHardLink(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_sub_path: []const u8, new_dir: std.Io.Dir, new_sub_path: []const u8, options: std.Io.Dir.HardLinkOptions) std.Io.Dir.HardLinkError!void {
    _ = userdata;
    _ = old_dir;
    _ = old_sub_path;
    _ = new_dir;
    _ = new_sub_path;
    _ = options;
    return error.AccessDenied;
}

fn vtableFileStat(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
    _ = userdata;
    _ = file;
    return error.AccessDenied;
}

fn vtableFileLength(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.LengthError!u64 {
    _ = userdata;
    _ = file;
    return 0;
}

fn vtableFileClose(userdata: ?*anyopaque, files: []const std.Io.File) void {
    _ = userdata;
    _ = files;
}

fn vtableFileWritePositional(
    userdata: ?*anyopaque,
    file: std.Io.File,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
    offset: u64,
) std.Io.File.WritePositionalError!usize {
    _ = userdata;
    _ = file;
    _ = offset;
    _ = splat;
    var total: usize = 0;
    if (header.len > 0) {
        _ = sys_log("stderr".ptr, 6, header.ptr, @intCast(header.len));
        total += header.len;
    }
    for (data) |chunk| {
        if (chunk.len > 0) {
            _ = sys_log("stderr".ptr, 6, chunk.ptr, @intCast(chunk.len));
            total += chunk.len;
        }
    }
    return total;
}

fn vtableFileWriteFileStreaming(userdata: ?*anyopaque, file: std.Io.File, header: []const u8, file_reader: *std.Io.File.Reader, limit: std.Io.Limit) std.Io.File.Writer.WriteFileError!usize {
    _ = userdata;
    _ = file;
    _ = file_reader;
    _ = limit;
    if (header.len > 0) {
        _ = sys_log("stderr".ptr, 6, header.ptr, @intCast(header.len));
    }
    return header.len;
}

fn vtableFileWriteFilePositional(userdata: ?*anyopaque, file: std.Io.File, header: []const u8, file_reader: *std.Io.File.Reader, limit: std.Io.Limit, offset: u64) std.Io.File.WriteFilePositionalError!usize {
    _ = userdata;
    _ = file;
    _ = file_reader;
    _ = limit;
    _ = offset;
    if (header.len > 0) {
        _ = sys_log("stderr".ptr, 6, header.ptr, @intCast(header.len));
    }
    return header.len;
}

fn vtableFileReadPositional(userdata: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
    _ = userdata;
    _ = file;
    _ = data;
    _ = offset;
    return 0;
}

fn vtableFileSeekBy(userdata: ?*anyopaque, file: std.Io.File, relative_offset: i64) std.Io.File.SeekError!void {
    _ = userdata;
    _ = file;
    _ = relative_offset;
}

fn vtableFileSeekTo(userdata: ?*anyopaque, file: std.Io.File, absolute_offset: u64) std.Io.File.SeekError!void {
    _ = userdata;
    _ = file;
    _ = absolute_offset;
}

fn vtableFileSync(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
    _ = userdata;
    _ = file;
}

fn vtableFileIsTty(userdata: ?*anyopaque, file: std.Io.File) std.Io.Cancelable!bool {
    _ = userdata;
    _ = file;
    return false;
}

fn vtableFileEnableAnsiEscapeCodes(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.EnableAnsiEscapeCodesError!void {
    _ = userdata;
    _ = file;
}

fn vtableFileSupportsAnsiEscapeCodes(userdata: ?*anyopaque, file: std.Io.File) std.Io.Cancelable!bool {
    _ = userdata;
    _ = file;
    return false;
}

fn vtableFileSetLength(userdata: ?*anyopaque, file: std.Io.File, length: u64) std.Io.File.SetLengthError!void {
    _ = userdata;
    _ = file;
    _ = length;
    return error.AccessDenied;
}

fn vtableFileSetOwner(userdata: ?*anyopaque, file: std.Io.File, uid: ?std.Io.File.Uid, gid: ?std.Io.File.Gid) std.Io.File.SetOwnerError!void {
    _ = userdata;
    _ = file;
    _ = uid;
    _ = gid;
    return error.AccessDenied;
}

fn vtableFileSetPermissions(userdata: ?*anyopaque, file: std.Io.File, permissions: std.Io.File.Permissions) std.Io.File.SetPermissionsError!void {
    _ = userdata;
    _ = file;
    _ = permissions;
    return error.AccessDenied;
}

fn vtableFileSetTimestamps(userdata: ?*anyopaque, file: std.Io.File, options: std.Io.File.SetTimestampsOptions) std.Io.File.SetTimestampsError!void {
    _ = userdata;
    _ = file;
    _ = options;
    return error.AccessDenied;
}

fn vtableFileLock(userdata: ?*anyopaque, file: std.Io.File, lock: std.Io.File.Lock) std.Io.File.LockError!void {
    _ = userdata;
    _ = file;
    _ = lock;
    return error.FileLocksUnsupported;
}

fn vtableFileTryLock(userdata: ?*anyopaque, file: std.Io.File, lock: std.Io.File.Lock) std.Io.File.LockError!bool {
    _ = userdata;
    _ = file;
    _ = lock;
    return false;
}

fn vtableFileUnlock(userdata: ?*anyopaque, file: std.Io.File) void {
    _ = userdata;
    _ = file;
}

fn vtableFileDowngradeLock(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.DowngradeLockError!void {
    _ = userdata;
    _ = file;
    return error.Unexpected;
}

fn vtableFileRealPath(userdata: ?*anyopaque, file: std.Io.File, out_buffer: []u8) std.Io.File.RealPathError!usize {
    _ = userdata;
    _ = file;
    _ = out_buffer;
    return error.FileNotFound;
}

fn vtableFileHardLink(userdata: ?*anyopaque, file: std.Io.File, dir: std.Io.Dir, path: []const u8, options: std.Io.File.HardLinkOptions) std.Io.File.HardLinkError!void {
    _ = userdata;
    _ = file;
    _ = dir;
    _ = path;
    _ = options;
    return error.AccessDenied;
}

fn vtableFileMemoryMapCreate(userdata: ?*anyopaque, file: std.Io.File, options: std.Io.File.MemoryMap.CreateOptions) std.Io.File.MemoryMap.CreateError!std.Io.File.MemoryMap {
    _ = userdata;
    _ = file;
    _ = options;
    return error.AccessDenied;
}

fn vtableFileMemoryMapDestroy(userdata: ?*anyopaque, map: *std.Io.File.MemoryMap) void {
    _ = userdata;
    _ = map;
}

fn vtableFileMemoryMapSetLength(userdata: ?*anyopaque, map: *std.Io.File.MemoryMap, length: usize) std.Io.File.MemoryMap.SetLengthError!void {
    _ = userdata;
    _ = map;
    _ = length;
    return error.AccessDenied;
}

fn vtableFileMemoryMapRead(userdata: ?*anyopaque, map: *std.Io.File.MemoryMap) std.Io.File.ReadPositionalError!void {
    _ = userdata;
    _ = map;
    return error.AccessDenied;
}

fn vtableFileMemoryMapWrite(userdata: ?*anyopaque, map: *std.Io.File.MemoryMap) std.Io.File.WritePositionalError!void {
    _ = userdata;
    _ = map;
    return error.AccessDenied;
}

fn vtableProcessExecutableOpen(userdata: ?*anyopaque, options: std.Io.Dir.OpenFileOptions) std.process.OpenExecutableError!std.Io.File {
    _ = userdata;
    _ = options;
    return error.FileNotFound;
}

fn vtableProcessExecutablePath(userdata: ?*anyopaque, buffer: []u8) std.process.ExecutablePathError!usize {
    _ = userdata;
    _ = buffer;
    return error.FileNotFound;
}

fn vtableLockStderr(userdata: ?*anyopaque, mode: ?std.Io.Terminal.Mode) std.Io.Cancelable!std.Io.LockedStderr {
    const self: *Harness = @ptrCast(@alignCast(userdata.?));
    return .{
        .file_writer = &self.stderr_writer,
        .terminal_mode = mode orelse .no_color,
    };
}

fn vtableTryLockStderr(userdata: ?*anyopaque, mode: ?std.Io.Terminal.Mode) std.Io.Cancelable!?std.Io.LockedStderr {
    const ls = try vtableLockStderr(userdata, mode);
    return ls;
}

fn vtableUnlockStderr(userdata: ?*anyopaque) void {
    _ = userdata;
}

fn vtableProcessCurrentPath(userdata: ?*anyopaque, buffer: []u8) std.process.CurrentPathError!usize {
    _ = userdata;
    _ = buffer;
    return error.Unexpected;
}

fn vtableProcessSetCurrentDir(userdata: ?*anyopaque, dir: std.Io.Dir) std.process.SetCurrentDirError!void {
    _ = userdata;
    _ = dir;
    return error.AccessDenied;
}

fn vtableProcessSetCurrentPath(userdata: ?*anyopaque, path: []const u8) std.process.SetCurrentPathError!void {
    _ = userdata;
    _ = path;
    return error.AccessDenied;
}

fn vtableProcessReplace(userdata: ?*anyopaque, options: std.process.ReplaceOptions) std.process.ReplaceError {
    _ = userdata;
    _ = options;
    return error.AccessDenied;
}

fn vtableProcessReplacePath(userdata: ?*anyopaque, dir: std.Io.Dir, options: std.process.ReplaceOptions) std.process.ReplaceError {
    _ = userdata;
    _ = dir;
    _ = options;
    return error.AccessDenied;
}

fn vtableProcessSpawn(userdata: ?*anyopaque, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    _ = userdata;
    _ = options;
    return error.AccessDenied;
}

fn vtableProcessSpawnPath(userdata: ?*anyopaque, dir: std.Io.Dir, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    _ = userdata;
    _ = dir;
    _ = options;
    return error.AccessDenied;
}

fn vtableChildWait(userdata: ?*anyopaque, child: *std.process.Child) std.process.Child.WaitError!std.process.Child.Term {
    _ = userdata;
    _ = child;
    return .{ .exited = 0 };
}

fn vtableChildKill(userdata: ?*anyopaque, child: *std.process.Child) void {
    _ = userdata;
    _ = child;
}

fn vtableProgressParentFile(userdata: ?*anyopaque) std.Progress.ParentFileError!std.Io.File {
    _ = userdata;
    return error.UnsupportedOperation;
}

fn vtableNow(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
    _ = userdata;
    _ = clock;
    return std.Io.Timestamp.fromNanoseconds(0);
}

fn vtableClockResolution(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Clock.ResolutionError!std.Io.Duration {
    _ = userdata;
    _ = clock;
    return std.Io.Duration.fromNanoseconds(1);
}

fn vtableSleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
    _ = userdata;
    _ = timeout;
}

fn vtableRandom(userdata: ?*anyopaque, buffer: []u8) void {
    _ = userdata;
    @memset(buffer, 0);
}

fn vtableRandomSecure(userdata: ?*anyopaque, buffer: []u8) std.Io.RandomSecureError!void {
    _ = userdata;
    @memset(buffer, 0);
}

fn vtableNetListenIp(userdata: ?*anyopaque, address: *const std.Io.net.IpAddress, options: std.Io.net.IpAddress.ListenOptions) std.Io.net.IpAddress.ListenError!std.Io.net.Socket {
    _ = userdata;
    _ = address;
    _ = options;
    return error.AccessDenied;
}

fn vtableNetAccept(userdata: ?*anyopaque, server: std.Io.net.Socket.Handle, options: std.Io.net.Server.AcceptOptions) std.Io.net.Server.AcceptError!std.Io.net.Socket {
    _ = userdata;
    _ = server;
    _ = options;
    return error.Unexpected;
}

fn vtableNetBindIp(userdata: ?*anyopaque, address: *const std.Io.net.IpAddress, options: std.Io.net.IpAddress.BindOptions) std.Io.net.IpAddress.BindError!std.Io.net.Socket {
    _ = userdata;
    _ = address;
    _ = options;
    return error.AccessDenied;
}

fn vtableNetConnectIp(userdata: ?*anyopaque, address: *const std.Io.net.IpAddress, options: std.Io.net.IpAddress.ConnectOptions) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
    _ = userdata;
    _ = address;
    _ = options;
    return error.AccessDenied;
}

fn vtableNetListenUnix(userdata: ?*anyopaque, address: *const std.Io.net.UnixAddress, options: std.Io.net.UnixAddress.ListenOptions) std.Io.net.UnixAddress.ListenError!std.Io.net.Socket.Handle {
    _ = userdata;
    _ = address;
    _ = options;
    return error.AccessDenied;
}

fn vtableNetConnectUnix(userdata: ?*anyopaque, address: *const std.Io.net.UnixAddress) std.Io.net.UnixAddress.ConnectError!std.Io.net.Socket.Handle {
    _ = userdata;
    _ = address;
    return error.AccessDenied;
}

fn vtableNetSocketCreatePair(userdata: ?*anyopaque, options: std.Io.net.Socket.CreatePairOptions) std.Io.net.Socket.CreatePairError![2]std.Io.net.Socket {
    _ = userdata;
    _ = options;
    return error.AccessDenied;
}

fn vtableNetWriteFile(userdata: ?*anyopaque, handle: std.Io.net.Socket.Handle, header: []const u8, reader: *std.Io.File.Reader, limit: std.Io.Limit) std.Io.net.Stream.Writer.WriteFileError!usize {
    _ = userdata;
    _ = handle;
    _ = header;
    _ = reader;
    _ = limit;
    return error.Unimplemented;
}

fn vtableNetClose(userdata: ?*anyopaque, sockets: []const std.Io.net.Socket) void {
    _ = userdata;
    _ = sockets;
}

fn vtableNetShutdown(userdata: ?*anyopaque, handle: std.Io.net.Socket.Handle, how: std.Io.net.ShutdownHow) std.Io.net.ShutdownError!void {
    _ = userdata;
    _ = handle;
    _ = how;
    return error.Unexpected;
}

fn vtableNetInterfaceNameResolve(userdata: ?*anyopaque, name: *const std.Io.net.Interface.Name) std.Io.net.Interface.Name.ResolveError!std.Io.net.Interface {
    _ = userdata;
    _ = name;
    return error.InterfaceNotFound;
}

fn vtableNetInterfaceName(userdata: ?*anyopaque, interface: std.Io.net.Interface) std.Io.net.Interface.NameError!std.Io.net.Interface.Name {
    _ = userdata;
    _ = interface;
    return error.InterfaceNotFound;
}

fn vtableNetLookup(userdata: ?*anyopaque, host_name: std.Io.net.HostName, queue: *std.Io.Queue(std.Io.net.HostName.LookupResult), options: std.Io.net.HostName.LookupOptions) std.Io.net.HostName.LookupError!void {
    _ = userdata;
    _ = host_name;
    _ = queue;
    _ = options;
    return error.UnknownHostName;
}

fn vtableInheritParentDir(userdata: ?*anyopaque, handle: std.Io.Dir.Handle) std.Io.InheritParentHandleError!std.Io.Dir {
    _ = userdata;
    _ = handle;
    return error.UnsupportedOperation;
}

fn vtableInheritParentFile(userdata: ?*anyopaque, handle: std.Io.File.Handle, flags: std.Io.File.Flags) std.Io.InheritParentHandleError!std.Io.File {
    _ = userdata;
    _ = handle;
    _ = flags;
    return error.UnsupportedOperation;
}

const io_vtable: std.Io.VTable = .{
    .crashHandler = vtableCrashHandler,

    .async = vtableAsync,
    .concurrent = vtableConcurrent,
    .await = vtableAwait,
    .cancel = vtableCancel,

    .groupAsync = vtableGroupAsync,
    .groupConcurrent = vtableGroupConcurrent,
    .groupAwait = vtableGroupAwait,
    .groupCancel = vtableGroupCancel,

    .recancel = vtableRecancel,
    .swapCancelProtection = vtableSwapCancelProtection,
    .checkCancel = vtableCheckCancel,

    .futexWait = vtableFutexWait,
    .futexWaitUncancelable = vtableFutexWaitUncancelable,
    .futexWake = vtableFutexWake,

    .operate = vtableOperate,
    .batchAwaitAsync = vtableBatchAwaitAsync,
    .batchAwaitConcurrent = vtableBatchAwaitConcurrent,
    .batchCancel = vtableBatchCancel,

    .dirCreateDir = vtableDirCreateDir,
    .dirCreateDirPath = vtableDirCreateDirPath,
    .dirCreateDirPathOpen = vtableDirCreateDirPathOpen,
    .dirOpenDir = vtableDirOpenDir,
    .dirStat = vtableDirStat,
    .dirStatFile = vtableDirStatFile,
    .dirAccess = vtableDirAccess,
    .dirCreateFile = vtableDirCreateFile,
    .dirCreateFileAtomic = vtableDirCreateFileAtomic,
    .dirOpenFile = vtableDirOpenFile,
    .dirClose = vtableDirClose,
    .dirRead = vtableDirRead,
    .dirRealPath = vtableDirRealPath,
    .dirRealPathFile = vtableDirRealPathFile,
    .dirDeleteFile = vtableDirDeleteFile,
    .dirDeleteDir = vtableDirDeleteDir,
    .dirRename = vtableDirRename,
    .dirRenamePreserve = vtableDirRenamePreserve,
    .dirSymLink = vtableDirSymLink,
    .dirReadLink = vtableDirReadLink,
    .dirSetOwner = vtableDirSetOwner,
    .dirSetFileOwner = vtableDirSetFileOwner,
    .dirSetPermissions = vtableDirSetPermissions,
    .dirSetFilePermissions = vtableDirSetFilePermissions,
    .dirSetTimestamps = vtableDirSetTimestamps,
    .dirHardLink = vtableDirHardLink,

    .fileStat = vtableFileStat,
    .fileLength = vtableFileLength,
    .fileClose = vtableFileClose,
    .fileWritePositional = vtableFileWritePositional,
    .fileWriteFileStreaming = vtableFileWriteFileStreaming,
    .fileWriteFilePositional = vtableFileWriteFilePositional,
    .fileReadPositional = vtableFileReadPositional,
    .fileSeekBy = vtableFileSeekBy,
    .fileSeekTo = vtableFileSeekTo,
    .fileSync = vtableFileSync,
    .fileIsTty = vtableFileIsTty,
    .fileEnableAnsiEscapeCodes = vtableFileEnableAnsiEscapeCodes,
    .fileSupportsAnsiEscapeCodes = vtableFileSupportsAnsiEscapeCodes,
    .fileSetLength = vtableFileSetLength,
    .fileSetOwner = vtableFileSetOwner,
    .fileSetPermissions = vtableFileSetPermissions,
    .fileSetTimestamps = vtableFileSetTimestamps,
    .fileLock = vtableFileLock,
    .fileTryLock = vtableFileTryLock,
    .fileUnlock = vtableFileUnlock,
    .fileDowngradeLock = vtableFileDowngradeLock,
    .fileRealPath = vtableFileRealPath,
    .fileHardLink = vtableFileHardLink,

    .fileMemoryMapCreate = vtableFileMemoryMapCreate,
    .fileMemoryMapDestroy = vtableFileMemoryMapDestroy,
    .fileMemoryMapSetLength = vtableFileMemoryMapSetLength,
    .fileMemoryMapRead = vtableFileMemoryMapRead,
    .fileMemoryMapWrite = vtableFileMemoryMapWrite,

    .processExecutableOpen = vtableProcessExecutableOpen,
    .processExecutablePath = vtableProcessExecutablePath,
    .lockStderr = vtableLockStderr,
    .tryLockStderr = vtableTryLockStderr,
    .unlockStderr = vtableUnlockStderr,
    .processCurrentPath = vtableProcessCurrentPath,
    .processSetCurrentDir = vtableProcessSetCurrentDir,
    .processSetCurrentPath = vtableProcessSetCurrentPath,
    .processReplace = vtableProcessReplace,
    .inheritParentDir = vtableInheritParentDir,
    .inheritParentFile = vtableInheritParentFile,
    .processSpawn = vtableProcessSpawn,
    .childWait = vtableChildWait,
    .childKill = vtableChildKill,

    .progressParentFile = vtableProgressParentFile,

    .now = vtableNow,
    .clockResolution = vtableClockResolution,
    .sleep = vtableSleep,

    .random = vtableRandom,
    .randomSecure = vtableRandomSecure,

    .netListenIp = vtableNetListenIp,
    .netAccept = vtableNetAccept,
    .netBindIp = vtableNetBindIp,
    .netConnectIp = vtableNetConnectIp,
    .netListenUnix = vtableNetListenUnix,
    .netConnectUnix = vtableNetConnectUnix,
    .netSocketCreatePair = vtableNetSocketCreatePair,
    .netWriteFile = vtableNetWriteFile,
    .netClose = vtableNetClose,
    .netShutdown = vtableNetShutdown,
    .netInterfaceNameResolve = vtableNetInterfaceNameResolve,
    .netInterfaceName = vtableNetInterfaceName,
    .netLookup = vtableNetLookup,
};
