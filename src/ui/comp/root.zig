const std = @import("std");
const c = @import("c");
const filetree = @import("filetree.zig");
const inspector = @import("inspector.zig");
const region = @import("../region.zig");
const watermark = @import("watermark.zig");

pub const Panel = enum { tree, inspector };

pub const State = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    file_tree: filetree.State,
    inspector_state: inspector.State,
    active_panel: Panel,
    wd_path: []const u8,
    inspector_path: ?[]const u8,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !State {
        const tree = try filetree.State.init(alloc, io, dir);
        return .{
            .alloc = alloc,
            .io = io,
            .file_tree = tree,
            .inspector_state = inspector.State.init(alloc),
            .active_panel = .tree,
            .wd_path = tree.wd_path,
            .inspector_path = null,
        };
    }

    pub fn deinit(self: *State) void {
        if (self.inspector_path) |p| self.alloc.free(p);
        self.inspector_state.deinit();
        self.file_tree.deinit();
    }

    pub fn rebuild(self: *State) !void {
        try self.file_tree.rebuild(self.io);
    }

    pub fn cursorUp(self: *State) void {
        switch (self.active_panel) {
            .tree => {
                if (self.file_tree.cursorUp()) |path| {
                    self.setInspectorPath(path);
                }
            },
            .inspector => self.inspector_state.cursorUp(),
        }
    }

    pub fn cursorDown(self: *State) void {
        switch (self.active_panel) {
            .tree => {
                if (self.file_tree.cursorDown()) |path| {
                    self.setInspectorPath(path);
                }
            },
            .inspector => self.inspector_state.cursorDown(),
        }
    }

    pub fn cursorLeft(self: *State) void {
        switch (self.active_panel) {
            .tree => {
                if (self.file_tree.cursorLeft()) |path| {
                    self.setInspectorPath(path);
                }
            },
            .inspector => self.inspector_state.cursorLeft(),
        }
    }

    pub fn cursorRight(self: *State) void {
        switch (self.active_panel) {
            .tree => {
                if (self.file_tree.cursorRight()) |path| {
                    self.setInspectorPath(path);
                }
            },
            .inspector => self.inspector_state.cursorRight(),
        }
    }

    pub fn cursorToggle(self: *State) void {
        switch (self.active_panel) {
            .tree => self.file_tree.cursorToggle(),
            .inspector => self.inspector_state.cursorToggle(),
        }
    }

    fn setInspectorPath(self: *State, path: []const u8) void {
        if (self.inspector_path) |p| {
            if (std.mem.eql(u8, p, path)) {
                self.alloc.free(path);
                return;
            }
            self.alloc.free(p);
        }
        self.inspector_path = path;

        if (self.active_panel == .inspector) {
            self.inspector_state.update(self.io, path);
        }
    }

    fn activateInspector(self: *State) void {
        if (self.active_panel == .inspector) return;
        self.active_panel = .inspector;

        if (self.inspector_path) |p| {
            self.inspector_state.update(self.io, p);
        }
    }

    pub fn render(self: *State) void {
        c.ImGui_TextUnformatted(self.wd_path.ptr);
        c.ImGui_Separator();

        const time: f64 = c.ImGui_GetTime();
        const alpha: f32 = @floatCast(0.50 + 0.30 * @sin(time * 1.25));

        const tree_w: f32 = if (self.file_tree.content_width > 0)
            self.file_tree.content_width
        else
            200;

        self.file_tree.borderActive = self.active_panel == .tree;
        self.inspector_state.borderActive = self.active_panel == .inspector;

        const tree_border: c.ImVec4 = if (self.active_panel == .tree)
            .{ .x = 0.25, .y = 0.30, .z = 0.50, .w = 1.0 }
        else
            .{ .x = 0.08, .y = 0.08, .z = 0.12, .w = 1.0 };
        c.ImGui_PushStyleColorImVec4(c.ImGuiCol_Border, tree_border);
        if (c.ImGui_BeginChild("tree", .{ .x = tree_w, .y = 0 }, c.ImGuiChildFlags_Borders, c.ImGuiWindowFlags_NoScrollbar)) {
            defer c.ImGui_EndChild();
            if (c.ImGui_IsWindowFocused(0)) {
                self.active_panel = .tree;
            }
            self.file_tree.render();
            if (self.active_panel != .tree) {
                const r = c.ImGui_GetWindowPos();
                const s = c.ImGui_GetWindowSize();
                watermark.render(region.Region{ .x = r.x, .y = r.y, .w = s.x, .h = s.y }, "Press ESC to focus", alpha);
            }
        }
        c.ImGui_PopStyleColor();

        c.ImGui_SameLine();
        const inspector_border: c.ImVec4 = if (self.active_panel == .inspector)
            .{ .x = 0.25, .y = 0.30, .z = 0.50, .w = 1.0 }
        else
            .{ .x = 0.08, .y = 0.08, .z = 0.12, .w = 1.0 };
        c.ImGui_PushStyleColorImVec4(c.ImGuiCol_Border, inspector_border);
        if (c.ImGui_BeginChild("inspector", .{ .x = 0, .y = 0 }, c.ImGuiChildFlags_Borders, c.ImGuiWindowFlags_None)) {
            defer c.ImGui_EndChild();
            if (c.ImGui_IsWindowFocused(0)) {
                self.active_panel = .inspector;
            }
            const r = c.ImGui_GetWindowPos();
            const s = c.ImGui_GetWindowSize();
            self.inspector_state.render(region.Region{ .x = r.x, .y = r.y, .w = s.x, .h = s.y });
            if (self.active_panel != .inspector) {
                watermark.render(region.Region{ .x = r.x, .y = r.y, .w = s.x, .h = s.y }, "Press i to focus", alpha);
            }
        }
        c.ImGui_PopStyleColor();

        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_UpArrow, true)) self.cursorUp();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_DownArrow, true)) self.cursorDown();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_LeftArrow, false)) self.cursorLeft();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_RightArrow, false)) self.cursorRight();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Space, false)) self.cursorToggle();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_I, false)) self.activateInspector();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Escape, false)) self.active_panel = .tree;
    }
};