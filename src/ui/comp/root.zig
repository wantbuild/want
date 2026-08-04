const std = @import("std");
const c = @import("c");
const filetree = @import("filetree.zig");
const inspector = @import("inspector.zig");
const job = @import("job.zig");
const output = @import("output.zig");
const watchlist = @import("watchlist.zig");
const framectx = @import("../framectx.zig");
const wantfs = @import("../../wantfs.zig");
const sys = @import("../../sys/root.zig");

const filetree_min_width: f32 = 500;

pub const KeyMap = struct {
    cursor_up_key: c.ImGuiKey,
    cursor_down_key: c.ImGuiKey,
    cursor_left_key: c.ImGuiKey,
    cursor_right_key: c.ImGuiKey,
    cursor_toggle_key: c.ImGuiKey,
    focus_right_key: c.ImGuiKey,
    toggle_watchlist_chord: c.ImGuiKeyChord,
    show_inspector_chord: c.ImGuiKeyChord,
    show_output_chord: c.ImGuiKeyChord,
    show_job_forrest_chord: c.ImGuiKeyChord,
    focus_left_key: c.ImGuiKey,

    focus_right_label: []const u8,
    show_inspector_label: []const u8,
    show_output_label: []const u8,
    show_job_forrest_label: []const u8,

    pub fn init() KeyMap {
        return .{
            .cursor_up_key = c.ImGuiKey_UpArrow,
            .cursor_down_key = c.ImGuiKey_DownArrow,
            .cursor_left_key = c.ImGuiKey_LeftArrow,
            .cursor_right_key = c.ImGuiKey_RightArrow,
            .cursor_toggle_key = c.ImGuiKey_Space,
            .focus_right_key = c.ImGuiKey_I,
            .toggle_watchlist_chord = c.ImGuiKey_W,
            .show_inspector_chord = c.ImGuiMod_Ctrl | c.ImGuiKey_I,
            .show_output_chord = c.ImGuiMod_Ctrl | c.ImGuiKey_O,
            .show_job_forrest_chord = c.ImGuiMod_Ctrl | c.ImGuiKey_J,
            .focus_left_key = c.ImGuiKey_Escape,

            .focus_right_label = "I",
            .show_inspector_label = "CTRL+I",
            .show_output_label = "CTRL+O",
            .show_job_forrest_label = "CTRL+J",
        };
    }
};

pub const UserInput = union(enum) {
    cursor_up,
    cursor_down,
    cursor_left,
    cursor_right,
    cursor_toggle,
    toggle_watchlist,
    show_inspector,
    show_output,
    show_job_forrest,
    focus_right,
    focus_left,
    selection_changed,
    update_fs: wantfs.MemFS,
};

pub const Focus = enum { left, right };
pub const RightPane = enum { inspector, output, job_forrest };

