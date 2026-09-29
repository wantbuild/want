const std = @import("std");
const rl = @import("raylib");
const fileview = @import("fileview.zig");
const inspector = @import("inspector.zig");
const job = @import("job.zig");
const output = @import("output.zig");
const palette = @import("palette.zig");
const watchlist = @import("watchlist.zig");
const framectx = @import("../framectx.zig");
const git = @import("git");
const wantfs = @import("wantfs");
const want = @import("want");
const pipeline = @import("pipeline");
const sys = @import("sys");

const filetree_min_width: f32 = 500;
const selection_base_color: framectx.U32 = 0xFF7F6C3F;

pub const KeyMap = struct {
    cursor_up_key: framectx.Key,
    cursor_down_key: framectx.Key,
    cursor_left_key: framectx.Key,
    cursor_right_key: framectx.Key,
    open_palette_key: framectx.Key,
    pick_select_key: framectx.Key,
    job_toggle_input_key: framectx.Key,
    job_toggle_output_key: framectx.Key,
    job_toggle_children_key: framectx.Key,
    job_toggle_telemetry_key: framectx.Key,
    focus_right_key: framectx.Key,
    toggle_watchlist_chord: framectx.KeyChord,
    show_inspector_chord: framectx.KeyChord,
    show_output_chord: framectx.KeyChord,
    show_job_forrest_chord: framectx.KeyChord,
    increase_font_chord: framectx.KeyChord,
    decrease_font_chord: framectx.KeyChord,
    focus_left_key: framectx.Key,
    launch_terminal_key: framectx.Key,

    focus_right_label: []const u8,
    open_palette_label: []const u8,
    show_inspector_label: []const u8,
    show_output_label: []const u8,
    show_job_forrest_label: []const u8,

    pub fn init() KeyMap {
        return .{
            .cursor_up_key = .up,
            .cursor_down_key = .down,
            .cursor_left_key = .left,
            .cursor_right_key = .right,
            .open_palette_key = .space,
            .pick_select_key = .f,
            .job_toggle_input_key = .i,
            .job_toggle_output_key = .o,
            .job_toggle_children_key = .c,
            .job_toggle_telemetry_key = .y,
            .focus_right_key = .i,
            .toggle_watchlist_chord = .{ .key = .w, .ctrl = false },
            .show_inspector_chord = .{ .key = .i, .ctrl = true },
            .show_output_chord = .{ .key = .o, .ctrl = true },
            .show_job_forrest_chord = .{ .key = .j, .ctrl = true },
            .increase_font_chord = .{ .key = .equal, .ctrl = true },
            .decrease_font_chord = .{ .key = .minus, .ctrl = true },
            .focus_left_key = .escape,
            .launch_terminal_key = .t,

            .focus_right_label = "I",
            .open_palette_label = "SPACE",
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
    increase_font,
    decrease_font,
    focus_right,
    focus_left,
    selection_changed,
    update_fs: struct {
        wt: *pipeline.WorkTree,
        fs: wantfs.MemFS,
    },
};

pub const Focus = enum { left, right };
pub const RightPane = enum { inspector, output, job_forrest };
pub const PaletteType = enum { none, default };

pub const Action = union(enum) {
    launch_tool: struct {
        // Both the path and handle are owned by the action
        path: []const u8,
        snapshot: *pipeline.Handle,
    },
};

pub const State = struct {
    file_view: fileview.State,
    inspector_state: inspector.State,
    job_forrest_state: job.JobForrest,
    watchlist_state: watchlist.State,
    output_state: output,
    style: framectx.Style,
    focus: Focus,
    right_pane: ?RightPane,
    wd_path: [:0]const u8,
    keymap: KeyMap,
    selection_color: framectx.U32,
    system: *sys.System,
    pipelines: std.AutoHashMapUnmanaged(*pipeline.WorkTree, *pipeline.Pipeline),
    font_size: f32,
    active_palette: PaletteType,
    palette_state: palette.State,
    repo_remote_url: ?[:0]const u8,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, repo: git.Repo, system: *sys.System, worktrees: []const *pipeline.WorkTree, state_lock: *std.Io.Mutex) !State {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = try std.Io.Dir.realPath(repo.dir, io, &cwd_buf);
        const wd_path = try alloc.dupeSentinel(u8, cwd_buf[0..cwd_len], 0);
        errdefer alloc.free(wd_path);

        const remote_url = repo.getFirstRemoteUrl(alloc, io) catch null;
        var remote_url_z: ?[:0]const u8 = null;
        if (remote_url) |url| {
            remote_url_z = alloc.dupeSentinel(u8, url, 0) catch null;
            alloc.free(url);
        }

        var pipelines: std.AutoHashMapUnmanaged(*pipeline.WorkTree, *pipeline.Pipeline) = .{};
        errdefer pipelines.deinit(alloc);

        for (worktrees) |wt| {
            const pl = try pipeline.Pipeline.init(system, wt, .{
                // The builder is stateless; the system is passed as the
                // borrowed, opaque context the pipeline holds.
                .ctx = @ptrCast(system),
                .func = want.buildTask,
            });
            errdefer pl.deinit();
            try pipelines.put(alloc, wt, pl);
        }

        return .{
            .file_view = try fileview.State.init(alloc, io, worktrees),
            .inspector_state = inspector.State.init(),
            .job_forrest_state = job.JobForrest.init(alloc, io, state_lock, selection_base_color),
            .watchlist_state = try watchlist.State.init(alloc),
            .output_state = .{},
            .style = framectx.Style.init(),
            .focus = .left,
            .right_pane = .job_forrest,
            .wd_path = wd_path,
            .keymap = KeyMap.init(),
            .selection_color = selection_base_color,
            .system = system,
            .pipelines = pipelines,
            .font_size = framectx.getBaseFontSize(),
            .active_palette = .none,
            .palette_state = palette.State.init("ESC or SPACE", &.{}),
            .repo_remote_url = remote_url_z,
        };
    }

    pub fn deinit(self: *State, alloc: std.mem.Allocator) void {
        var pit = self.pipelines.valueIterator();
        while (pit.next()) |pl| pl.*.deinit();
        self.pipelines.deinit(alloc);
        self.watchlist_state.deinit(alloc);
        self.inspector_state.deinit(alloc);
        self.job_forrest_state.deinit(alloc);
        self.clearPalette(alloc);
        self.file_view.deinit(alloc);
        self.palette_state.deinit();
        alloc.free(self.wd_path);
        if (self.repo_remote_url) |url| alloc.free(url);
    }

    pub fn telemStop(self: *State) void {
        self.job_forrest_state.telemStop();
    }

    pub fn clearPalette(self: *State, alloc: std.mem.Allocator) void {
        for (self.palette_state.entries) |entry| {
            switch (entry.action) {
                .launch_tool => |t| {
                    alloc.free(t.path);
                    t.snapshot.deinit();
                    alloc.destroy(t.snapshot);
                },
            }
        }
        alloc.free(self.palette_state.entries);
        self.palette_state.entries = &.{};
    }

    pub fn populatePalette(self: *State, alloc: std.mem.Allocator, io: std.Io) void {
        var entries = std.ArrayList(palette.Entry).empty;
        defer entries.deinit(alloc);

        const rel_path = self.file_view.currentSelectedPath() orelse "";
        const path_copy = alloc.dupe(u8, rel_path) catch return;

        var handle_ptr: ?*pipeline.Handle = null;
        if (self.primaryWorkTree()) |wt| {
            if (wt.view(io, null)) |handle| {
                handle_ptr = handle.clone(alloc) catch null;
                var mut_h = handle;
                mut_h.deinit();
            } else |_| {}
        }

        if (handle_ptr) |ptr| {
            entries.append(alloc, .{
                .key = .t,
                .description = "launch a tool",
                .action = .{ .launch_tool = .{ .path = path_copy, .snapshot = ptr } },
            }) catch {
                alloc.free(path_copy);
                ptr.deinit();
                alloc.destroy(ptr);
                return;
            };
        } else {
            alloc.free(path_copy);
        }

        self.palette_state.entries = entries.toOwnedSlice(alloc) catch &.{};
    }

    pub fn performAction(self: *State, action: Action, alloc: std.mem.Allocator) void {
        _ = self;
        _ = alloc;
        switch (action) {
            .launch_tool => |t| {
                std.log.info("Action performed: launch_tool path={s} handle={*}", .{ t.path, t.snapshot });
                // We do NOT free the Action here because clearPalette handles freeing all entries' actions.
            },
        }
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
            .increase_font => self.applyIncreaseFont(),
            .decrease_font => self.applyDecreaseFont(),
            .focus_right => self.applyFocusRight(),
            .focus_left => self.focus = .left,
            .selection_changed => self.applySelectionChanged(alloc, io),
            .update_fs => |data| self.applyUpdateFS(alloc, io, data.wt, data.fs),
        }
    }

    fn pathExists(io: std.Io, path: []const u8) bool {
        _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
        return true;
    }

    fn getenvOrDefault(name: [:0]const u8, default: []const u8) []const u8 {
        const value = std.c.getenv(name) orelse return default;
        return std.mem.span(value);
    }

    fn applyUpdateFS(self: *State, alloc: std.mem.Allocator, io: std.Io, wt: *pipeline.WorkTree, fs: wantfs.MemFS) void {
        defer freeFS(alloc, fs);
        self.file_view.replaceFromFS(alloc, wt, fs) catch return;
        self.applySelectionChanged(alloc, io);
    }

    fn applyCursorUp(self: *State, alloc: std.mem.Allocator, io: std.Io) void {
        switch (self.focus) {
            .left => {
                self.file_view.cursorUp();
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
                self.file_view.cursorDown();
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
                self.file_view.cursorLeft(alloc);
                self.applySelectionChanged(alloc, io);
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
                self.file_view.cursorRight(alloc);
                self.applySelectionChanged(alloc, io);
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
            .left => self.file_view.cursorToggle(alloc),
            .right => if (self.right_pane) |rp| switch (rp) {
                .inspector => self.inspector_state.cursorToggle(),
                .output => {},
                .job_forrest => self.job_forrest_state.apply(alloc, .cursor_toggle),
            },
        }
    }

    fn applyToggleWatchlist(self: *State, alloc: std.mem.Allocator) void {
        const rel = self.file_view.currentSelectedPath() orelse return;
        self.watchlist_state.toggle(alloc, rel);
        self.file_view.toggleWatchlist(alloc);

        var owned = self.buildPipelineQuery(alloc) catch return;
        defer owned.deinit(alloc);

        var it = self.pipelines.valueIterator();
        while (it.next()) |pl| {
            pl.*.setQuery(owned.children) catch {};
        }
    }

    pub const OwnedPipelineQuery = struct {
        /// children is the build query: the any-of list of specs derived
        /// from the watchlist.
        paths: [][]u8,
        children: []want.PathSet,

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

        var children_list = std.ArrayList(want.PathSet).empty;
        errdefer children_list.deinit(alloc);

        for (self.watchlist_state.paths.items) |p| {
            const unit_path = try alloc.dupe(u8, p);
            try owned_paths_list.append(alloc, unit_path);
            try children_list.append(alloc, .{ .unit = unit_path });

            if (self.file_view.pathIsDir(p)) {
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

        return .{
            .paths = owned_paths,
            .children = children,
        };
    }

    pub fn primaryWorkTree(self: *const State) ?*pipeline.WorkTree {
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

    fn applyIncreaseFont(self: *State) void {
        self.font_size = @min(72.0, self.font_size + 2.0);
        framectx.setBaseFontSize(self.font_size);
    }

    fn applyDecreaseFont(self: *State) void {
        self.font_size = @max(10.0, self.font_size - 2.0);
        framectx.setBaseFontSize(self.font_size);
    }

    fn applySelectionChanged(self: *State, alloc: std.mem.Allocator, io: std.Io) void {
        const rel = self.file_view.currentSelectedPath();
        const info = self.file_view.currentSelectedInfo();
        self.inspector_state.changePath(alloc, io, self.wd_path, rel, info);
    }

    pub fn render(self: *State, alloc: std.mem.Allocator, io: std.Io) void {
        const ctx = framectx.FrameCtx.init().withStyle(&self.style);

        self.job_forrest_state.refreshFromSystem(alloc, self.system);
        self.inspector_state.update(alloc);

        var block_input = false;
        if (ctx.isKeyPressed(.escape, false)) {
            if (self.active_palette != .none) {
                self.active_palette = .none;
                block_input = true;
            } else {
                self.apply(alloc, io, .focus_left);
                block_input = true;
            }
        }
        if (ctx.isKeyPressed(self.keymap.open_palette_key, false)) {
            if (self.active_palette == .default) {
                self.active_palette = .none;
                self.clearPalette(alloc);
            } else {
                self.active_palette = .default;
                self.populatePalette(alloc, io);
            }
            block_input = true;
        }

        if (self.active_palette == .default and !block_input) {
            for (self.palette_state.entries) |entry| {
                if (ctx.isKeyPressed(entry.key, false)) {
                    self.performAction(entry.action, alloc);
                    self.active_palette = .none;
                    self.clearPalette(alloc);
                    block_input = true;
                    break;
                }
            }
        }

        if (!block_input and self.active_palette == .none) {
            if (ctx.isKeyPressed(self.keymap.cursor_up_key, true)) self.apply(alloc, io, .cursor_up);
            if (ctx.isKeyPressed(self.keymap.cursor_down_key, true)) self.apply(alloc, io, .cursor_down);
            if (ctx.isKeyPressed(self.keymap.cursor_left_key, false)) self.apply(alloc, io, .cursor_left);
            if (ctx.isKeyPressed(self.keymap.cursor_right_key, false)) self.apply(alloc, io, .cursor_right);
            if (ctx.isKeyPressed(self.keymap.pick_select_key, false)) self.apply(alloc, io, .cursor_toggle);

            const jobs_focused = self.focus == .right and self.right_pane == .job_forrest;
            if (jobs_focused) {
                const shifted = ctx.isShiftDown();
                if (ctx.isKeyPressed(self.keymap.job_toggle_input_key, false)) {
                    if (shifted) self.job_forrest_state.toggleSectionAll(.input) else self.job_forrest_state.toggleSectionSelected(.input);
                }
                if (ctx.isKeyPressed(self.keymap.job_toggle_output_key, false)) {
                    if (shifted) self.job_forrest_state.toggleSectionAll(.output) else self.job_forrest_state.toggleSectionSelected(.output);
                }
                if (ctx.isKeyPressed(self.keymap.job_toggle_children_key, false)) {
                    if (shifted) self.job_forrest_state.toggleSectionAll(.children) else self.job_forrest_state.toggleSectionSelected(.children);
                }
                if (ctx.isKeyPressed(self.keymap.job_toggle_telemetry_key, false)) {
                    if (shifted) self.job_forrest_state.toggleSectionAll(.telemetry) else self.job_forrest_state.toggleSectionSelected(.telemetry);
                }
            }

            const show_inspector = ctx.isChordPressed(self.keymap.show_inspector_chord);
            if (ctx.isKeyPressed(self.keymap.focus_right_key, false) and !show_inspector and !jobs_focused) self.apply(alloc, io, .focus_right);
            if (ctx.isChordPressed(self.keymap.toggle_watchlist_chord)) self.apply(alloc, io, .toggle_watchlist);
            if (show_inspector) self.apply(alloc, io, .show_inspector);
            if (ctx.isChordPressed(self.keymap.show_output_chord)) self.apply(alloc, io, .show_output);
            if (ctx.isChordPressed(self.keymap.show_job_forrest_chord)) self.apply(alloc, io, .show_job_forrest);
            if (ctx.isChordPressed(self.keymap.increase_font_chord)) self.apply(alloc, io, .increase_font);
            if (ctx.isChordPressed(self.keymap.decrease_font_chord)) self.apply(alloc, io, .decrease_font);
            // focus_left is handled above via escape check
        }

        self.draw(alloc, io, ctx);
    }

    fn draw(self: *State, alloc: std.mem.Allocator, io: std.Io, ctx: framectx.FrameCtx) void {
        const alpha: f32 = @floatCast(0.50 + 0.30 * @sin(ctx.time * 1.25));

        const header_h = drawHeaderWithFps(ctx, self.wd_path, self.repo_remote_url);
        const size = ctx.size();
        const screen_w: i32 = @intFromFloat(size.x);
        const screen_h: i32 = @intFromFloat(size.y);

        const pane_inset_px: i32 = 6;
        const body_y_px: i32 = @max(0, @as(i32, @intFromFloat(@ceil(header_h))));

        const pane_x_px: i32 = pane_inset_px;
        const pane_y_px: i32 = body_y_px + pane_inset_px;
        const pane_w_px: i32 = @max(2, screen_w - pane_inset_px * 2);
        const pane_h_px: i32 = @max(2, screen_h - pane_y_px - pane_inset_px);

        const body_y: f32 = @floatFromInt(pane_y_px);
        const body_h: f32 = @floatFromInt(pane_h_px);

        const pane_w: f32 = @floatFromInt(pane_w_px);
        const max_tree = @max(120.0, pane_w - 200.0);
        const tree_width_raw = @min(@max(filetree_min_width, self.file_view.content_width), max_tree);
        const tree_width_px: i32 = @max(1, @min(@as(i32, @intFromFloat(tree_width_raw)), pane_w_px - 2));

        const tree_x_px: i32 = pane_x_px;
        const right_x_px: i32 = tree_x_px + tree_width_px + 1;
        const right_w_px: i32 = @max(1, pane_w_px - tree_width_px - 1);

        const tree_x: f32 = @floatFromInt(tree_x_px);
        const tree_width: f32 = @floatFromInt(tree_width_px);
        const right_x: f32 = @floatFromInt(right_x_px);
        const right_w: f32 = @floatFromInt(right_w_px);

        const content_inset: f32 = 2;
        const tree_ctx = ctx.transformSized(
            .{ .x = tree_x + content_inset, .y = body_y + content_inset },
            .{ .x = @max(1, tree_width - content_inset * 2), .y = @max(1, body_h - content_inset * 2) },
        );
        const right_ctx = ctx.transformSized(
            .{ .x = right_x + content_inset, .y = body_y + content_inset },
            .{ .x = @max(1, right_w - content_inset * 2), .y = @max(1, body_h - content_inset * 2) },
        );
        const tree_size = tree_ctx.size();
        const right_size = right_ctx.size();

        const prev_sel = self.file_view.currentSelectedPath();

        // Let the file_view handle its own mouse events if needed, but for now we'll
        // delegate drawing. We need to clip the whole left pane.

        tree_ctx.beginClip(.{ .x = 0, .y = 0, .w = tree_size.x, .h = tree_size.y });
        _ = self.file_view.draw(tree_ctx);
        if (self.focus != .left) {
            const wm_region = framectx.Region{
                .x = 0,
                .y = tree_size.y * 0.75,
                .w = tree_size.x,
                .h = tree_size.y * 0.25,
            };
            drawPaneWatermark(tree_ctx, wm_region, "Press ESC to focus left pane", alpha);
        }
        tree_ctx.endClip();

        const current_sel = self.file_view.currentSelectedPath();
        const sel_changed = if (prev_sel) |p|
            if (current_sel) |c| !std.mem.eql(u8, p, c) else true
        else
            current_sel != null;

        if (sel_changed) {
            self.apply(alloc, io, .selection_changed);
        }

        right_ctx.beginClip(.{ .x = 0, .y = 0, .w = right_size.x, .h = right_size.y });
        if (self.right_pane) |rp| switch (rp) {
            .inspector => self.inspector_state.draw(right_ctx),
            .output => self.output_state.draw(alloc, io, &self.pipelines, right_ctx),
            .job_forrest => self.job_forrest_state.draw(right_ctx, io, self.focus == .right),
        };

        if (self.focus != .right) {
            const wm_region = framectx.Region{
                .x = 0,
                .y = right_size.y * 0.75,
                .w = right_size.x,
                .h = right_size.y * 0.25,
            };
            var watermark_buf: [256]u8 = undefined;
            const watermark = std.fmt.bufPrint(
                &watermark_buf,
                "Press {s: <5} to open command palette\nPress {s: <5} to focus content",
                .{
                    self.keymap.open_palette_label,
                    self.keymap.focus_right_label,
                },
            ) catch "";
            drawPaneWatermark(right_ctx, wm_region, watermark, alpha);
        }
        right_ctx.endClip();

        const tree_border = if (self.focus == .left) self.selection_color else ctx.color(.Border);
        const right_border = if (self.focus == .right) self.selection_color else ctx.color(.Border);
        drawBorder(ctx, .{ .x = tree_x, .y = body_y, .w = tree_width, .h = body_h }, tree_border, self.focus == .left);
        drawBorder(ctx, .{ .x = right_x, .y = body_y, .w = right_w, .h = body_h }, right_border, self.focus == .right);

        if (self.active_palette == .default) {
            self.palette_state.draw(ctx);
        }
    }
};

fn drawHeaderWithFps(ctx: framectx.FrameCtx, wd_path: [:0]const u8, remote_url: ?[:0]const u8) f32 {
    const line_h = ctx.lineHeight();

    var header_buf: [1024]u8 = undefined;
    const header_text = if (remote_url) |url|
        std.fmt.bufPrint(&header_buf, "{s} - {s}", .{ wd_path, url }) catch wd_path
    else
        wd_path;

    ctx.textEx(0, 0, header_text);

    var fps_buf: [32:0]u8 = undefined;
    const fps = std.fmt.bufPrint(&fps_buf, "{d} FPS", .{rl.getFPS()}) catch "? FPS";
    const fps_size = ctx.textSize(fps);
    const fps_x = ctx.size().x - fps_size.x - 4;
    ctx.textEx(fps_x, 0, fps);

    const sep_y = line_h + 4;
    ctx.rectFilled(0, sep_y, ctx.size().x, 1, ctx.color(.Border));
    return sep_y + 4;
}

fn drawBorder(ctx: framectx.FrameCtx, r: framectx.Region, col: framectx.U32, animate: bool) void {
    const x_px: i32 = @as(i32, @intFromFloat(@floor(r.x)));
    const y_px: i32 = @as(i32, @intFromFloat(@floor(r.y)));
    const w_px: i32 = @max(1, @as(i32, @intFromFloat(@floor(r.w))));
    const h_px: i32 = @max(1, @as(i32, @intFromFloat(@floor(r.h))));

    const x: f32 = @floatFromInt(x_px);
    const y: f32 = @floatFromInt(y_px);
    const w: f32 = @floatFromInt(w_px);
    const h: f32 = @floatFromInt(h_px);

    const thickness_px: i32 = 2;
    const thickness: f32 = @floatFromInt(thickness_px);
    const speed = std.math.pi * 2.0;
    const pulse_col = if (animate) framectx.selectionFlicker(col, ctx.time, speed, 0.5) else col;

    const horiz_segments: i32 = @max(16, @min(96, w_px));
    const vert_segments: i32 = @max(16, @min(96, h_px));

    var i: i32 = 0;
    while (i < horiz_segments) : (i += 1) {
        const x0_i = x_px + @divTrunc(i * w_px, horiz_segments);
        const x1_i = x_px + @divTrunc((i + 1) * w_px, horiz_segments);
        const seg_w_i = @max(1, x1_i - x0_i);

        const sx = @as(f32, @floatFromInt(x0_i + @divTrunc(seg_w_i, 2)));

        _ = sx;
        const top_col = pulse_col;
        const bottom_col = pulse_col;

        ctx.rectFilled(@floatFromInt(x0_i), y, @floatFromInt(seg_w_i), thickness, top_col);
        ctx.rectFilled(@floatFromInt(x0_i), y + h - thickness, @floatFromInt(seg_w_i), thickness, bottom_col);
    }

    i = 0;
    while (i < vert_segments) : (i += 1) {
        const y0_i = y_px + @divTrunc(i * h_px, vert_segments);
        const y1_i = y_px + @divTrunc((i + 1) * h_px, vert_segments);
        const seg_h_i = @max(1, y1_i - y0_i);

        const sy = @as(f32, @floatFromInt(y0_i + @divTrunc(seg_h_i, 2)));

        _ = sy;
        const left_col = pulse_col;
        const right_col = pulse_col;

        ctx.rectFilled(x, @floatFromInt(y0_i), thickness, @floatFromInt(seg_h_i), left_col);
        ctx.rectFilled(x + w - thickness, @floatFromInt(y0_i), thickness, @floatFromInt(seg_h_i), right_col);
    }
}

fn drawPaneWatermark(ctx: framectx.FrameCtx, r: framectx.Region, text: []const u8, alpha: f32) void {
    const preferred_scales = [_]f32{ 2.0, 1.5, 1.0 };
    var chosen_scale: f32 = preferred_scales[preferred_scales.len - 1];

    const avail_w = @max(r.w - 12, 1);
    for (preferred_scales) |candidate| {
        ctx.setFontScale(candidate);
        var max_w: f32 = 0;
        var probe = std.mem.splitScalar(u8, text, '\n');
        while (probe.next()) |line| {
            const size = ctx.textSize(line);
            if (size.x > max_w) max_w = size.x;
        }
        if (max_w <= avail_w) {
            chosen_scale = candidate;
            break;
        }
    }

    ctx.setFontScale(chosen_scale);
    defer ctx.setFontScale(1.0);

    const nominal_line_h = ctx.lineHeight();
    const line_gap = nominal_line_h * 0.25;

    var line_count: usize = 0;
    var line_heights: [16]f32 = undefined;
    var total_h: f32 = 0;
    var block_max_w: f32 = 0;
    var pass1 = std.mem.splitScalar(u8, text, '\n');
    while (pass1.next()) |line| {
        if (line_count >= line_heights.len) break;
        const size = ctx.textSize(line);
        const h = @max(size.y, nominal_line_h * 0.75);
        if (size.x > block_max_w) block_max_w = size.x;
        line_heights[line_count] = h;
        total_h += h;
        line_count += 1;
    }
    if (line_count == 0) return;
    total_h += @as(f32, @floatFromInt(line_count - 1)) * line_gap;
    var y = r.y + (r.h - total_h) * 0.5;
    const block_x = r.x + (r.w - block_max_w) * 0.5;

    var pass2 = std.mem.splitScalar(u8, text, '\n');
    var line_idx: usize = 0;
    while (pass2.next()) |line| {
        if (line_idx >= line_count) break;
        ctx.textAlpha(block_x, y, line, alpha);
        y += line_heights[line_idx] + line_gap;
        line_idx += 1;
    }
}

fn freeFS(alloc: std.mem.Allocator, fs: wantfs.MemFS) void {
    for (fs.entries) |entry| {
        alloc.free(entry.key.path);
    }
    alloc.free(fs.entries);
}
