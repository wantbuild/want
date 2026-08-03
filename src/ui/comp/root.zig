const std = @import("std");
const c = @import("c");
const filetree = @import("filetree.zig");
const inspector = @import("inspector.zig");
const watchlist = @import("watchlist.zig");
const framectx = @import("../framectx.zig");
const watermark = @import("watermark.zig");
const wantfs = @import("../../wantfs.zig");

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
    selection_changed,
    update_fs: wantfs.FS,
};

pub const Focus = enum { left, right };
pub const RightPane = enum { inspector, watchlist };

pub const State = struct {
    file_tree: filetree.State,
    inspector_state: inspector.State,
    watchlist_state: watchlist.State,
    focus: Focus,
    right_pane: ?RightPane,
    wd_path: [:0]const u8,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !State {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = try std.Io.Dir.realPath(dir, io, &cwd_buf);
        const wd_path = try alloc.dupeZ(u8, cwd_buf[0..cwd_len]);
        return .{
            .file_tree = filetree.State.init(),
            .inspector_state = inspector.State.init(),
            .watchlist_state = try watchlist.State.init(alloc),
            .focus = .left,
            .right_pane = null,
            .wd_path = wd_path,
        };
    }

    pub fn deinit(self: *State, alloc: std.mem.Allocator) void {
        self.watchlist_state.deinit(alloc);
        self.inspector_state.deinit(alloc);
        self.file_tree.deinit(alloc);
        alloc.free(self.wd_path);
    }

    pub fn apply(self: *State, alloc: std.mem.Allocator, io: std.Io, time: f64, action: Action) void {
        switch (action) {
            .cursor_up => self.applyCursorUp(alloc, io, time),
            .cursor_down => self.applyCursorDown(alloc, io, time),
            .cursor_left => self.applyCursorLeft(alloc, io, time),
            .cursor_right => self.applyCursorRight(alloc, io, time),
            .cursor_toggle => self.applyCursorToggle(alloc),
            .toggle_watchlist => self.applyToggleWatchlist(alloc),
            .show_inspector => self.applyShowInspector(alloc, io, time),
            .show_watchlist => self.applyShowWatchlist(),
            .focus_tree => self.focus = .left,
            .selection_changed => self.applySelectionChanged(alloc, io, time),
            .update_fs => |fs| self.applyUpdateFS(alloc, io, time, fs),
        }
    }

    fn applyUpdateFS(self: *State, alloc: std.mem.Allocator, io: std.Io, time: f64, fs: wantfs.FS) void {
        defer freeFS(alloc, fs);
        self.file_tree.replaceFromFS(alloc, fs) catch return;
        self.applySelectionChanged(alloc, io, time);
    }

    fn applyCursorUp(self: *State, alloc: std.mem.Allocator, io: std.Io, time: f64) void {
        switch (self.focus) {
            .left => {
                _ = self.file_tree.cursorUp();
                self.applySelectionChanged(alloc, io, time);
            },
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorUp(),
                .watchlist => self.watchlist_state.cursorUp(),
            },
        }
    }

    fn applyCursorDown(self: *State, alloc: std.mem.Allocator, io: std.Io, time: f64) void {
        switch (self.focus) {
            .left => {
                _ = self.file_tree.cursorDown();
                self.applySelectionChanged(alloc, io, time);
            },
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorDown(),
                .watchlist => self.watchlist_state.cursorDown(),
            },
        }
    }

    fn applyCursorLeft(self: *State, alloc: std.mem.Allocator, io: std.Io, time: f64) void {
        switch (self.focus) {
            .left => {
                if (self.file_tree.cursorLeft()) |_| {
                    self.file_tree.rebuildVisible(alloc) catch {};
                    self.applySelectionChanged(alloc, io, time);
                }
            },
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorLeft(),
                .watchlist => self.watchlist_state.cursorLeft(),
            },
        }
    }

    fn applyCursorRight(self: *State, alloc: std.mem.Allocator, io: std.Io, time: f64) void {
        switch (self.focus) {
            .left => {
                if (self.file_tree.cursorRight()) |_| {
                    self.file_tree.rebuildVisible(alloc) catch {};
                    self.applySelectionChanged(alloc, io, time);
                }
            },
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorRight(),
                .watchlist => self.watchlist_state.cursorRight(),
            },
        }
    }

    fn applyCursorToggle(self: *State, alloc: std.mem.Allocator) void {
        switch (self.focus) {
            .left => self.file_tree.cursorToggle(alloc),
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorToggle(),
                .watchlist => self.watchlist_state.cursorToggle(),
            },
        }
    }

    fn applyToggleWatchlist(self: *State, alloc: std.mem.Allocator) void {
        const rel = self.file_tree.currentSelectedPath() orelse return;
        self.watchlist_state.toggle(alloc, rel);
    }

    fn applyShowInspector(self: *State, alloc: std.mem.Allocator, io: std.Io, time: f64) void {
        self.right_pane = .inspector;
        self.focus = .right;
        self.applySelectionChanged(alloc, io, time);
    }

    fn applyShowWatchlist(self: *State) void {
        self.right_pane = .watchlist;
        self.focus = .right;
    }

    fn applySelectionChanged(self: *State, alloc: std.mem.Allocator, io: std.Io, time: f64) void {
        const rel = self.file_tree.currentSelectedPath();
        self.inspector_state.changePath(alloc, io, time, self.wd_path, rel);
    }

    pub fn render(self: *State, alloc: std.mem.Allocator, io: std.Io) void {
        const ctx = framectx.FrameCtx.init();

        self.inspector_state.update(alloc, c.ImGui_GetTime());
        self.file_tree.watchlist_check = watchlistCheckFn;
        self.file_tree.watchlist_ctx = @ptrCast(&self.watchlist_state);

        c.ImGui_TextUnformatted(self.wd_path.ptr);
        c.ImGui_Separator();

        const now = c.ImGui_GetTime();
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_UpArrow, true)) self.apply(alloc, io, now, .cursor_up);
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_DownArrow, true)) self.apply(alloc, io, now, .cursor_down);
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_LeftArrow, false)) self.apply(alloc, io, now, .cursor_left);
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_RightArrow, false)) self.apply(alloc, io, now, .cursor_right);
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Space, false)) self.apply(alloc, io, now, .cursor_toggle);
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_I, false)) self.apply(alloc, io, now, .show_inspector);
        if (c.ImGui_IsKeyChordPressed(c.ImGuiKey_W)) self.apply(alloc, io, now, .toggle_watchlist);
        if (c.ImGui_IsKeyChordPressed(c.ImGuiMod_Ctrl | c.ImGuiKey_W)) self.apply(alloc, io, now, .show_watchlist);
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Escape, false)) self.apply(alloc, io, now, .focus_tree);

        self.draw(alloc, io, ctx);
    }

    fn draw(self: *State, alloc: std.mem.Allocator, io: std.Io, ctx: framectx.FrameCtx) void {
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
            const prev_sel = self.file_tree.selected;
            while (i < self.file_tree.visible.items.len) : (i += 1) {
                const r = framectx.Region{ .x = 0, .y = @as(f32, @floatFromInt(i)) * line_h, .w = 1, .h = line_h };
                if (tree_ctx.mouseIn(r)) {
                    self.file_tree.setSelectedIndex(i);
                }
                if (tree_ctx.mouseOver(r) and ctx.mouse_state == .pressed) {
                    self.file_tree.setSelectedIndex(i);
                    self.focus = .left;
                }
            }
            if (prev_sel != self.file_tree.selected) {
                self.apply(alloc, io, c.ImGui_GetTime(), .selection_changed);
            }

            self.file_tree.content_width = self.file_tree.draw(tree_ctx);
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

fn freeFS(alloc: std.mem.Allocator, fs: wantfs.FS) void {
    for (fs.entries) |entry| {
        alloc.free(entry.key.path);
    }
    alloc.free(fs.entries);
}