pub const State = struct {
    file_tree: filetree.State,
    inspector_state: inspector.State,
    job_forrest_state: job.JobForrest,
    watchlist_state: watchlist.State,
    output_state: output,
    focus: Focus,
    right_pane: ?RightPane,
    wd_path: [:0]const u8,
    keymap: KeyMap,
    system: *sys.System,
    pipelines: std.AutoHashMapUnmanaged(*sys.WorkTree, *sys.Pipeline),

    pub fn init(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, system: *sys.System, wt: *sys.WorkTree) !State {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = try std.Io.Dir.realPath(dir, io, &cwd_buf);
        const wd_path = try alloc.dupeZ(u8, cwd_buf[0..cwd_len]);
        errdefer alloc.free(wd_path);

        const pipeline = try alloc.create(sys.Pipeline);
        errdefer alloc.destroy(pipeline);
        try pipeline.init(system, wt, alloc);
        errdefer pipeline.deinit();

        var pipelines: std.AutoHashMapUnmanaged(*sys.WorkTree, *sys.Pipeline) = .{};
        try pipelines.put(alloc, wt, pipeline);
        errdefer pipelines.deinit(alloc);

        return .{
            .file_tree = filetree.State.init(),
            .inspector_state = inspector.State.init(),
            .job_forrest_state = job.JobForrest.init(alloc),
            .watchlist_state = try watchlist.State.init(alloc),
            .output_state = .{},
            .focus = .left,
            .right_pane = null,
            .wd_path = wd_path,
            .keymap = KeyMap.init(),
            .system = system,
            .pipelines = pipelines,
        };
    }

    pub fn deinit(self: *State, alloc: std.mem.Allocator) void {
        var pit = self.pipelines.valueIterator();
        while (pit.next()) |pipeline| {
            pipeline.*.deinit();
            alloc.destroy(pipeline.*);
        }
        self.pipelines.deinit(alloc);
        self.watchlist_state.deinit(alloc);
        self.inspector_state.deinit(alloc);
        self.job_forrest_state.deinit(alloc);
        self.file_tree.deinit(alloc);
        alloc.free(self.wd_path);
    }

    pub fn apply(self: *State, alloc: std.mem.Allocator, io: std.Io, action: UserInput) void {
        switch (action) {
            .cursor_up => self.applyCursorUp(alloc, io),
            .cursor_down => self.applyCursorDown(alloc, io),
            .cursor_left => self.applyCursorLeft(alloc, io),
            .cursor_right => self.applyCursorRight(alloc, io),
            .cursor_toggle => self.applyCursorToggle(alloc),
            .toggle_watchlist => self.applyToggleWatchlist(alloc),
            .show_inspector => self.applyShowInspector(alloc, io),
            .show_output => self.applyShowOutput(),
            .show_job_forrest => self.applyShowJobForrest(),
            .focus_right => self.applyFocusRight(),
            .focus_left => self.focus = .left,
            .selection_changed => self.applySelectionChanged(alloc, io),
            .update_fs => |fs| self.applyUpdateFS(alloc, io, fs),
        }
    }

    fn applyUpdateFS(self: *State, alloc: std.mem.Allocator, io: std.Io, fs: wantfs.MemFS) void {
        defer freeFS(alloc, fs);
        self.file_tree.replaceFromFS(alloc, fs) catch return;
        self.applySelectionChanged(alloc, io);
    }

    fn applyCursorUp(self: *State, alloc: std.mem.Allocator, io: std.Io) void {
        switch (self.focus) {
            .left => {
                _ = self.file_tree.cursorUp();
                self.applySelectionChanged(alloc, io);
            },
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorUp(),
                .output => {},
                .job_forrest => self.job_forrest_state.apply(alloc, .cursor_up),
            },
        }
    }

    fn applyCursorDown(self: *State, alloc: std.mem.Allocator, io: std.Io) void {
        switch (self.focus) {
            .left => {
                _ = self.file_tree.cursorDown();
                self.applySelectionChanged(alloc, io);
            },
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorDown(),
                .output => {},
                .job_forrest => self.job_forrest_state.apply(alloc, .cursor_down),
            },
        }
    }

    fn applyCursorLeft(self: *State, alloc: std.mem.Allocator, io: std.Io) void {
        switch (self.focus) {
            .left => {
                if (self.file_tree.cursorLeft()) |_| {
                    self.file_tree.rebuildVisible(alloc) catch {};
                    self.applySelectionChanged(alloc, io);
                }
            },
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorLeft(),
                .output => {},
                .job_forrest => self.job_forrest_state.apply(alloc, .cursor_left),
            },
        }
    }

    fn applyCursorRight(self: *State, alloc: std.mem.Allocator, io: std.Io) void {
        switch (self.focus) {
            .left => {
                if (self.file_tree.cursorRight()) |_| {
                    self.file_tree.rebuildVisible(alloc) catch {};
                    self.applySelectionChanged(alloc, io);
                }
            },
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorRight(),
                .output => {},
                .job_forrest => self.job_forrest_state.apply(alloc, .cursor_right),
            },
        }
    }

    fn applyCursorToggle(self: *State, alloc: std.mem.Allocator) void {
        switch (self.focus) {
            .left => self.file_tree.cursorToggle(alloc),
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorToggle(),
                .output => {},
                .job_forrest => self.job_forrest_state.apply(alloc, .cursor_toggle),
            },
        }
    }

    fn applyToggleWatchlist(self: *State, alloc: std.mem.Allocator) void {
        const rel = self.file_tree.currentSelectedPath() orelse return;
        self.watchlist_state.toggle(alloc, rel);
        self.file_tree.toggleWatchlist(alloc);

        var owned = self.buildPipelineQuery(alloc) catch return;
        defer owned.deinit(alloc);

        var it = self.pipelines.valueIterator();
        while (it.next()) |pipeline| {
            pipeline.*.setQuery(owned.query) catch {};
        }
    }

    pub const OwnedPipelineQuery = struct {
        query: wantfs.PathSet,
        paths: [][]u8,
        children: []wantfs.PathSet,

        pub fn deinit(self: *OwnedPipelineQuery, alloc: std.mem.Allocator) void {
            for (self.paths) |p| alloc.free(p);
            alloc.free(self.paths);
            alloc.free(self.children);
            self.* = undefined;
        }
    };

    pub fn buildPipelineQuery(self: *const State, alloc: std.mem.Allocator) !OwnedPipelineQuery {
        var owned_paths_list = std.ArrayList([]u8).empty;
        errdefer {
            for (owned_paths_list.items) |p| alloc.free(p);
            owned_paths_list.deinit(alloc);
        }

        var children_list = std.ArrayList(wantfs.PathSet).empty;
        errdefer children_list.deinit(alloc);

        for (self.watchlist_state.paths.items) |p| {
            const unit_path = try alloc.dupe(u8, p);
            try owned_paths_list.append(alloc, unit_path);
            try children_list.append(alloc, .{ .unit = unit_path });

            if (self.file_tree.pathIsDir(p)) {
                const prefix_path = try std.fmt.allocPrint(alloc, "{s}/", .{p});
                try owned_paths_list.append(alloc, prefix_path);
                try children_list.append(alloc, .{ .prefix = prefix_path });
            }
        }

        const owned_paths = try owned_paths_list.toOwnedSlice(alloc);
        errdefer {
            for (owned_paths) |p| alloc.free(p);
            alloc.free(owned_paths);
        }

        const children = try children_list.toOwnedSlice(alloc);
        errdefer alloc.free(children);

        var query: wantfs.PathSet = .empty;
        if (children.len == 1) {
            query = children[0];
        } else if (children.len > 1) {
            query = .{ .OR = children };
        }

        return .{
            .query = query,
            .paths = owned_paths,
            .children = children,
        };
    }

    pub fn primaryWorkTree(self: *const State) ?*sys.WorkTree {
        var it = self.pipelines.keyIterator();
        if (it.next()) |wt| return wt.*;
        return null;
    }

    fn applyShowInspector(self: *State, alloc: std.mem.Allocator, io: std.Io) void {
        self.right_pane = .inspector;
        self.applySelectionChanged(alloc, io);
    }

    fn applyShowOutput(self: *State) void {
        self.right_pane = .output;
    }

    fn applyShowJobForrest(self: *State) void {
        self.right_pane = .job_forrest;
    }

    fn applyFocusRight(self: *State) void {
        if (self.right_pane == null) {
            self.right_pane = .inspector;
        }
        self.focus = .right;
    }

    fn applySelectionChanged(self: *State, alloc: std.mem.Allocator, io: std.Io) void {
        const rel = self.file_tree.currentSelectedPath();
        const info = self.file_tree.currentSelectedInfo();
        self.inspector_state.changePath(alloc, io, self.wd_path, rel, info);
    }

    pub fn render(self: *State, alloc: std.mem.Allocator, io: std.Io) void {
        const ctx = framectx.FrameCtx.init();

        self.job_forrest_state.refreshFromSystem(alloc, self.system);
        self.inspector_state.update(alloc);

        drawHeaderWithFps(self.wd_path);

        if (ctx.isKeyPressed(self.keymap.cursor_up_key, true)) self.apply(alloc, io, .cursor_up);
        if (ctx.isKeyPressed(self.keymap.cursor_down_key, true)) self.apply(alloc, io, .cursor_down);
        if (ctx.isKeyPressed(self.keymap.cursor_left_key, false)) self.apply(alloc, io, .cursor_left);
        if (ctx.isKeyPressed(self.keymap.cursor_right_key, false)) self.apply(alloc, io, .cursor_right);
        if (ctx.isKeyPressed(self.keymap.cursor_toggle_key, false)) self.apply(alloc, io, .cursor_toggle);
        const show_inspector = ctx.isChordPressed(self.keymap.show_inspector_chord);
        if (ctx.isKeyPressed(self.keymap.focus_right_key, false) and !show_inspector) self.apply(alloc, io, .focus_right);
        if (ctx.isChordPressed(self.keymap.toggle_watchlist_chord)) self.apply(alloc, io, .toggle_watchlist);
        if (show_inspector) self.apply(alloc, io, .show_inspector);
        if (ctx.isChordPressed(self.keymap.show_output_chord)) self.apply(alloc, io, .show_output);
        if (ctx.isChordPressed(self.keymap.show_job_forrest_chord)) self.apply(alloc, io, .show_job_forrest);
        if (ctx.isKeyPressed(self.keymap.focus_left_key, false)) self.apply(alloc, io, .focus_left);

        self.draw(alloc, io, ctx);
    }

    fn draw(self: *State, alloc: std.mem.Allocator, io: std.Io, ctx: framectx.FrameCtx) void {
        const alpha: f32 = @floatCast(0.50 + 0.30 * @sin(ctx.time * 1.25));

        const tree_border: c.ImVec4 = if (self.focus == .left)
            .{ .x = 0.25, .y = 0.30, .z = 0.50, .w = 1.0 }
        else
            .{ .x = 0.08, .y = 0.08, .z = 0.12, .w = 1.0 };

        c.ImGui_PushStyleColorImVec4(c.ImGuiCol_Border, tree_border);
        const tree_width = @max(filetree_min_width, self.file_tree.content_width);
        if (c.ImGui_BeginChild("tree", .{ .x = tree_width, .y = 0 }, c.ImGuiChildFlags_Borders, c.ImGuiWindowFlags_NoScrollbar)) {
            defer c.ImGui_EndChild();
            const pos = c.ImGui_GetWindowPos();
            const size = c.ImGui_GetWindowSize();
            const tree_ctx = ctx.transformSized(pos, size);

            const line_h = c.ImGui_GetTextLineHeight();
            var i: usize = 0;
            const prev_sel = self.file_tree.active;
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
            if (prev_sel != self.file_tree.active) {
                self.apply(alloc, io, .selection_changed);
            }

            self.file_tree.content_width = self.file_tree.draw(tree_ctx);

            if (self.focus != .left) {
                const wm_region = framectx.Region{
                    .x = 0,
                    .y = size.y * 0.75,
                    .w = size.x,
                    .h = size.y * 0.25,
                };
                drawPaneWatermark(tree_ctx, wm_region, "Press ESC to focus left pane", alpha);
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
            const pos = c.ImGui_GetWindowPos();
            const size = c.ImGui_GetWindowSize();
            const right_ctx = ctx.transformSized(pos, size);

            if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.draw(right_ctx),
                .output => self.output_state.draw(alloc, io, &self.pipelines, right_ctx),
                .job_forrest => self.job_forrest_state.draw(right_ctx, io),
            };

            if (self.focus != .right) {
                const wm_region = framectx.Region{
                    .x = 0,
                    .y = size.y * 0.75,
                    .w = size.x,
                    .h = size.y * 0.25,
                };
                var watermark_buf: [256]u8 = undefined;
                const watermark = std.fmt.bufPrint(
                    &watermark_buf,
                    "Press {s} to focus right\nPress {s} to show inspector\nPress {s} to show output\nPress {s} to show jobs",
                    .{
                        self.keymap.focus_right_label,
                        self.keymap.show_inspector_label,
                        self.keymap.show_output_label,
                        self.keymap.show_job_forrest_label,
                    },
                ) catch "";
                drawPaneWatermark(right_ctx, wm_region, watermark, alpha);
            }
        }
        c.ImGui_PopStyleColor();
    }
};

