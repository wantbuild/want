//! fs adapts the launch handoff's virtio-fs service to `std.Io`.
//!
//! The handoff tags one mount as the root virtio-fs service; the userspace
//! entry builds an `Fs` over that region and installs it on the `std.Io`
//! interface. The adapter keeps its own fixed handle table and staging
//! buffer, so it works in a boot guest that has no allocator yet. It talks
//! FUSE directly to the `virtiofs.Client`, so every operation is an ordinary
//! virtio-fs request and repeated operations (including concurrent tasks
//! serialized by the adapter lock) work against the same service.

const std = @import("std");
const virtiofs = @import("dnu/svc").virtiofs;

const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;

/// path_max bounds a path the adapter accepts.
pub const path_max = 512;
/// max_handles bounds the open Dir/File handles the adapter keeps.
pub const max_handles = 48;
/// at_fdcwd is POSIX's cwd handle value. Freestanding builds have a
/// zero-sized `Dir.Handle`/`File.Handle`, so the adapter also keeps explicit
/// tiny stacks of the handles it returned and uses the top of the matching
/// stack for operations on that kind of handle.
const at_fdcwd_i32: i32 = -100;
const handle_base: i32 = 3;

const O = struct {
    const RDONLY: u32 = 0;
    const WRONLY: u32 = 1;
    const RDWR: u32 = 2;
    const CREAT: u32 = 0o100;
    const EXCL: u32 = 0o200;
    const TRUNC: u32 = 0o1000;
};

const Handle = struct {
    used: bool = false,
    nodeid: u64 = 0,
    fh: u64 = 0,
    dir: bool = false,
    readable: bool = true,
    writable: bool = false,
    offset: u64 = 0,
    path_len: u16 = 0,
    path: [path_max]u8 = @splat(0),
};

const Resolved = struct {
    nodeid: u64,
    attr: virtiofs.Attr,
};

