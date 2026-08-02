const std = @import("std");
const c = @import("c");
const region = @import("../region.zig");
const os = std.os;

pub const State = struct {
    borderActive: bool,
    allocator: std.mem.Allocator,
    content: ?[]const u8,
    file_path: ?[:0]const u8,
    wd_path: []const u8,
    dirty: bool,
    pending_path: ?[:0]const u8,
    pending_time: f64,

    pub fn init(allocator: std.mem.Allocator) State {
        return .{
            .borderActive = false,
            .allocator = allocator,
            .content = null,
            .file_path = null,
            .wd_path = &.{},
            .dirty = false,
            .pending_path = null,
            .pending_time = 0,
        };
    }

    pub fn deinit(self: *State) void {
        if (self.content) |buf| self.allocator.free(buf);
        if (self.file_path) |p| self.allocator.free(p);
        if (self.pending_path) |p| self.allocator.free(p);
    }

    /// Sets the path that the inspector should display. If null, does nothing.
    /// If a file is already pending to be loaded, it is replaced by the new path.
    /// The actual file read is deferred by 150ms to debounce rapid cursor movement.
    pub fn changePath(self: *State, io: std.Io, wd_path: []const u8, rel_path: ?[]const u8) void {
        _ = io;
        self.wd_path = wd_path;
        const p = rel_path orelse return;
        if (self.pending_path) |prev| {
            if (std.mem.eql(u8, prev, p)) return;
            self.allocator.free(prev);
        }
        self.pending_path = self.allocator.dupeZ(u8, p) catch return;
        self.pending_time = c.ImGui_GetTime();
    }

    pub fn render(self: *State, r: region.Region) void {
        _ = r;
        self.dirty = false;

        if (self.pending_path) |path| {
            if (c.ImGui_GetTime() - self.pending_time > 0.15 or self.content == null) {
                self.pending_path = null;
                self.dirty = true;
                readFile(self, path);
            }
        }

        if (self.content) |buf| {
            c.ImGui_TextUnformattedEx(buf.ptr, @as([*c]const u8, @ptrCast(buf.ptr + buf.len)));
        } else if (self.pending_path != null) {
            c.ImGui_TextUnformatted("(loading)");
        } else if (self.file_path != null) {
            c.ImGui_TextUnformatted("(binary or unreadable)");
        } else {
            c.ImGui_TextUnformatted("inspector");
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

fn readFile(self: *State, rel_path: [:0]const u8) void {
    if (self.file_path) |old| self.allocator.free(old);

    if (self.wd_path.len == 0) {
        self.allocator.free(rel_path);
        self.file_path = null;
        return;
    }
    const abs_path = std.fs.path.joinZ(self.allocator, &.{ self.wd_path, rel_path }) catch {
        self.allocator.free(rel_path);
        self.file_path = null;
        return;
    };
    defer self.allocator.free(abs_path);

    const fd_raw = os.linux.open(abs_path.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(fd_raw)) < 0) {
        self.allocator.free(rel_path);
        self.file_path = null;
        return;
    }
    defer _ = os.linux.close(@intCast(fd_raw));

    const content = self.allocator.alloc(u8, 1 << 20) catch {
        self.allocator.free(rel_path);
        self.file_path = null;
        return;
    };

    const n = os.linux.read(@intCast(fd_raw), content.ptr, content.len);
    if (@as(isize, @bitCast(n)) < 0) {
        self.allocator.free(content);
        self.allocator.free(rel_path);
        self.file_path = null;
        return;
    }

    if (n >= 1 << 20) {
        self.allocator.free(content);
        self.allocator.free(rel_path);
        self.file_path = null;
        return;
    }

    const actual = content[0..n];

    if (!isPrintable(actual)) {
        self.allocator.free(content);
        self.file_path = rel_path;
        return;
    }

    if (self.content) |buf| self.allocator.free(buf);
    self.content = actual;
    self.file_path = rel_path;
}