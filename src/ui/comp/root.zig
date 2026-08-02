const std = @import("std");
const c = @import("c");
const filetree = @import("filetree.zig");
const inspector = @import("inspector.zig");
const watchlist = @import("watchlist.zig");
const framectx = @import("../framectx.zig");
const watermark = @import("watermark.zig");

pub const Action = union(enum) {
    cursor_up,
    cursor_down,
    cursor_left,
    cursor_right,
    cursor_toggle,
    toggle_watchlist,
    show_inspector,
    show_watchlist,
    focus_tree,
    files_changed,
};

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
            .inspector_state = inspector.State.init(),
            .watchlist_state = try watchlist.State.init(alloc),
            .focus = .left,
            .right_pane = null,
            .wd_path = tree.wd_path,
        };
    }

    pub fn deinit(self: *State) void {
        self.watchlist_state.deinit(self.alloc);
        self.inspector_state.deinit(self.alloc);
        self.file_tree.deinit(self.alloc);
    }

    pub fn apply(self: *State, action: Action) void {
        switch (action) {
            .cursor_up => self.applyCursorUp(),
            .cursor_down => self.applyCursorDown(),
            .cursor_left => self.applyCursorLeft(),
            .cursor_right => self.applyCursorRight(),
            .cursor_toggle => self.applyCursorToggle(),
            .toggle_watchlist => self.applyToggleWatchlist(),
            .show_inspector => self.applyShowInspector(),
            .show_watchlist => self.applyShowWatchlist(),
            .focus_tree => self.focus = .left,
            .files_changed => self.file_tree.rebuild(self.alloc, self.io) catch {},
        }
    }

    fn applyCursorUp(self: *State) void {
        switch (self.focus) {
            .left => {
                if (self.file_tree.cursorUp(self.alloc)) |path| {
                    self.inspector_state.changePath(self.alloc, self.io, c.ImGui_GetTime(), self.wd_path, path);
                    self.alloc.free(path);
                }
            },
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorUp(),
                .watchlist => self.watchlist_state.cursorUp(),
            },
        }
    }

    fn applyCursorDown(self: *State) void {
        switch (self.focus) {
            .left => {
                if (self.file_tree.cursorDown(self.alloc)) |path| {
                    self.inspector_state.changePath(self.alloc, self.io, c.ImGui_GetTime(), self.wd_path, path);
                    self.alloc.free(path);
                }
            },
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorDown(),
                .watchlist => self.watchlist_state.cursorDown(),
            },
        }
    }

    fn applyCursorLeft(self: *State) void {
        switch (self.focus) {
            .left => {
                if (self.file_tree.cursorLeft(self.alloc)) |path| {
                    self.inspector_state.changePath(self.alloc, self.io, c.ImGui_GetTime(), self.wd_path, path);
                    self.alloc.free(path);
                }
            },
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorLeft(),
                .watchlist => self.watchlist_state.cursorLeft(),
            },
        }
    }

    fn applyCursorRight(self: *State) void {
        switch (self.focus) {
            .left => {
                if (self.file_tree.cursorRight(self.alloc)) |path| {
                    self.inspector_state.changePath(self.alloc, self.io, c.ImGui_GetTime(), self.wd_path, path);
                    self.alloc.free(path);
                }
            },
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorRight(),
                .watchlist => self.watchlist_state.cursorRight(),
            },
        }
    }

    fn applyCursorToggle(self: *State) void {
        switch (self.focus) {
            .left => self.file_tree.cursorToggle(self.alloc),
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorToggle(),
                .watchlist => self.watchlist_state.cursorToggle(),
            },
        }
    }

    fn applyToggleWatchlist(self: *State) void {
        const rel = filetree.selectedPath(&self.file_tree, self.alloc) catch return;
        self.watchlist_state.toggle(self.alloc, rel);
        self.alloc.free(rel);
    }

    fn applyShowInspector(self: *State) void {
        self.right_pane = .inspector;
        self.focus = .right;
        const rel = filetree.selectedPath(&self.file_tree, self.alloc) catch return;
        self.inspector_state.changePath(self.alloc, self.io, c.ImGui_GetTime(), self.wd_path, rel);
        self.alloc.free(rel);
    }

    fn applyShowWatchlist(self: *State) void {
        self.right_pane = .watchlist;
        self.focus = .right;
    }

    pub fn render(self: *State) void {
        const ctx = framectx.FrameCtx.init();

        self.file_tree.buildVisible();
        self.inspector_state.update(self.alloc, c.ImGui_GetTime());
        self.file_tree.watchlist_check = watchlistCheckFn;
        self.file_tree.watchlist_ctx = @ptrCast(&self.watchlist_state);

        c.ImGui_TextUnformatted(self.wd_path.ptr);
        c.ImGui_Separator();

        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_UpArrow, true)) self.apply(.cursor_up);
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_DownArrow, true)) self.apply(.cursor_down);
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_LeftArrow, false)) self.apply(.cursor_left);
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_RightArrow, false)) self.apply(.cursor_right);
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Space, false)) self.apply(.cursor_toggle);
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_I, false)) self.apply(.show_inspector);
        if (c.ImGui_IsKeyChordPressed(c.ImGuiKey_W)) self.apply(.toggle_watchlist);
        if (c.ImGui_IsKeyChordPressed(c.ImGuiMod_Ctrl | c.ImGuiKey_W)) self.apply(.show_watchlist);
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Escape, false)) self.apply(.focus_tree);

        self.draw(ctx);
    }

    fn draw(self: *State, ctx: framectx.FrameCtx) void {
        const alpha: f32 = @floatCast(0.50 + 0.30 * @sin(ctx.time * 1.25));

        const tree_border: c.ImVec4 = if (self.focus == .left)
            .{ .x = 0.25, .y = 0.30, .z = 0.50, .w = 1.0 }
        else
            .{ .x = 0.08, .y = 0.08, .z = 0.12, .w = 1.0 };

        c.ImGui_PushStyleColorImVec4(c.ImGuiCol_Border, tree_border);
        if (c.ImGui_BeginChild("tree", .{ .x = self.file_tree.content_width, .y = 0 }, c.ImGuiChildFlags_Borders, c.ImGuiWindowFlags_NoScrollbar)) {
            defer c.ImGui_EndChild();
            const pos = c.ImGui_GetWindowPos();
            const tree_ctx = ctx.transform(pos);

            const line_h = c.ImGui_GetTextLineHeight();
            var i: usize = 0;
            while (i < self.file_tree.visible.items.len) : (i += 1) {
                const r = framectx.Region{ .x = 0, .y = @as(f32, @floatFromInt(i)) * line_h, .w = 1, .h = line_h };
                if (tree_ctx.mouseIn(r)) {
                    self.file_tree.setSelectedIndex(i);
                    if (self.file_tree.buildPath(self.alloc) catch null) |path| {
                        self.inspector_state.changePath(self.alloc, self.io, c.ImGui_GetTime(), self.wd_path, path);
                        self.alloc.free(path);
                    }
                }
                if (tree_ctx.mouseOver(r) and ctx.mouse_state == .pressed) {
                    self.file_tree.setSelectedIndex(i);
                    self.focus = .left;
                }
            }

            self.file_tree.content_width = self.file_tree.draw(self.alloc, tree_ctx);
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
            const pos = c.ImGui_GetWindowPos();
            const size = c.ImGui_GetWindowSize();
            const right_ctx = ctx.transform(pos);

            if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.draw(right_ctx),
                .watchlist => self.watchlist_state.draw(right_ctx),
            } else {
                const half_h = size.y * 0.5;
                const r = framectx.Region{ .x = 0, .y = 0, .w = size.x, .h = half_h };
                const r2 = framectx.Region{ .x = 0, .y = half_h, .w = size.x, .h = half_h };
                watermark.draw(right_ctx, r, "Press i to inspect", alpha);
                watermark.draw(right_ctx, r2, "Press CTRL+W to watch", alpha);
            }
        }
        c.ImGui_PopStyleColor();
    }

    fn watchlistCheckFn(ctx: *anyopaque, path: []const u8) bool {
        const ws: *watchlist.State = @ptrCast(@alignCast(ctx));
        return ws.contains(path);
    }
};
