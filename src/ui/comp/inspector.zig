const std = @import("std");
const framectx = @import("../framectx.zig");
const filetree = @import("filetree.zig");
const os = std.os;

pub const State = struct {
    content: ?[]const u8,
    file_path: ?[:0]const u8,
    wd_path: []const u8,
    mode: ?u32,
    is_dir: bool,

    pub fn init() State {
        return .{
            .content = null,
            .file_path = null,
            .wd_path = &.{},
            .mode = null,
            .is_dir = false,
        };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        if (self.content) |buf| allocator.free(buf);
        if (self.file_path) |p| allocator.free(p);
    }

    pub fn changePath(self: *State, allocator: std.mem.Allocator, io: std.Io, wd_path: []const u8, rel_path: ?[]const u8, info: ?filetree.SelectionInfo) void {
        _ = io;
        self.wd_path = wd_path;
        if (self.content) |buf| {
            allocator.free(buf);
            self.content = null;
        }
        self.mode = if (info) |i| i.mode else null;
        self.is_dir = if (info) |i| i.is_dir else false;

        const p = rel_path orelse {
            if (self.file_path) |fp| {
                allocator.free(fp);
                self.file_path = null;
            }
            return;
        };

        if (self.file_path) |prev| {
            if (std.mem.eql(u8, prev, p)) return;
            allocator.free(prev);
            self.file_path = null;
        }

        if (self.is_dir) {
            self.file_path = allocator.dupeZ(u8, p) catch null;
            return;
        }

        const rel = allocator.dupeZ(u8, p) catch return;
        readFile(self, allocator, rel);
    }

    pub fn update(_: *State, _: std.mem.Allocator) void {
    }

    pub fn draw(self: *const State, ctx: framectx.FrameCtx) void {
        var mode_buf: [64]u8 = undefined;
        if (self.is_dir) {
            if (self.mode) |mode| {
                const txt = std.fmt.bufPrint(&mode_buf, "directory mode={o}", .{mode}) catch "directory";
                ctx.text(0, 0, txt);
            } else {
                ctx.text(0, 0, "directory");
            }
            return;
        }
        if (self.content) |buf| {
            if (self.mode) |mode| {
                const txt = std.fmt.bufPrint(&mode_buf, "file mode={o}", .{mode}) catch "file";
                ctx.text(0, 0, txt);
                ctx.textEx(0, ctx.lineHeight(), buf);
            } else {
                ctx.textEx(0, 0, buf);
            }
        } else if (self.file_path != null) {
            if (self.mode) |mode| {
                const txt = std.fmt.bufPrint(&mode_buf, "file mode={o} (binary or unreadable)", .{mode}) catch "(binary or unreadable)";
                ctx.text(0, 0, txt);
            } else {
                ctx.text(0, 0, "(binary or unreadable)");
            }
        } else {
            ctx.text(0, 0, "inspector");
        }
    }

    pub fn cursorUp(_: *State) void {}
    pub fn cursorDown(_: *State) void {}
    pub fn cursorLeft(_: *State) void {}
    pub fn cursorRight(_: *State) void {}
    pub fn cursorToggle(_: *State) void {}
};

fn isPrintable(data: []const u8) bool {
    for (data) |byte| {
        if (byte > 0x7E) return false;
        if (byte < 0x20 and byte != '\n' and byte != '\r' and byte != '\t') {
            return false;
        }
    }
    return true;
}

fn readFile(self: *State, allocator: std.mem.Allocator, rel_path: [:0]const u8) void {
    if (self.file_path) |old| allocator.free(old);

    if (self.wd_path.len == 0) {
        allocator.free(rel_path);
        self.file_path = null;
        return;
    }
    const abs_path = std.fs.path.joinZ(allocator, &.{ self.wd_path, rel_path }) catch {
        allocator.free(rel_path);
        self.file_path = null;
        return;
    };
    defer allocator.free(abs_path);

    const fd_raw = os.linux.open(abs_path.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(fd_raw)) < 0) {
        allocator.free(rel_path);
        self.file_path = null;
        return;
    }
    defer _ = os.linux.close(@intCast(fd_raw));

    const content = allocator.alloc(u8, 1 << 20) catch {
        allocator.free(rel_path);
        self.file_path = null;
        return;
    };

    const n = os.linux.read(@intCast(fd_raw), content.ptr, content.len);
    if (@as(isize, @bitCast(n)) < 0) {
        allocator.free(content);
        allocator.free(rel_path);
        self.file_path = null;
        return;
    }

    if (n >= 1 << 20) {
        allocator.free(content);
        allocator.free(rel_path);
        self.file_path = null;
        return;
    }

    const actual = content[0..n];

    if (!isPrintable(actual)) {
        allocator.free(content);
        self.file_path = rel_path;
        return;
    }

    if (self.content) |buf| allocator.free(buf);
    self.content = actual;
    self.file_path = rel_path;
}
