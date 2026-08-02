const std = @import("std");
const c = @import("c");
const region = @import("../region.zig");
const os = std.os;

pub const State = struct {
    borderActive: bool,
    allocator: std.mem.Allocator,
    content: ?[]const u8,
    file_path: ?[]const u8,
    dirty: bool,
    pending_path: ?[]const u8,
    pending_time: f64,

    pub fn init(allocator: std.mem.Allocator) State {
        return .{
            .borderActive = false,
            .allocator = allocator,
            .content = null,
            .file_path = null,
            .dirty = false,
            .pending_path = null,
            .pending_time = 0,
        };
    }

    pub fn deinit(self: *State) void {
        if (self.content) |buf| self.allocator.free(buf);
        if (self.file_path) |p| self.allocator.free(p);
    }

    pub fn update(self: *State, io: std.Io, path: []const u8) void {
        _ = io;
        if (self.pending_path) |p| self.allocator.free(p);
        self.pending_path = self.allocator.dupeZ(u8, path) catch return;
        self.pending_time = c.ImGui_GetTime();
    }

    pub fn render(self: *State, r: region.Region) void {
        _ = r;
        self.dirty = false;

        if (self.pending_path) |path| {
            if (c.ImGui_GetTime() - self.pending_time > 0.15) {
                self.allocator.free(path);
                self.pending_path = null;
                self.dirty = true;
                readFile(self, path);
            }
        }

        if (self.content) |buf| {
            c.ImGui_TextUnformattedEx(buf.ptr, buf.ptr + buf.len);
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