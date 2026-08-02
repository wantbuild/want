const std = @import("std");
const c = @import("c");
const filetree = @import("filetree.zig");
const inspector = @import("inspector.zig");
const watchlist = @import("watchlist.zig");
const region = @import("../region.zig");
const watermark = @import("watermark.zig");

pub const Focus = enum { left, right };
pub const RightPane = enum { inspector, watchlist };

pub const State = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    file_tree: filetree.State,
    inspector_state: inspector.State,
    watchlist_state: watchlist.State,
    focus: Focus,
    right_pane: ?RightPane,
    wd_path: []const u8,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !State {
        const tree = try filetree.State.init(alloc, io, dir);
        return .{
            .alloc = alloc,
            .io = io,
            .file_tree = tree,
            .inspector_state = inspector.State.init(alloc),
            .watchlist_state = try watchlist.State.init(alloc),
            .focus = .left,
            .right_pane = null,
            .wd_path = tree.wd_path,
        };
    }

    pub fn deinit(self: *State) void {
        self.watchlist_state.deinit();
        self.inspector_state.deinit();
        self.file_tree.deinit();
    }

    pub fn rebuild(self: *State) !void {
        try self.file_tree.rebuild(self.io);
    }

    pub fn cursorUp(self: *State) void {
        switch (self.focus) {
            .left => {
                if (self.file_tree.cursorUp()) |path| {
                    self.setInspectorPath(path);
                }
            },
            .right => {
                if (self.right_pane) |rp| switch (rp) {
                    .inspector => self.inspector_state.cursorUp(),
                    .watchlist => self.watchlist_state.cursorUp(),
                };
            },
        }
    }

    pub fn cursorDown(self: *State) void {
        switch (self.focus) {
            .left => {
                if (self.file_tree.cursorDown()) |path| {
                    self.setInspectorPath(path);
                }
            },
            .right => {
                if (self.right_pane) |rp| switch (rp) {
                    .inspector => self.inspector_state.cursorDown(),
                    .watchlist => self.watchlist_state.cursorDown(),
                };
            },
        }
    }

    pub fn cursorLeft(self: *State) void {
        switch (self.focus) {
            .left => {
                if (self.file_tree.cursorLeft()) |path| {
                    self.setInspectorPath(path);
                }
            },
            .right => {
                if (self.right_pane) |rp| switch (rp) {
                    .inspector => self.inspector_state.cursorLeft(),
                    .watchlist => self.watchlist_state.cursorLeft(),
                };
            },
        }
    }

    pub fn cursorRight(self: *State) void {
        switch (self.focus) {
            .left => {
                if (self.file_tree.cursorRight()) |path| {
                    self.setInspectorPath(path);
                }
            },
            .right => {
                if (self.right_pane) |rp| switch (rp) {
                    .inspector => self.inspector_state.cursorRight(),
                    .watchlist => self.watchlist_state.cursorRight(),
                };
            },
        }
    }

    pub fn cursorToggle(self: *State) void {
        switch (self.focus) {
            .left => self.file_tree.cursorToggle(),
            .right => {
                if (self.right_pane) |rp| switch (rp) {
                    .inspector => self.inspector_state.cursorToggle(),
                    .watchlist => self.watchlist_state.cursorToggle(),
                };
            },
        }
    }

    fn setInspectorPath(self: *State, path: []const u8) void {
        self.inspector_state.changePath(self.io, self.wd_path, path);
        self.alloc.free(path);
    }

    fn toggleWatchlist(self: *State) void {
        const rel = filetree.selectedPath(&self.file_tree, self.alloc) catch return;
        self.watchlist_state.toggle(rel);
        self.alloc.free(rel);
    }

    fn showInspector(self: *State) void {
        self.right_pane = .inspector;
        self.focus = .right;

        const rel = filetree.selectedPath(&self.file_tree, self.alloc) catch return;
        self.inspector_state.changePath(self.io, self.wd_path, rel);
        self.alloc.free(rel);
    }

    fn showWatchlist(self: *State) void {
        self.right_pane = .watchlist;
        self.focus = .right;
    }

    fn watchlistCheckFn(ctx: *anyopaque, path: []const u8) bool {
        const ws: *watchlist.State = @ptrCast(@alignCast(ctx));
        return ws.contains(path);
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

        self.file_tree.borderActive = self.focus == .left;
        self.inspector_state.borderActive = self.focus == .right and self.right_pane != null and self.right_pane.? == .inspector;
        self.watchlist_state.borderActive = self.focus == .right and self.right_pane != null and self.right_pane.? == .watchlist;

        self.file_tree.watchlist_check = watchlistCheckFn;
        self.file_tree.watchlist_ctx = @ptrCast(&self.watchlist_state);

        const tree_border: c.ImVec4 = if (self.focus == .left)
            .{ .x = 0.25, .y = 0.30, .z = 0.50, .w = 1.0 }
        else
            .{ .x = 0.08, .y = 0.08, .z = 0.12, .w = 1.0 };
        c.ImGui_PushStyleColorImVec4(c.ImGuiCol_Border, tree_border);
        if (c.ImGui_BeginChild("tree", .{ .x = tree_w, .y = 0 }, c.ImGuiChildFlags_Borders, c.ImGuiWindowFlags_NoScrollbar)) {
            defer c.ImGui_EndChild();
            if (c.ImGui_IsWindowFocused(0)) {
                self.focus = .left;
            }
            self.file_tree.render();
            if (self.focus != .left) {
                const r = c.ImGui_GetWindowPos();
                const s = c.ImGui_GetWindowSize();
                watermark.render(region.Region{ .x = r.x, .y = r.y, .w = s.x, .h = s.y }, "Press ESC to focus", alpha);
            }
        }
        c.ImGui_PopStyleColor();

        c.ImGui_SameLine();
        const right_border: c.ImVec4 = if (self.focus == .right)
            .{ .x = 0.25, .y = 0.30, .z = 0.50, .w = 1.0 }
        else
            .{ .x = 0.08, .y = 0.08, .z = 0.12, .w = 1.0 };
        c.ImGui_PushStyleColorImVec4(c.ImGuiCol_Border, right_border);
        if (c.ImGui_BeginChild("right", .{ .x = 0, .y = 0 }, c.ImGuiChildFlags_Borders, c.ImGuiWindowFlags_None)) {
            defer c.ImGui_EndChild();
            if (c.ImGui_IsWindowFocused(0)) {
                self.focus = .right;
            }
            const r = c.ImGui_GetWindowPos();
            const s = c.ImGui_GetWindowSize();
            const child_r = region.Region{ .x = r.x, .y = r.y, .w = s.x, .h = s.y };

            if (self.right_pane) |rp| switch (rp) {
                .inspector => {
                    self.inspector_state.render(child_r);
                },
                .watchlist => {
                    self.watchlist_state.render(child_r);
                },
            } else {
                const half_h = s.y * 0.5;
                watermark.render(region.Region{ .x = r.x, .y = r.y, .w = s.x, .h = half_h }, "Press i to inspect", alpha);
                watermark.render(region.Region{ .x = r.x, .y = r.y + half_h, .w = s.x, .h = half_h }, "Press CTRL+W to watch", alpha);
            }
        }
        c.ImGui_PopStyleColor();

        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_UpArrow, true)) self.cursorUp();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_DownArrow, true)) self.cursorDown();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_LeftArrow, false)) self.cursorLeft();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_RightArrow, false)) self.cursorRight();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Space, false)) self.cursorToggle();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_I, false)) self.showInspector();
        if (c.ImGui_IsKeyChordPressed(c.ImGuiKey_W)) self.toggleWatchlist();
        if (c.ImGui_IsKeyChordPressed(c.ImGuiMod_Ctrl | c.ImGuiKey_W)) self.showWatchlist();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Escape, false)) self.focus = .left;
    }
};