/// Fs is the `std.Io` filesystem over one virtio-fs service region. It is
/// stored in the entry's frame, so its address stays fixed for the life of the
/// program.
pub const Fs = struct {
    vfs: virtiofs.Client,
    lock: Io.Mutex = .init,
    handles: [max_handles]Handle = undefined,
    dir_stack: [max_handles]u8 = undefined,
    dir_depth: u8 = 0,
    file_stack: [max_handles]u8 = undefined,
    file_depth: u8 = 0,
    cwd: [path_max]u8 = undefined,
    cwd_len: u16 = 1,

    /// init wraps `region` as the virtio-fs service region with `phys` as its
    /// device-visible base. The FUSE handshake is separate (`start`), so a
    /// failed handshake leaves the caller free to keep the interface failing.
    pub fn init(self: *Fs, region: []u8, phys: u64) !void {
        if (region.len < virtiofs.Layout.total) return error.RegionTooSmall;
        const queue = try virtiofs.Queue.init(virtiofs.Layout.ring(region), virtiofs.Layout.num);
        self.vfs = virtiofs.Client.init(
            queue,
            virtiofs.Layout.req(region),
            virtiofs.Layout.resp(region),
            virtiofs.Layout.reqAddr(phys),
            virtiofs.Layout.respAddr(phys),
        );
        self.vfs.same_process = false;
        self.lock = .init;
        for (&self.handles) |*h| h.used = false;
        self.dir_depth = 0;
        self.file_depth = 0;
        self.cwd[0] = '/';
        self.cwd_len = 1;
    }

    /// start performs the FUSE INIT handshake.
    pub fn start(self: *Fs, io: Io) !void {
        try self.vfs.start(io);
    }

    fn hasIntHandle(comptime H: type) bool {
        return @sizeOf(H) != 0;
    }

    fn makeDir(value: i32) Dir {
        if (comptime !hasIntHandle(Dir.Handle)) return .{ .handle = {} };
        return .{ .handle = @intCast(value) };
    }

    fn makeFile(value: i32) File {
        if (comptime !hasIntHandle(File.Handle)) return .{ .handle = {}, .flags = .{ .nonblocking = false } };
        return .{ .handle = @intCast(value), .flags = .{ .nonblocking = false } };
    }

    fn castLikelyInt(comptime T: type, value: u64) T {
        return switch (@typeInfo(T)) {
            .void => {},
            .int => |info| if (info.bits == 0) 0 else @intCast(value),
            else => @compileError("unsupported integer type"),
        };
    }

    fn permsFromMode(mode: u32) File.Permissions {
        if (@sizeOf(File.Permissions) == 0) return .default_file;
        return @fromBackingInt(@intCast(mode & 0o7777));
    }

    // -- error and stat helpers ---------------------------------------------

    fn fuseErrno(self: *Fs, err: anyerror) i32 {
        if (err == error.FuseError) return self.vfs.last_err;
        return switch (err) {
            error.NameTooLong => -36,
            error.OutOfMemory, error.QueueFull => -12,
            error.BadReply, error.BadVersion => -5,
            error.FileNotFound => -2,
            error.AccessDenied => -13,
            error.PermissionDenied => -1,
            error.PathAlreadyExists => -17,
            error.NotDir => -20,
            error.IsDir => -21,
            error.NoSpaceLeft => -28,
            error.ReadOnlyFileSystem => -30,
            error.SymLinkLoop => -40,
            else => -5,
        };
    }

    fn mapPathErr(self: *Fs, err: anyerror, fallback: anyerror) anyerror {
        return switch (self.fuseErrno(err)) {
            -1 => error.PermissionDenied,
            -2 => error.FileNotFound,
            -5 => error.InputOutput,
            -12 => error.SystemResources,
            -13 => error.AccessDenied,
            -17 => error.PathAlreadyExists,
            -18 => error.CrossDevice,
            -20 => error.NotDir,
            -21 => error.IsDir,
            -28 => error.NoSpaceLeft,
            -30 => error.ReadOnlyFileSystem,
            -36 => error.NameTooLong,
            -39 => error.DirNotEmpty,
            -40 => error.SymLinkLoop,
            else => fallback,
        };
    }

    /// copyBytes copies with compile-time-sized chunks so ReleaseSmall does
    /// not fall back to compiler_rt's byte-at-a-time `memcpySmall` for a
    /// dynamic `@memcpy`.
    fn copyBytes(dst: []u8, src: []const u8) void {
        var i: usize = 0;
        while (dst.len - i >= 65536) : (i += 65536) {
            @memcpy(dst[i..][0..65536], src[i..][0..65536]);
        }
        while (dst.len - i >= 64) : (i += 64) {
            @memcpy(dst[i..][0..64], src[i..][0..64]);
        }
        while (i < dst.len) : (i += 1) dst[i] = src[i];
    }

    fn mapStatErr(self: *Fs, err: anyerror) File.StatError {
        return switch (self.fuseErrno(err)) {
            -12 => error.SystemResources,
            -13, -1 => error.AccessDenied,
            else => error.Streaming,
        };
    }

    fn mapReadErr(self: *Fs, err: anyerror) File.ReadPositionalError {
        return switch (self.fuseErrno(err)) {
            -12 => error.SystemResources,
            -13, -1 => error.AccessDenied,
            -20, -21 => error.IsDir,
            else => error.InputOutput,
        };
    }

    fn mapWriteErr(self: *Fs, err: anyerror) File.WritePositionalError {
        return switch (self.fuseErrno(err)) {
            -12 => error.SystemResources,
            -1 => error.PermissionDenied,
            -13 => error.AccessDenied,
            -28 => error.NoSpaceLeft,
            -30 => error.AccessDenied,
            else => error.InputOutput,
        };
    }

    fn mapSeekErr(self: *Fs, err: anyerror) File.SeekError {
        return switch (self.fuseErrno(err)) {
            -13, -1 => error.AccessDenied,
            else => error.Unseekable,
        };
    }

    fn mapSyncErr(self: *Fs, err: anyerror) File.SyncError {
        return switch (self.fuseErrno(err)) {
            -13, -1 => error.AccessDenied,
            -28 => error.NoSpaceLeft,
            else => error.InputOutput,
        };
    }

    fn mapSetLengthErr(self: *Fs, err: anyerror) File.SetLengthError {
        return switch (self.fuseErrno(err)) {
            -13 => error.AccessDenied,
            -1 => error.PermissionDenied,
            -30 => error.AccessDenied,
            else => error.InputOutput,
        };
    }

    fn mapPermsErr(self: *Fs, err: anyerror) File.SetPermissionsError {
        return switch (self.fuseErrno(err)) {
            -2 => error.FileNotFound,
            -1 => error.PermissionDenied,
            -13 => error.AccessDenied,
            -12 => error.SystemResources,
            -30 => error.ReadOnlyFileSystem,
            -40 => error.SymLinkLoop,
            else => error.InputOutput,
        };
    }

    fn mapOwnerErr(self: *Fs, err: anyerror) File.SetOwnerError {
        return switch (self.fuseErrno(err)) {
            -2 => error.FileNotFound,
            -1 => error.PermissionDenied,
            -13 => error.AccessDenied,
            -12 => error.SystemResources,
            -30 => error.ReadOnlyFileSystem,
            -40 => error.SymLinkLoop,
            else => error.InputOutput,
        };
    }

    fn mapTimestampErr(self: *Fs, err: anyerror) File.SetTimestampsError {
        return switch (self.fuseErrno(err)) {
            -1, -13 => error.PermissionDenied,
            -30 => error.ReadOnlyFileSystem,
            else => error.AccessDenied,
        };
    }

    fn modeOf(perms: File.Permissions, default: u32) u32 {
        if (@sizeOf(File.Permissions) == 0) return default;
        const m: u32 = @intCast(@backingInt(perms));
        return if (m == 0) default else m;
    }

    fn toStat(attr: virtiofs.Attr) File.Stat {
        const ns_per_s: u64 = 1_000_000_000;
        const kind: File.Kind = switch (attr.mode & 0o170000) {
            0o040000 => .directory,
            0o120000 => .sym_link,
            0o100000 => .file,
            0o020000 => .character_device,
            0o060000 => .block_device,
            0o010000 => .named_pipe,
            0o140000 => .unix_domain_socket,
            else => .unknown,
        };
        const at = Io.Timestamp.fromNanoseconds(@intCast(attr.atime * ns_per_s + attr.atimensec));
        const mt = Io.Timestamp.fromNanoseconds(@intCast(attr.mtime * ns_per_s + attr.mtimensec));
        const ct = Io.Timestamp.fromNanoseconds(@intCast(attr.ctime * ns_per_s + attr.ctimensec));
        return .{
            .inode = castLikelyInt(File.INode, attr.ino),
            .nlink = castLikelyInt(File.NLink, attr.nlink),
            .size = attr.size,
            .permissions = permsFromMode(attr.mode),
            .kind = kind,
            .atime = at,
            .mtime = mt,
            .ctime = ct,
            .block_size = if (attr.blksize == 0) 4096 else attr.blksize,
        };
    }

    // -- path and handle helpers --------------------------------------------

    fn normalizeInto(out: *[path_max]u8, base: []const u8, sub: []const u8) ![]const u8 {
        out[0] = '/';
        var len: usize = 1;
        var stack: [128]usize = undefined;
        var depth: usize = 0;
        if (sub.len != 0 and sub[0] == '/') {
            try addTokens(out, sub, &len, &stack, &depth);
        } else {
            try addTokens(out, base, &len, &stack, &depth);
            try addTokens(out, sub, &len, &stack, &depth);
        }
        return out[0..len];
    }

    fn addTokens(out: *[path_max]u8, src: []const u8, len: *usize, stack: *[128]usize, depth: *usize) !void {
        var it = std.mem.tokenizeScalar(u8, src, '/');
        while (it.next()) |tok| {
            if (std.mem.eql(u8, tok, ".")) continue;
            if (std.mem.eql(u8, tok, "..")) {
                if (depth.* != 0) {
                    depth.* -= 1;
                    len.* = stack[depth.*];
                }
                continue;
            }
            if (depth.* == stack.len) return error.NameTooLong;
            const prev = len.*;
            if (len.* > 1) {
                if (len.* >= out.len) return error.NameTooLong;
                out[len.*] = '/';
                len.* += 1;
            }
            if (len.* + tok.len > out.len) return error.NameTooLong;
            @memcpy(out[len.*..][0..tok.len], tok);
            len.* += tok.len;
            stack[depth.*] = prev;
            depth.* += 1;
        }
    }

    fn splitPath(abs: []const u8) struct { parent: []const u8, name: []const u8 } {
        if (abs.len <= 1) return .{ .parent = "/", .name = "" };
        const slash = std.mem.lastIndexOfScalar(u8, abs, '/') orelse 0;
        return .{
            .parent = if (slash == 0) "/" else abs[0..slash],
            .name = abs[slash + 1 ..],
        };
    }

    fn lookupAbs(self: *Fs, io: Io, abs: []const u8, follow_final: bool, depth: usize) anyerror!Resolved {
        if (depth > 40) return error.SymLinkLoop;
        if (abs.len <= 1) {
            const a = try self.vfs.getattr(io, virtiofs.root_nodeid);
            return .{ .nodeid = virtiofs.root_nodeid, .attr = a.attr };
        }
        var cur: u64 = virtiofs.root_nodeid;
        var pos: usize = 0;
        while (pos < abs.len) {
            while (pos < abs.len and abs[pos] == '/') pos += 1;
            if (pos >= abs.len) break;
            const comp_start = pos;
            while (pos < abs.len and abs[pos] != '/') pos += 1;
            const name = abs[comp_start..pos];
            const is_last = pos >= abs.len;
            const e = try self.vfs.lookup(io, cur, name);
            if (e.attr.mode & 0o170000 == 0o120000 and (follow_final or !is_last)) {
                const target = try self.vfs.readlink(io, e.nodeid);
                if (target.len == 0 or target.len > path_max) return error.NameTooLong;
                var raw: [path_max * 2]u8 = undefined;
                var rlen: usize = 0;
                if (target[0] != '/') {
                    const prefix = abs[0..comp_start];
                    if (prefix.len > raw.len) return error.NameTooLong;
                    @memcpy(raw[0..prefix.len], prefix);
                    rlen = prefix.len;
                }
                if (rlen + target.len + (abs.len - pos) > raw.len) return error.NameTooLong;
                @memcpy(raw[rlen..][0..target.len], target);
                rlen += target.len;
                if (pos < abs.len) {
                    @memcpy(raw[rlen..][0 .. abs.len - pos], abs[pos..]);
                    rlen += abs.len - pos;
                }
                var rest_buf: [path_max]u8 = undefined;
                const rest = try normalizeInto(&rest_buf, "/", raw[0..rlen]);
                return self.lookupAbs(io, rest, follow_final, depth + 1);
            }
            cur = e.nodeid;
            if (is_last) return .{ .nodeid = e.nodeid, .attr = e.attr };
        }
        const a = try self.vfs.getattr(io, cur);
        return .{ .nodeid = cur, .attr = a.attr };
    }

    fn handleOfInt(self: *Fs, hv: i32) ?*Handle {
        if (hv < handle_base) return null;
        const idx: usize = @intCast(hv - handle_base);
        if (idx >= self.handles.len) return null;
        const h = &self.handles[idx];
        if (!h.used) return null;
        return h;
    }

    fn handleOfDir(self: *Fs, dir: Dir) ?*Handle {
        if (comptime hasIntHandle(Dir.Handle)) {
            const hv: i32 = @intCast(dir.handle);
            if (hv == at_fdcwd_i32) return null;
            return self.handleOfInt(hv);
        }
        if (self.dir_depth == 0) return null;
        return &self.handles[self.dir_stack[self.dir_depth - 1]];
    }

    fn handleOfFile(self: *Fs, file: File) ?*Handle {
        if (comptime hasIntHandle(File.Handle)) {
            return self.handleOfInt(@intCast(file.handle));
        }
        if (self.file_depth == 0) return null;
        return &self.handles[self.file_stack[self.file_depth - 1]];
    }

    fn dirBase(self: *Fs, dir: Dir) ?[]const u8 {
        if (comptime hasIntHandle(Dir.Handle)) {
            if (@as(i32, @intCast(dir.handle)) == at_fdcwd_i32) return self.cwd[0..self.cwd_len];
        } else if (self.dir_depth == 0) {
            return self.cwd[0..self.cwd_len];
        }
        const h = self.handleOfDir(dir) orelse return self.cwd[0..self.cwd_len];
        return h.path[0..h.path_len];
    }

    fn dirNode(self: *Fs, dir: Dir) ?u64 {
        if (comptime hasIntHandle(Dir.Handle)) {
            if (@as(i32, @intCast(dir.handle)) == at_fdcwd_i32) return virtiofs.root_nodeid;
        } else if (self.dir_depth == 0) {
            return virtiofs.root_nodeid;
        }
        const h = self.handleOfDir(dir) orelse return virtiofs.root_nodeid;
        return h.nodeid;
    }

    fn indexOf(self: *Fs, h: *Handle) usize {
        return (@intFromPtr(h) - @intFromPtr(&self.handles[0])) / @sizeOf(Handle);
    }

    fn pushStack(stack: *[max_handles]u8, depth: *u8, idx: usize) void {
        if (depth.* < max_handles) {
            stack[depth.*] = @intCast(idx);
            depth.* += 1;
        }
    }

    fn allocHandle(self: *Fs, path: []const u8, is_dir: bool) ?*Handle {
        if (path.len > path_max) return null;
        for (&self.handles, 0..) |*h, i| {
            if (h.used) continue;
            h.* = .{ .used = true };
            h.path_len = @intCast(path.len);
            @memcpy(h.path[0..path.len], path);
            if (is_dir) pushStack(&self.dir_stack, &self.dir_depth, i) else pushStack(&self.file_stack, &self.file_depth, i);
            return h;
        }
        return null;
    }

    fn valueOf(self: *Fs, h: *Handle) i32 {
        return handle_base + @as(i32, @intCast(self.indexOf(h)));
    }

    fn resolvePath(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, follow: bool, out: *[path_max]u8) anyerror!Resolved {
        const base = self.dirBase(dir) orelse return error.AccessDenied;
        const abs = try normalizeInto(out, base, sub_path);
        return self.lookupAbs(io, abs, follow, 0);
    }

    fn resolveParent(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, out_abs: *[path_max]u8, out_parent: *u64, out_name: *[]const u8) anyerror!void {
        const base = self.dirBase(dir) orelse return error.AccessDenied;
        const abs = try normalizeInto(out_abs, base, sub_path);
        const sp = splitPath(abs);
        if (sp.name.len == 0) return error.FileNotFound;
        const p = try self.lookupAbs(io, sp.parent, true, 0);
        out_parent.* = p.nodeid;
        out_name.* = sp.name;
    }

    fn nodeForPath(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, follow: bool, out: *[path_max]u8) anyerror!Resolved {
        return self.resolvePath(io, dir, sub_path, follow, out);
    }

    // -- directory operations -----------------------------------------------

    pub fn dirOpenDir(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, options: Dir.OpenOptions) Dir.OpenError!Dir {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.openDirLocked(io, dir, sub_path, options) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
    }

    fn openDirLocked(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, options: Dir.OpenOptions) anyerror!Dir {
        var buf: [path_max]u8 = undefined;
        const base = self.dirBase(dir) orelse return error.AccessDenied;
        const abs = try normalizeInto(&buf, base, sub_path);
        const r = try self.lookupAbs(io, abs, options.follow_symlinks, 0);
        if (r.attr.mode & 0o170000 != 0o040000) return error.NotDir;
        const o = try self.vfs.opendir(io, r.nodeid);
        const h = self.allocHandle(abs, true) orelse return error.SystemResources;
        h.nodeid = r.nodeid;
        h.fh = o.fh;
        h.dir = true;
        h.readable = true;
        h.writable = false;
        h.offset = 0;
        return makeDir(self.valueOf(h));
    }

    pub fn dirOpenFile(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, options: Dir.OpenFileOptions) File.OpenError!File {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var buf: [path_max]u8 = undefined;
        const base = self.dirBase(dir) orelse return error.AccessDenied;
        const abs = normalizeInto(&buf, base, sub_path) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        const r = self.lookupAbs(io, abs, options.follow_symlinks, 0) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        const is_dir = r.attr.mode & 0o170000 == 0o040000;
        if (r.attr.mode & 0o170000 == 0o120000 and !options.follow_symlinks) return error.SymLinkLoop;
        const write = options.mode != .read_only;
        if (is_dir) {
            if (!options.allow_directory or write) return error.IsDir;
            const o = self.vfs.opendir(io, r.nodeid) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
            const h = self.allocHandle(abs, false) orelse return error.SystemResources;
            h.nodeid = r.nodeid;
            h.fh = o.fh;
            h.dir = true;
            h.readable = true;
            h.writable = false;
            return makeFile(self.valueOf(h));
        }
        const flags: u32 = switch (options.mode) {
            .read_only => O.RDONLY,
            .write_only => O.WRONLY,
            .read_write => O.RDWR,
        };
        const o = self.vfs.open(io, r.nodeid, flags) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        const h = self.allocHandle(abs, false) orelse return error.SystemResources;
        h.nodeid = r.nodeid;
        h.fh = o.fh;
        h.dir = false;
        h.readable = options.mode != .write_only;
        h.writable = write;
        return makeFile(self.valueOf(h));
    }

    pub fn dirCreateFile(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, flags: Dir.CreateFileOptions) File.OpenError!File {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var buf: [path_max]u8 = undefined;
        const base = self.dirBase(dir) orelse return error.AccessDenied;
        const abs = normalizeInto(&buf, base, sub_path) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        const mode = modeOf(flags.permissions, 0o644);
        const open_flags: u32 = (if (flags.read) O.RDWR else O.WRONLY) |
            O.CREAT | (if (flags.exclusive) O.EXCL else 0) | (if (flags.truncate) O.TRUNC else 0);
        if (self.lookupAbs(io, abs, true, 0)) |r| {
            if (flags.exclusive) return error.PathAlreadyExists;
            if (r.attr.mode & 0o170000 == 0o040000) return error.IsDir;
            const o = self.vfs.open(io, r.nodeid, open_flags) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
            if (flags.truncate) {
                _ = self.vfs.setattr(io, r.nodeid, .{ .valid = virtiofs.Fatr.size, .size = 0 }) catch |err| {
                    return @errorCast(self.mapPathErr(err, error.InputOutput));
                };
            }
            const h = self.allocHandle(abs, false) orelse return error.SystemResources;
            h.nodeid = r.nodeid;
            h.fh = o.fh;
            h.dir = false;
            h.readable = flags.read;
            h.writable = true;
            return makeFile(self.valueOf(h));
        } else |err| {
            if (self.fuseErrno(err) != -2) return @errorCast(self.mapPathErr(err, error.FileNotFound));
        }
        const sp = splitPath(abs);
        if (sp.name.len == 0) return error.IsDir;
        const parent = self.lookupAbs(io, sp.parent, true, 0) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        const co = self.vfs.create(io, parent.nodeid, sp.name, open_flags, mode) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        const h = self.allocHandle(abs, false) orelse return error.SystemResources;
        h.nodeid = co.entry.nodeid;
        h.fh = co.open.fh;
        h.dir = false;
        h.readable = flags.read;
        h.writable = true;
        return makeFile(self.valueOf(h));
    }

    pub fn dirCreateDir(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, permissions: Dir.Permissions) Dir.CreateDirError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var abs_buf: [path_max]u8 = undefined;
        var parent: u64 = 0;
        var name: []const u8 = undefined;
        self.resolveParent(io, dir, sub_path, &abs_buf, &parent, &name) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        _ = self.vfs.mkdir(io, parent, name, modeOf(permissions, 0o755)) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
    }

    fn createDirPathLocked(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, permissions: Dir.Permissions) anyerror!Dir.CreatePathStatus {
        if (sub_path.len == 0) return error.BadPathName;
        var abs_buf: [path_max]u8 = undefined;
        const base = self.dirBase(dir) orelse return error.AccessDenied;
        const abs = try normalizeInto(&abs_buf, base, sub_path);
        if (abs.len <= 1) return .existed;
        const mode = modeOf(permissions, 0o755);
        var parent: u64 = virtiofs.root_nodeid;
        var status: Dir.CreatePathStatus = .existed;
        var i: usize = 1;
        while (i < abs.len) {
            const comp_start = i;
            var end = i;
            while (end < abs.len and abs[end] != '/') : (end += 1) {}
            const prefix = abs[0..end];
            const name = abs[comp_start..end];
            if (self.lookupAbs(io, prefix, true, 0)) |r| {
                if (r.attr.mode & 0o170000 != 0o040000) return error.NotDir;
                parent = r.nodeid;
            } else |err| {
                if (self.fuseErrno(err) != -2) return err;
                const e = try self.vfs.mkdir(io, parent, name, mode);
                parent = e.nodeid;
                status = .created;
            }
            i = end + 1;
        }
        return status;
    }

    pub fn dirCreateDirPath(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, permissions: Dir.Permissions) Dir.CreateDirPathError!Dir.CreatePathStatus {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.createDirPathLocked(io, dir, sub_path, permissions) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
    }

    pub fn dirCreateDirPathOpen(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, permissions: Dir.Permissions, options: Dir.OpenOptions) Dir.CreateDirPathOpenError!Dir {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        _ = self.createDirPathLocked(io, dir, sub_path, permissions) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        return self.openDirLocked(io, dir, sub_path, options) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
    }

    pub fn dirStat(self: *Fs, io: Io, dir: Dir) Dir.StatError!Dir.Stat {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const node = self.dirNode(dir) orelse return error.AccessDenied;
        const a = self.vfs.getattr(io, node) catch |err| return self.mapStatErr(err);
        return toStat(a.attr);
    }

    pub fn dirStatFile(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, options: Dir.StatFileOptions) Dir.StatFileError!Dir.Stat {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var buf: [path_max]u8 = undefined;
        const r = self.resolvePath(io, dir, sub_path, options.follow_symlinks, &buf) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        return toStat(r.attr);
    }

    pub fn dirAccess(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, options: Dir.AccessOptions) Dir.AccessError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var buf: [path_max]u8 = undefined;
        const r = self.resolvePath(io, dir, sub_path, options.follow_symlinks, &buf) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        const mask: u32 = @as(u32, if (options.read) 4 else 0) |
            @as(u32, if (options.write) 2 else 0) |
            @as(u32, if (options.execute) 1 else 0);
        self.vfs.access(io, r.nodeid, mask) catch |err| return @errorCast(self.mapPathErr(err, error.AccessDenied));
    }

    pub fn dirRead(self: *Fs, io: Io, r: *Dir.Reader, buffer: []Dir.Entry) Dir.Reader.Error!usize {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfDir(r.dir) orelse return error.Unexpected;
        if (!h.dir) return error.Unexpected;
        if (r.state == .reset) {
            h.offset = 0;
            r.state = .reading;
        }
        if (r.state == .finished) return 0;
        if (buffer.len == 0) return 0;
        const payload = self.vfs.readdir(io, h.nodeid, h.fh, h.offset, @intCast(@min(r.buffer.len, virtiofs.max_write))) catch |err| return @errorCast(self.mapPathErr(err, error.Unexpected));
        var off: usize = 0;
        var count: usize = 0;
        var name_used: usize = 0;
        var consumed = false;
        while (off + virtiofs.dirent_name_offset <= payload.len) {
            const d = virtiofs.get(virtiofs.Dirent, payload, off);
            const reclen = std.mem.alignForward(usize, virtiofs.dirent_name_offset + d.namelen, 8);
            if (reclen == 0 or off + reclen > payload.len) break;
            if (count == buffer.len) break;
            const name = payload[off + virtiofs.dirent_name_offset ..][0..d.namelen];
            off += reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
                h.offset = d.off;
                consumed = true;
                continue;
            }
            if (name_used + name.len > r.buffer.len) {
                if (count == 0) return error.Unexpected;
                break;
            }
            @memcpy(r.buffer[name_used..][0..name.len], name);
            buffer[count] = .{
                .name = r.buffer[name_used..][0..name.len],
                .kind = direntKind(d.type),
                .inode = castLikelyInt(File.INode, d.ino),
            };
            name_used += name.len;
            count += 1;
            h.offset = d.off;
            consumed = true;
        }
        if (!consumed) {
            r.state = .finished;
            return 0;
        }
        if (count == 0) return 0;
        return count;
    }

    pub fn dirClose(self: *Fs, io: Io, dirs: []const Dir) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        for (dirs) |dir| {
            const h = self.handleOfDir(dir) orelse continue;
            if (h.dir) self.vfs.releasedir(io, h.nodeid, h.fh) catch {} else self.vfs.release(io, h.nodeid, h.fh) catch {};
            if (comptime !hasIntHandle(Dir.Handle)) {
                if (self.dir_depth > 0) self.dir_depth -= 1;
            }
            h.used = false;
        }
    }

    pub fn dirRealPath(self: *Fs, io: Io, dir: Dir, out_buffer: []u8) Dir.RealPathError!usize {
        _ = io;
        const p = self.dirBase(dir) orelse return error.FileNotFound;
        if (p.len > out_buffer.len) return error.NameTooLong;
        @memcpy(out_buffer[0..p.len], p);
        return p.len;
    }

    pub fn dirRealPathFile(self: *Fs, io: Io, dir: Dir, path_name: []const u8, out_buffer: []u8) Dir.RealPathFileError!usize {
        _ = io;
        var buf: [path_max]u8 = undefined;
        const base = self.dirBase(dir) orelse return error.FileNotFound;
        const abs = normalizeInto(&buf, base, path_name) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        if (abs.len > out_buffer.len) return error.NameTooLong;
        @memcpy(out_buffer[0..abs.len], abs);
        return abs.len;
    }

    pub fn dirDeleteFile(self: *Fs, io: Io, dir: Dir, sub_path: []const u8) Dir.DeleteFileError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var abs_buf: [path_max]u8 = undefined;
        var parent: u64 = 0;
        var name: []const u8 = undefined;
        self.resolveParent(io, dir, sub_path, &abs_buf, &parent, &name) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        self.vfs.unlink(io, parent, name) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
    }

    pub fn dirDeleteDir(self: *Fs, io: Io, dir: Dir, sub_path: []const u8) Dir.DeleteDirError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var abs_buf: [path_max]u8 = undefined;
        var parent: u64 = 0;
        var name: []const u8 = undefined;
        self.resolveParent(io, dir, sub_path, &abs_buf, &parent, &name) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        self.vfs.rmdir(io, parent, name) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
    }

    pub fn dirRename(self: *Fs, io: Io, old_dir: Dir, old_sub_path: []const u8, new_dir: Dir, new_sub_path: []const u8) Dir.RenameError!void {
        self.renameImpl(io, old_dir, old_sub_path, new_dir, new_sub_path, 0) catch |err| return @errorCast(err);
    }

    pub fn dirRenamePreserve(self: *Fs, io: Io, old_dir: Dir, old_sub_path: []const u8, new_dir: Dir, new_sub_path: []const u8) Dir.RenamePreserveError!void {
        self.renameImpl(io, old_dir, old_sub_path, new_dir, new_sub_path, 1) catch |err| return @errorCast(err);
    }

    fn renameImpl(self: *Fs, io: Io, old_dir: Dir, old_sub_path: []const u8, new_dir: Dir, new_sub_path: []const u8, flags: u32) anyerror!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var old_buf: [path_max]u8 = undefined;
        var new_buf: [path_max]u8 = undefined;
        var op: u64 = 0;
        var np: u64 = 0;
        var oname: []const u8 = undefined;
        var nname: []const u8 = undefined;
        self.resolveParent(io, old_dir, old_sub_path, &old_buf, &op, &oname) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        self.resolveParent(io, new_dir, new_sub_path, &new_buf, &np, &nname) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        self.vfs.rename(io, op, oname, np, nname, flags) catch |err| {
            if (flags == 1 and self.fuseErrno(err) == -17) return error.PathAlreadyExists;
            return @errorCast(self.mapPathErr(err, error.FileNotFound));
        };
    }

    pub fn dirSymLink(self: *Fs, io: Io, dir: Dir, target_path: []const u8, sym_link_path: []const u8, flags: Dir.SymLinkFlags) Dir.SymLinkError!void {
        _ = flags;
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var abs_buf: [path_max]u8 = undefined;
        var parent: u64 = 0;
        var name: []const u8 = undefined;
        self.resolveParent(io, dir, sym_link_path, &abs_buf, &parent, &name) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        _ = self.vfs.symlink(io, parent, name, target_path) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
    }

    pub fn dirReadLink(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, buffer: []u8) Dir.ReadLinkError!usize {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var buf: [path_max]u8 = undefined;
        const r = self.resolvePath(io, dir, sub_path, false, &buf) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        const target = self.vfs.readlink(io, r.nodeid) catch |err| {
            if (self.fuseErrno(err) == -22) return error.NotLink;
            return @errorCast(self.mapPathErr(err, error.FileNotFound));
        };
        const n = @min(target.len, buffer.len);
        @memcpy(buffer[0..n], target[0..n]);
        return n;
    }

    pub fn dirSetOwner(self: *Fs, io: Io, dir: Dir, owner: ?File.Uid, group: ?File.Gid) Dir.SetOwnerError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const node = self.dirNode(dir) orelse return error.AccessDenied;
        return self.setOwnerNode(io, node, owner, group);
    }

    fn setOwnerNode(self: *Fs, io: Io, node: u64, owner: ?File.Uid, group: ?File.Gid) File.SetOwnerError!void {
        var in: virtiofs.SetattrIn = .{};
        if (comptime @sizeOf(File.Uid) != 0) {
            if (owner) |u| {
                in.valid |= virtiofs.Fatr.uid;
                in.uid = @intCast(u);
            }
        }
        if (comptime @sizeOf(File.Gid) != 0) {
            if (group) |g| {
                in.valid |= virtiofs.Fatr.gid;
                in.gid = @intCast(g);
            }
        }
        if (in.valid == 0) return;
        _ = self.vfs.setattr(io, node, in) catch |err| return self.mapOwnerErr(err);
    }

    pub fn dirSetFileOwner(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, owner: ?File.Uid, group: ?File.Gid, options: Dir.SetFileOwnerOptions) Dir.SetFileOwnerError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var buf: [path_max]u8 = undefined;
        const r = self.resolvePath(io, dir, sub_path, options.follow_symlinks, &buf) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        return self.setOwnerNode(io, r.nodeid, owner, group);
    }

    pub fn dirSetPermissions(self: *Fs, io: Io, dir: Dir, permissions: Dir.Permissions) Dir.SetPermissionsError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const node = self.dirNode(dir) orelse return error.AccessDenied;
        _ = self.vfs.setattr(io, node, .{ .valid = virtiofs.Fatr.mode, .mode = modeOf(permissions, 0o644) }) catch |err| return self.mapPermsErr(err);
    }

    pub fn dirSetFilePermissions(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, permissions: File.Permissions, options: Dir.SetFilePermissionsOptions) Dir.SetFilePermissionsError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var buf: [path_max]u8 = undefined;
        const r = self.resolvePath(io, dir, sub_path, options.follow_symlinks, &buf) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        _ = self.vfs.setattr(io, r.nodeid, .{ .valid = virtiofs.Fatr.mode, .mode = modeOf(permissions, 0o644) }) catch |err| return @errorCast(self.mapPermsErr(err));
    }

    pub fn dirSetTimestamps(self: *Fs, io: Io, dir: Dir, sub_path: []const u8, options: Dir.SetTimestampsOptions) Dir.SetTimestampsError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var buf: [path_max]u8 = undefined;
        const r = self.resolvePath(io, dir, sub_path, options.follow_symlinks, &buf) catch |err| return @errorCast(self.mapPathErr(err, error.AccessDenied));
        var in: virtiofs.SetattrIn = .{};
        applyTimestamp(&in, options.access_timestamp, true);
        applyTimestamp(&in, options.modify_timestamp, false);
        _ = self.vfs.setattr(io, r.nodeid, in) catch |err| return self.mapTimestampErr(err);
    }

    pub fn dirHardLink(self: *Fs, io: Io, old_dir: Dir, old_sub_path: []const u8, new_dir: Dir, new_sub_path: []const u8, options: Dir.HardLinkOptions) Dir.HardLinkError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var old_buf: [path_max]u8 = undefined;
        var new_buf: [path_max]u8 = undefined;
        const old = self.resolvePath(io, old_dir, old_sub_path, options.follow_symlinks, &old_buf) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        var parent: u64 = 0;
        var name: []const u8 = undefined;
        self.resolveParent(io, new_dir, new_sub_path, &new_buf, &parent, &name) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        _ = self.vfs.link(io, old.nodeid, parent, name) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
    }

    // -- file operations -----------------------------------------------------

    pub fn fileStat(self: *Fs, io: Io, file: File) File.StatError!File.Stat {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.AccessDenied;
        const a = self.vfs.getattr(io, h.nodeid) catch |err| return self.mapStatErr(err);
        return toStat(a.attr);
    }

    pub fn fileLength(self: *Fs, io: Io, file: File) File.LengthError!u64 {
        const st = try self.fileStat(io, file);
        return st.size;
    }

    pub fn fileClose(self: *Fs, io: Io, files: []const File) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        for (files) |file| {
            const h = self.handleOfFile(file) orelse continue;
            if (h.dir) self.vfs.releasedir(io, h.nodeid, h.fh) catch {} else self.vfs.release(io, h.nodeid, h.fh) catch {};
            if (comptime !hasIntHandle(File.Handle)) {
                if (self.file_depth > 0) self.file_depth -= 1;
            }
            h.used = false;
        }
    }

    fn readPositionalLocked(self: *Fs, io: Io, h: *Handle, data: []const []u8, start_offset: u64) File.ReadPositionalError!usize {
        if (h.dir) return error.IsDir;
        if (!h.readable) return error.NotOpenForReading;
        var total: usize = 0;
        var offset = start_offset;
        for (data) |dst| {
            var done: usize = 0;
            while (done < dst.len) {
                const want: u32 = @intCast(@min(dst.len - done, virtiofs.max_write));
                const payload = self.vfs.read(io, h.nodeid, h.fh, offset, want) catch |err| return self.mapReadErr(err);
                if (payload.len == 0) return total;
                const n = @min(payload.len, dst.len - done);
                copyBytes(dst[done..][0..n], payload[0..n]);
                done += n;
                offset += n;
                total += n;
                if (payload.len < want) break;
            }
        }
        return total;
    }

    pub fn fileReadPositional(self: *Fs, io: Io, file: File, data: []const []u8, offset: u64) File.ReadPositionalError!usize {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.InputOutput;
        return self.readPositionalLocked(io, h, data, offset);
    }

    fn writeSlice(self: *Fs, io: Io, h: *Handle, bytes: []const u8, offset: *u64, total: *usize) File.WritePositionalError!void {
        var i: usize = 0;
        while (i < bytes.len) {
            const n = @min(bytes.len - i, virtiofs.max_write);
            const wrote = self.vfs.write(io, h.nodeid, h.fh, offset.*, bytes[i..][0..n]) catch |err| return self.mapWriteErr(err);
            if (wrote == 0) return error.InputOutput;
            i += wrote;
            offset.* += wrote;
            total.* += wrote;
        }
    }

    fn writePositionalLocked(self: *Fs, io: Io, h: *Handle, header: []const u8, data: []const []const u8, splat: usize, start_offset: u64) File.WritePositionalError!usize {
        if (h.dir) return error.NotOpenForWriting;
        if (!h.writable) return error.NotOpenForWriting;
        var offset = start_offset;
        var total: usize = 0;
        if (header.len != 0) try self.writeSlice(io, h, header, &offset, &total);
        if (data.len != 0) {
            for (data[0 .. data.len - 1]) |slice| {
                if (slice.len != 0) try self.writeSlice(io, h, slice, &offset, &total);
            }
            const pattern = data[data.len - 1];
            var rep: usize = 0;
            while (rep < splat) : (rep += 1) {
                if (pattern.len != 0) try self.writeSlice(io, h, pattern, &offset, &total);
            }
        }
        h.offset = offset;
        return total;
    }

    pub fn fileWritePositional(self: *Fs, io: Io, file: File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) File.WritePositionalError!usize {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.InputOutput;
        return self.writePositionalLocked(io, h, header, data, splat, offset);
    }

    pub fn fileSeekBy(self: *Fs, io: Io, file: File, relative_offset: i64) File.SeekError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.Unseekable;
        const next: i64 = @as(i64, @intCast(h.offset)) + relative_offset;
        if (next < 0) return error.Unseekable;
        h.offset = @intCast(next);
    }

    pub fn fileSeekTo(self: *Fs, io: Io, file: File, absolute_offset: u64) File.SeekError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.Unseekable;
        h.offset = absolute_offset;
    }

    pub fn fileSync(self: *Fs, io: Io, file: File) File.SyncError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.InputOutput;
        const in = virtiofs.FsyncIn{ .fh = h.fh };
        _ = self.vfs.call(io, .fsync, h.nodeid, std.mem.asBytes(&in)) catch |err| return self.mapSyncErr(err);
    }

    pub fn fileSetLength(self: *Fs, io: Io, file: File, length: u64) File.SetLengthError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.InputOutput;
        _ = self.vfs.setattr(io, h.nodeid, .{ .valid = virtiofs.Fatr.size, .size = length }) catch |err| return self.mapSetLengthErr(err);
    }

    pub fn fileSetOwner(self: *Fs, io: Io, file: File, owner: ?File.Uid, group: ?File.Gid) File.SetOwnerError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.FileNotFound;
        return self.setOwnerNode(io, h.nodeid, owner, group);
    }

    pub fn fileSetPermissions(self: *Fs, io: Io, file: File, permissions: File.Permissions) File.SetPermissionsError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.FileNotFound;
        _ = self.vfs.setattr(io, h.nodeid, .{ .valid = virtiofs.Fatr.mode, .mode = modeOf(permissions, 0o644) }) catch |err| return self.mapPermsErr(err);
    }

    pub fn fileSetTimestamps(self: *Fs, io: Io, file: File, options: File.SetTimestampsOptions) File.SetTimestampsError!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.AccessDenied;
        var in: virtiofs.SetattrIn = .{};
        applyTimestamp(&in, options.access_timestamp, true);
        applyTimestamp(&in, options.modify_timestamp, false);
        _ = self.vfs.setattr(io, h.nodeid, in) catch |err| return self.mapTimestampErr(err);
    }

    pub fn fileRealPath(self: *Fs, io: Io, file: File, out_buffer: []u8) File.RealPathError!usize {
        _ = io;
        const h = self.handleOfFile(file) orelse return error.FileNotFound;
        const p = h.path[0..h.path_len];
        if (p.len > out_buffer.len) return error.NameTooLong;
        @memcpy(out_buffer[0..p.len], p);
        return p.len;
    }

    pub fn fileHardLink(self: *Fs, io: Io, file: File, new_dir: Dir, new_sub_path: []const u8, options: File.HardLinkOptions) File.HardLinkError!void {
        _ = options;
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.FileNotFound;
        var new_buf: [path_max]u8 = undefined;
        var parent: u64 = 0;
        var name: []const u8 = undefined;
        self.resolveParent(io, new_dir, new_sub_path, &new_buf, &parent, &name) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
        _ = self.vfs.link(io, h.nodeid, parent, name) catch |err| return @errorCast(self.mapPathErr(err, error.FileNotFound));
    }

    // -- streaming operations used by std.Io's Writer/Reader -----------------

    pub fn readStreaming(self: *Fs, io: Io, file: File, data: []const []u8) Io.Operation.FileReadStreaming.Error!usize {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.InputOutput;
        const n = self.readPositionalLocked(io, h, data, h.offset) catch |err| return @errorCast(err);
        if (n == 0) return error.EndOfStream;
        h.offset += n;
        return n;
    }

    pub fn writeStreaming(self: *Fs, io: Io, file: File, header: []const u8, data: []const []const u8, splat: usize) Io.Operation.FileWriteStreaming.Error!usize {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.handleOfFile(file) orelse return error.InputOutput;
        return self.writePositionalLocked(io, h, header, data, splat, h.offset) catch |err| return @errorCast(err);
    }
};

fn direntKind(t: u32) File.Kind {
    return switch (t) {
        1 => .named_pipe,
        2 => .character_device,
        4 => .directory,
        6 => .block_device,
        8 => .file,
        10 => .sym_link,
        12 => .unix_domain_socket,
        else => .unknown,
    };
}

fn applyTimestamp(in: *virtiofs.SetattrIn, ts: File.SetTimestamp, access: bool) void {
    switch (ts) {
        .unchanged => {},
        .now => {
            if (access) {
                in.valid |= virtiofs.Fatr.atime_now;
            } else {
                in.valid |= virtiofs.Fatr.mtime_now;
            }
        },
        .new => |t| {
            const ns: i96 = t.nanoseconds;
            const clamped: u64 = if (ns <= 0) 0 else if (ns >= std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(ns);
            const secs = clamped / 1_000_000_000;
            const nsecs: u32 = @intCast(clamped % 1_000_000_000);
            if (access) {
                in.valid |= virtiofs.Fatr.atime;
                in.atime = secs;
                in.atimensec = nsecs;
            } else {
                in.valid |= virtiofs.Fatr.mtime;
                in.mtime = secs;
                in.mtimensec = nsecs;
            }
        },
    }
}
