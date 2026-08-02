const std = @import("std");
const c = @import("c");
const framectx = @import("../framectx.zig");

const PathList = std.array_list.Managed([]const u8);

pub const State = struct {
    paths: PathList,
    selected: usize,

    pub fn init(allocator: std.mem.Allocator) !State {
        const paths = try PathList.initCapacity(allocator, 0);
        return .{
            .paths = paths,
            .selected = 0,
        };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        for (self.paths.items) |p| allocator.free(p);
        self.paths.deinit();
    }

    pub fn draw(self: *const State, ctx: framectx.FrameCtx) void {
        if (self.paths.items.len == 0) return;

        const line_h = c.ImGui_GetTextLineHeight();
        var y: f32 = 0;
        for (self.paths.items) |path| {
            const card_bg: c.ImU32 = ctx.color(c.ImGuiCol_ChildBg);
            ctx.rectFilled(0, y, 1, line_h + 8, card_bg);
            ctx.text(8, y + 4, path);
            y += line_h + 12;
        }
    }

    pub fn toggle(self: *State, allocator: std.mem.Allocator, path: []const u8) void {
        for (self.paths.items, 0..) |existing, i| {
            if (std.mem.eql(u8, existing, path)) {
                allocator.free(existing);
                _ = self.paths.orderedRemove(i);
                return;
            }
        }
        const duped = allocator.dupe(u8, path) catch return;
        self.paths.append(duped) catch {
            allocator.free(duped);
            return;
        };
    }

    pub fn contains(self: *const State, path: []const u8) bool {
        for (self.paths.items) |existing| {
            if (std.mem.eql(u8, existing, path)) return true;
        }
        return false;
    }

    pub fn cursorUp(self: *State) void {
        if (self.selected > 0) self.selected -= 1;
    }

    pub fn cursorDown(self: *State) void {
        if (self.selected + 1 < self.paths.items.len) self.selected += 1;
    }

    pub fn cursorLeft(_: *State) void {}
    pub fn cursorRight(_: *State) void {}
    pub fn cursorToggle(_: *State) void {}
};