fn drawHeaderWithFps(wd_path: [:0]const u8) void {
    const top_line_pos = c.ImGui_GetCursorScreenPos();
    c.ImGui_TextUnformatted(wd_path.ptr);

    const io_state = c.ImGui_GetIO();
    var fps_buf: [32:0]u8 = undefined;
    const fps_txt = std.fmt.bufPrintZ(&fps_buf, "{d:.0} FPS", .{io_state.*.Framerate}) catch "? FPS";
    const fps_size = c.ImGui_CalcTextSize(@ptrCast(fps_txt.ptr));

    const win_pos = c.ImGui_GetWindowPos();
    const win_size = c.ImGui_GetWindowSize();
    const style = c.ImGui_GetStyle();
    const fps_x = win_pos.x + win_size.x - style.*.WindowPadding.x - fps_size.x;
    c.ImGui_SetCursorScreenPos(.{ .x = fps_x, .y = top_line_pos.y });
    c.ImGui_TextUnformatted(@ptrCast(fps_txt.ptr));

    c.ImGui_SetCursorScreenPos(.{
        .x = top_line_pos.x,
        .y = top_line_pos.y + c.ImGui_GetTextLineHeightWithSpacing(),
    });
    c.ImGui_Separator();
}

fn drawPaneWatermark(ctx: framectx.FrameCtx, r: framectx.Region, text: []const u8, alpha: f32) void {
    ctx.setFontScale(2.0);
    defer ctx.setFontScale(1.0);

    const line_h = ctx.lineHeight();
    const line_gap = line_h * 0.4;

    var line_count: usize = 0;
    var max_w: f32 = 0;
    var pass1 = std.mem.splitScalar(u8, text, '\n');
    while (pass1.next()) |line| {
        var line_buf: [256]u8 = undefined;
        const n = @min(line.len, line_buf.len - 1);
        @memcpy(line_buf[0..n], line[0..n]);
        line_buf[n] = 0;
        const size = ctx.textSize(@ptrCast(&line_buf));
        if (size.x > max_w) max_w = size.x;
        line_count += 1;
    }
    if (line_count == 0) return;

    const total_h = @as(f32, @floatFromInt(line_count)) * line_h +
        @as(f32, @floatFromInt(line_count - 1)) * line_gap;
    var y = r.y + (r.h - total_h) * 0.5;

    var pass2 = std.mem.splitScalar(u8, text, '\n');
    while (pass2.next()) |line| {
        var line_buf: [256]u8 = undefined;
        const n = @min(line.len, line_buf.len - 1);
        @memcpy(line_buf[0..n], line[0..n]);
        line_buf[n] = 0;
        const size = ctx.textSize(@ptrCast(&line_buf));
        const x = r.x + (r.w - size.x) * 0.5;
        ctx.textAlpha(x, y, @ptrCast(&line_buf), alpha);
        y += line_h + line_gap;
    }
}

fn freeFS(alloc: std.mem.Allocator, fs: wantfs.MemFS) void {
    for (fs.entries) |entry| {
        alloc.free(entry.key.path);
    }
    alloc.free(fs.entries);
}
