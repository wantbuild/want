const std = @import("std");
const c = @import("c");
const framectx = @import("../framectx.zig");
const os = std.os;

pub const State = struct {
    content: ?[]const u8,
    file_path: ?[:0]const u8,
    wd_path: []const u8,
    pending_path: ?[:0]const u8,
    pending_time: f64,

    pub fn init() State {
        return .{
            .content = null,
            .file_path = null,
            .wd_path = &.{},
            .pending_path = null,
            .pending_time = 0,
        };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        if (self.content) |buf| allocator.free(buf);
        if (self.file_path) |p| allocator.free(p);
        if (self.pending_path) |p| allocator.free(p);
    }

    pub fn changePath(self: *State, allocator: std.mem.Allocator, io: std.Io, wd_path: []const u8, rel_path: ?[]const u8) void {
        _ = io;
        self.wd_path = wd_path;
        const p = rel_path orelse return;
        if (self.pending_path) |prev| {
            if (std.mem.eql(u8, prev, p)) return;
            allocator.free(prev);
        }
        self.pending_path = allocator.dupeZ(u8, p) catch return;
        self.pending_time = c.ImGui_GetTime();
    }

    pub fn update(self: *State, allocator: std.mem.Allocator) void {
        if (self.pending_path) |path| {
            if (c.ImGui_GetTime() - self.pending_time > 0.15 or self.content == null) {
                self.pending_path = null;
                readFile(self, allocator, path);
            }
        }
    }

    pub fn draw(self: *const State, ctx: framectx.FrameCtx) void {
        if (self.content) |buf| {
            ctx.textEx(0, 0, buf);
        } else if (self.pending_path != null) {
            ctx.text(0, 0, "(loading)");
        } else if (self.file_path != null) {
            ctx.text(0, 0, "(binary or unreadable)");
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