//! main is the dnu usermode wasm shim: it reads the module and WASI inputs
//! from its mounted filesystem, runs the module with zwasm, and writes stdout,
//! stderr, and the guest exit code back out. It exits with the wasm program's
//! exit code (0 on clean termination).

const std = @import("std");
const user = @import("dnu/user");
const posix = @import("dnu/svc").posix;
const zwasm = @import("zwasm");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

const exit_no_boot: u8 = 0x10;
const exit_no_caps: u8 = 0x11;
const exit_sandbox: u8 = 0x12;
const exit_no_fs: u8 = 0x13;
const exit_read: u8 = 0x14;
const exit_run: u8 = 0x15;
const exit_write: u8 = 0x16;

fn main(init: user.Init) !void {
    const boot_cfg = init.boot orelse user.exit(exit_no_boot);
    const caps = init.caps orelse user.exit(exit_no_caps);
    var sb: user.sandbox.Sandbox = undefined;
    sb.init(caps, init.io, boot_cfg) catch |err| switch (err) {
        error.BadConfig => user.exit(0x1a),
        error.NoIdentity => user.exit(0x1b),
        error.MissingRegion => user.exit(0x1c),
        error.MemMountFailed => user.exit(0x1d),
        error.FsQueue => user.exit(0x1e),
        error.FsBadReply => user.exit(0x20),
        error.FsFuseError => user.exit(0x21),
        error.FsQueueFull => user.exit(0x22),
        error.FsStart => user.exit(0x23),
        else => user.exit(exit_sandbox),
    };
    const vfs = sb.vfsClient() orelse user.exit(exit_no_fs);

    var arena = std.heap.ArenaAllocator.init(sb.pool.allocator());
    defer arena.deinit();
    const alloc = arena.allocator();

    var fs_client = posix.Client.init(alloc, init.io, vfs) catch user.exit(exit_no_fs);
    const fs = &fs_client;

    const module_bytes = readAll(fs, init.io, alloc, "/module.wasm") catch user.exit(exit_read);
    const args_raw = readAll(fs, init.io, alloc, "/args") catch &[_]u8{};
    const env_raw = readAll(fs, init.io, alloc, "/env") catch &[_]u8{};
    const stdin_data = readAll(fs, init.io, alloc, "/stdin") catch &[_]u8{};

    const args = splitNul(alloc, args_raw) catch user.exit(exit_read);
    const env_pairs = splitNul(alloc, env_raw) catch user.exit(exit_read);
    var envs = alloc.alloc(zwasm.WasiConfig.Env, env_pairs.len) catch user.exit(exit_read);
    for (env_pairs, 0..) |line, i| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse user.exit(exit_read);
        envs[i] = .{ .name = line[0..eq], .value = line[eq + 1 ..] };
    }

    var eng = zwasm.Engine.init(alloc, .{}) catch user.exit(exit_run);
    defer eng.deinit();
    var mod = eng.compile(module_bytes) catch {
        _ = writeAll(fs, init.io, "/stderr", "wasm: compile failed\n") catch {};
        user.exit(1);
    };
    defer mod.deinit();

    var lk = zwasm.Linker.init(&eng);
    defer lk.deinit();
    lk.defineWasi(.{
        .args = args,
        .envs = envs,
        .io = null,
    }) catch user.exit(exit_run);

    var stdout_buf: std.ArrayList(u8) = .empty;
    var stderr_buf: std.ArrayList(u8) = .empty;
    var fs_ctx = FsCtx{ .fs = fs, .io = init.io, .alloc = alloc };
    if (lk.wasi_host) |host| {
        host.stdout_buffer = &stdout_buf;
        host.stderr_buffer = &stderr_buf;
        host.capture_alloc = alloc;
        host.fs_ops = .{
            .ctx = &fs_ctx,
            .open = fsOpen,
            .read = fsRead,
            .write = fsWrite,
            .stat_fd = fsStat,
            .close = fsClose,
            .unlink = fsUnlink,
            .mkdir = fsMkdir,
        };
        _ = host.addPreopen(0, "/") catch user.exit(exit_run);
        if (stdin_data.len > 0) host.stdin_bytes = stdin_data;
    }

    var exit_code: u32 = 0;
    if (lk.instantiate(&mod, .{})) |*inst_ptr| {
        var inst = inst_ptr.*;
        defer inst.deinit();
        inst.invoke("_start", &.{}, &.{}) catch |err| {
            if (lk.wasi_host) |host| {
                if (host.exit_code) |code| {
                    exit_code = code;
                } else {
                    const msg = std.fmt.allocPrint(alloc, "wasm: trap: {s}\n", .{@errorName(err)}) catch "wasm: trap\n";
                    stderr_buf.appendSlice(alloc, msg) catch {};
                    exit_code = 1;
                }
            } else {
                exit_code = 1;
            }
        };
        if (lk.wasi_host) |host| {
            if (host.exit_code) |code| exit_code = code;
        }
    } else |err| {
        const msg = std.fmt.allocPrint(alloc, "wasm: instantiate failed: {s}\n", .{@errorName(err)}) catch "wasm: instantiate failed\n";
        writeAll(fs, init.io, "/stderr", msg) catch user.exit(exit_write);
        user.exit(exit_run);
    }

    writeAll(fs, init.io, "/stdout", stdout_buf.items) catch user.exit(exit_write);
    writeAll(fs, init.io, "/stderr", stderr_buf.items) catch user.exit(exit_write);
    user.exit(if (exit_code > 255) 255 else exit_code);
}

