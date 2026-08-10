const std = @import("std");
const builtin = @import("builtin");

// CID represents a 256-bit content identifier matching stores.CID
pub const CID = u256;

comptime {
    if (builtin.cpu.arch != .wasm32 and builtin.cpu.arch != .wasm64) {
        @compileError("harness.zig must be compiled for a WebAssembly target");
    }
}

extern "env" fn sys_spawn(op_name_ptr: [*]const u8, op_name_len: u32, input_ptr: [*]const u8, out_job_id_ptr: [*]u32) u32;
extern "env" fn sys_inspect(job_id: u32, out_ptr: [*]u8) u32;
extern "env" fn sys_cancel(job_id: u32) u32;
extern "env" fn sys_yield(watching_ptr: [*]const u32, changed_ptr: [*]u8, len: u32) u32;
extern "env" fn sys_post(data_ptr: [*]const u8, data_len: u32, out_cid_ptr: [*]u8) u32;
extern "env" fn sys_get(cid_ptr: [*]const u8, out_buf_ptr: [*]u8, out_buf_len: u32, out_len_ptr: [*]u32) u32;

pub const JobState = enum(u8) {
    running = 0,
    done = 1,
};

pub const Error = error{
    SyscallFailed,
};

pub const Harness = struct {
    pub fn init() Harness {
        return .{};
    }

    pub fn spawn(self: Harness, op_name: []const u8, input: []const u8) !u32 {
        _ = self;
        var job_id: u32 = undefined;
        const job_id_ptr: [*]u32 = @ptrCast(&job_id);
        const err = sys_spawn(op_name.ptr, @intCast(op_name.len), input.ptr, job_id_ptr);
        if (err != 0) return error.SyscallFailed;
        return job_id;
    }

    pub fn inspect(self: Harness, job_id: u32) !JobState {
        _ = self;
        var out: u8 = 0;
        const out_ptr: [*]u8 = @ptrCast(&out);
        const err = sys_inspect(job_id, out_ptr);
        if (err != 0) return error.SyscallFailed;
        return @enumFromInt(out);
    }

    pub fn cancel(self: Harness, job_id: u32) !void {
        _ = self;
        const err = sys_cancel(job_id);
        if (err != 0) return error.SyscallFailed;
    }

    pub fn yield(self: Harness, watching: []const u32, changed: []bool) !void {
        _ = self;
        std.debug.assert(watching.len == changed.len);
        const changed_ptr: [*]u8 = @ptrCast(changed.ptr);
        const err = sys_yield(watching.ptr, changed_ptr, @intCast(watching.len));
        if (err != 0) return error.SyscallFailed;
    }

    pub fn post(self: Harness, data: []const u8) !CID {
        _ = self;
        var cid: CID = undefined;
        const out_cid_ptr: [*]u8 = @ptrCast(std.mem.asBytes(&cid));
        const err = sys_post(data.ptr, @intCast(data.len), out_cid_ptr);
        if (err != 0) return error.SyscallFailed;
        return cid;
    }

    pub fn get(self: Harness, cid: CID, out_buf: []u8) !u32 {
        _ = self;
        var out_len: u32 = 0;
        const out_len_ptr: [*]u32 = @ptrCast(&out_len);
        const cid_bytes = std.mem.asBytes(&cid);
        const err = sys_get(@ptrCast(cid_bytes.ptr), out_buf.ptr, @intCast(out_buf.len), out_len_ptr);
        if (err != 0) return error.SyscallFailed;
        return out_len;
    }
};
