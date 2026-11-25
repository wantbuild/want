//! sandbox_bench measures the cost of intercepting one syscall.
//!
//! Run with `zig build sandbox-bench` (use `-Doptimize=ReleaseFast` for
//! meaningful numbers). It spawns itself as the guest: with the `getpid-loop`
//! argument the process runs a tight `getpid` loop, and the sandbox's handler
//! records a timestamp at the first `getpid` and at a trailing `getppid`
//! marker, so the clock is read only twice and not once per intercepted
//! syscall. Dividing the interval by the loop count gives the cost of one
//! syscall round trip (ptrace entry stop + the real syscall + exit stop).
//!
//! A native run of the same guest (no ptrace) is timed for comparison, using
//! the N and N=0 wall-clock difference to remove process startup.
//!
//! The guest is the benchmark binary itself, so no extra artifact is needed.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const linux = std.os.linux;
const sandbox = @import("root.zig");

const SYS_getpid: u32 = @backingInt(linux.SYS.getpid);
const SYS_getppid: u32 = @backingInt(linux.SYS.getppid);

const default_n: usize = 200_000;
const reps: usize = 5;

fn nowNs() i128 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// numZ formats `n` into `buf` and NUL-terminates it in place.
fn numZ(buf: []u8, n: usize) [:0]const u8 {
    const s = std.fmt.bufPrint(buf, "{d}", .{n}) catch unreachable;
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

/// The guest loop. `getppid` at the end is a marker so the handler can record
/// the end of the measured window without a clock read per syscall.
fn getpidGuest(n: usize) noreturn {
    var i: usize = 0;
    var acc: i32 = 0;
    while (i < n) : (i += 1) acc +%= linux.getpid();
    acc +%= linux.getppid();
    std.mem.doNotOptimizeAway(acc);
    linux.exit(0);
}

const Measure = struct {
    count: usize = 0,
    first_ns: i128 = 0,
    last_ns: i128 = 0,
};

fn getpidHandler(
    ctx_ptr: ?*anyopaque,
    nr: u32,
    mem: sandbox.Handler.GuestMemory,
    args: [6]u64,
) sandbox.Handler.Action {
    _ = mem;
    _ = args;
    const m: *Measure = @ptrCast(@alignCast(ctx_ptr.?));
    switch (nr) {
        SYS_getpid => {
            if (m.count == 0) m.first_ns = nowNs();
            m.count += 1;
        },
        SYS_getppid => {
            if (m.count != 0 and m.last_ns == 0) m.last_ns = nowNs();
        },
        else => {},
    }
    return .proceed;
}

/// The exe path is not NUL-terminated by readlink, so this returns an owned
/// NUL-terminated copy.
fn selfExe(alloc: std.mem.Allocator) ![:0]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const rc = linux.readlink("/proc/self/exe", &buf, buf.len);
    if (linux.errno(rc) != .SUCCESS) return error.ReadlinkFailed;
    const out = try alloc.allocSentinel(u8, buf[0..rc].len, 0);
    @memcpy(out, buf[0..rc]);
    return out;
}

/// sandboxPerSyscall runs the guest under the sandbox and returns the interval
/// between the first `getpid` entry and the `getppid` marker divided by the
/// number of intercepted calls.
fn sandboxPerSyscall(exe: [:0]const u8, n: usize) !i128 {
    var n_buf: [32]u8 = undefined;
    const n_str = numZ(&n_buf, n);

    var m: Measure = .{};
    var box = try sandbox.Sandbox.init(.{
        .argv = &.{ exe, "getpid-loop", n_str },
    }, .{ .ctx = &m, .callback = getpidHandler });
    defer box.teardown();

    try box.run();
    if (m.count < 1 or m.last_ns <= m.first_ns) return error.MeasureFailed;
    return @divTrunc(m.last_ns - m.first_ns, @as(i128, @intCast(m.count)));
}

/// nativeRun forks and execs the guest without ptrace and returns the wall
/// time until it exits.
fn nativeRun(exe: [:0]const u8, n: usize) !i128 {
    var n_buf: [32]u8 = undefined;
    const n_str = numZ(&n_buf, n);
    const argv = [_:null]?[*:0]const u8{ exe.ptr, "getpid-loop", n_str.ptr };
    const envp = [_:null]?[*:0]const u8{};

    const start = nowNs();
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    const pid: posix.pid_t = @intCast(rc);
    if (pid == 0) {
        _ = linux.execve(exe.ptr, &argv, @ptrCast(&envp));
        linux.exit(127);
    }

    var status: i32 = 0;
    while (true) {
        const w = linux.waitpid(pid, &status, 0);
        switch (linux.errno(w)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
    return nowNs() - start;
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const args = try init.minimal.args.toSlice(alloc);
    defer alloc.free(args);

    if (args.len >= 3 and std.mem.eql(u8, args[1], "getpid-loop")) {
        const n = std.fmt.parseInt(usize, args[2], 10) catch 0;
        getpidGuest(n);
    }

    const exe = try selfExe(alloc);
    defer alloc.free(exe);

    const n = if (args.len >= 2)
        std.fmt.parseInt(usize, args[1], 10) catch default_n
    else
        default_n;

    std.debug.print("sandbox syscall benchmark ({s})\n", .{@tagName(builtin.mode)});
    std.debug.print("  guest: getpid x {d}, {d} repetitions (lowest run)\n", .{ n, reps });

    var best_sandbox: i128 = std.math.maxInt(i128);
    var best_native: i128 = std.math.maxInt(i128);
    var r: usize = 0;
    while (r < reps) : (r += 1) {
        const sandboxed = try sandboxPerSyscall(exe, n);
        if (sandboxed < best_sandbox) best_sandbox = sandboxed;

        const base = try nativeRun(exe, 0);
        const total = try nativeRun(exe, n);
        const native = @divTrunc(total - base, @as(i128, @intCast(n)));
        if (native < best_native) best_native = native;
    }

    std.debug.print("  sandboxed: {d} ns/syscall (ptrace entry + syscall + exit)\n", .{best_sandbox});
    std.debug.print("  native:    {d} ns/syscall\n", .{best_native});
    std.debug.print("  overhead:  {d} ns/syscall\n", .{best_sandbox - best_native});
}