fn splitNul(alloc: std.mem.Allocator, raw: []const u8) ![][]const u8 {
    if (raw.len == 0) return &.{};
    var out = std.array_list.Managed([]const u8).init(alloc);
    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |part| {
        if (part.len == 0) continue;
        try out.append(part);
    }
    return out.toOwnedSlice();
}

fn readAll(fs: *posix.Client, io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const fd = fs.open(io, posix.at_fdcwd, path, posix.O.RDONLY);
    if (fd < 0) return error.OpenFailed;
    defer _ = fs.close(io, fd);
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    while (true) {
        const n = fs.read(io, fd, 1 << 20);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(fs.bulkReply());
    }
    return out.toOwnedSlice();
}

fn writeAll(fs: *posix.Client, io: std.Io, path: []const u8, bytes: []const u8) !void {
    const fd = fs.open(io, posix.at_fdcwd, path, posix.O.WRONLY | posix.O.CREAT | posix.O.TRUNC);
    if (fd < 0) return error.OpenFailed;
    defer _ = fs.close(io, fd);
    var off: usize = 0;
    while (off < bytes.len) {
        const chunk = @min(bytes.len - off, fs.bulkBuffer().len);
        @memcpy(fs.bulkBuffer()[0..chunk], bytes[off..][0..chunk]);
        const wrote = fs.writeBulk(io, fd, @intCast(chunk));
        if (wrote <= 0) return error.WriteFailed;
        off += @intCast(wrote);
    }
}

const FsCtx = struct {
    fs: *posix.Client,
    io: std.Io,
    alloc: std.mem.Allocator,
};

fn absPath(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len > 0 and path[0] == '/') return alloc.dupe(u8, path);
    return std.fmt.allocPrint(alloc, "/{s}", .{path});
}

fn fsOpen(ctx: *anyopaque, path: []const u8, write: bool, create: bool, trunc: bool, excl: bool, directory: bool) anyerror!i32 {
    const c: *FsCtx = @ptrCast(@alignCast(ctx));
    const abs = try absPath(c.alloc, path);
    defer c.alloc.free(abs);
    var flags: u32 = if (write) posix.O.RDWR else posix.O.RDONLY;
    if (create) flags |= posix.O.CREAT;
    if (trunc) flags |= posix.O.TRUNC;
    if (excl) flags |= posix.O.EXCL;
    if (directory) flags |= posix.O.DIRECTORY;
    const fd = c.fs.open(c.io, posix.at_fdcwd, abs, flags);
    if (fd < 0) return error.OpenFailed;
    return @intCast(fd);
}

fn fsRead(ctx: *anyopaque, fd: i32, offset: u64, buf: []u8) anyerror!usize {
    const c: *FsCtx = @ptrCast(@alignCast(ctx));
    const n = c.fs.pread(c.io, fd, offset, @intCast(@min(buf.len, 1 << 20)));
    if (n < 0) return error.ReadFailed;
    const got = c.fs.bulkReply();
    const take = @min(got.len, buf.len);
    @memcpy(buf[0..take], got[0..take]);
    return take;
}

fn fsWrite(ctx: *anyopaque, fd: i32, offset: u64, data: []const u8) anyerror!usize {
    const c: *FsCtx = @ptrCast(@alignCast(ctx));
    var done: usize = 0;
    while (done < data.len) {
        const chunk = @min(data.len - done, c.fs.bulkBuffer().len);
        @memcpy(c.fs.bulkBuffer()[0..chunk], data[done..][0..chunk]);
        const wrote = c.fs.pwriteBulk(c.io, fd, offset + done, @intCast(chunk));
        if (wrote <= 0) return error.WriteFailed;
        done += @intCast(wrote);
    }
    return done;
}

fn fsStat(ctx: *anyopaque, fd: i32, out: *zwasm.wasi.host.FsStat) anyerror!void {
    const c: *FsCtx = @ptrCast(@alignCast(ctx));
    if (c.fs.fstat(c.io, fd) < 0) return error.StatFailed;
    const reply = c.fs.reply();
    var st: posix.Stat = undefined;
    @memcpy(std.mem.asBytes(&st), reply[0..@sizeOf(posix.Stat)]);
    const kind: zwasm.wasi.preview1.Filetype = switch (@as(posix.Kind, @fromBackingInt(st.kind))) {
        .directory => .directory,
        .symlink => .symbolic_link,
        .char_device => .character_device,
        .block_device => .block_device,
        .fifo, .socket => .unknown,
        else => .regular_file,
    };
    out.* = .{ .filetype = kind, .size = st.size };
}

fn fsClose(ctx: *anyopaque, fd: i32) void {
    const c: *FsCtx = @ptrCast(@alignCast(ctx));
    _ = c.fs.close(c.io, fd);
}

fn fsUnlink(ctx: *anyopaque, path: []const u8) anyerror!void {
    const c: *FsCtx = @ptrCast(@alignCast(ctx));
    const abs = try absPath(c.alloc, path);
    defer c.alloc.free(abs);
    if (c.fs.unlink(c.io, posix.at_fdcwd, abs) < 0) return error.UnlinkFailed;
}

fn fsMkdir(ctx: *anyopaque, path: []const u8) anyerror!void {
    const c: *FsCtx = @ptrCast(@alignCast(ctx));
    const abs = try absPath(c.alloc, path);
    defer c.alloc.free(abs);
    if (c.fs.mkdir(c.io, posix.at_fdcwd, abs, 0o755) < 0) return error.MkdirFailed;
}

comptime {
    user.entrypointBoot(&main);
}
