const std = @import("std");
const c = @import("c");
const region = @import("../region.zig");

const PathList = std.array_list.Managed([]const u8);

pub const State = struct {
    allocator: std.mem.Allocator,
    paths: PathList,
    selected: usize,
    borderActive: bool,

    pub fn init(allocator: std.mem.Allocator) !State {
        const paths = try PathList.initCapacity(allocator, 0);
        return .{
            .allocator = allocator,
            .paths = paths,
            .selected = 0,
            .borderActive = false,
        };
    }

    pub fn deinit(self: *State) void {
        for (self.paths.items) |p| self.allocator.free(p);
        self.paths.deinit();
    }

    pub fn render(self: *State, r: region.Region) void {
        _ = r;
        if (self.paths.items.len == 0) {
            return;
        }

        for (self.paths.items, 0..) |path, i| {
            self.renderEntry(path, i);
        }
    }

    fn renderEntry(self: *State, path: []const u8, index: usize) void {
        _ = self;
        _ = index;

        const card_bg: c.ImVec4 = .{ .x = 0.12, .y = 0.12, .z = 0.15, .w = 1.0 };
        c.ImGui_PushStyleColorImVec4(c.ImGuiCol_ChildBg, card_bg);
        c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 8, .y = 4 });

        if (c.ImGui_BeginChild("watchitem", .{ .x = 0, .y = 0 }, c.ImGuiChildFlags_AutoResizeY | c.ImGuiChildFlags_FrameStyle, c.ImGuiWindowFlags_None)) {
            defer c.ImGui_EndChild();
            c.ImGui_TextUnformattedEx(path.ptr, @as([*c]const u8, @ptrCast(path.ptr + path.len)));
        }

        c.ImGui_PopStyleVar();
        c.ImGui_PopStyleColor();
    }

    pub fn toggle(self: *State, path: []const u8) void {
        for (self.paths.items, 0..) |existing, i| {
            if (std.mem.eql(u8, existing, path)) {
                self.allocator.free(existing);
                _ = self.paths.orderedRemove(i);
                return;
            }
        }
        const duped = self.allocator.dupe(u8, path) catch return;
        self.paths.append(duped) catch {
            self.allocator.free(duped);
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