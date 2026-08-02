const std = @import("std");
const c = @import("c");
const git = @import("../git.zig");

const Children = std.array_list.Managed(*Node);
const NodeList = std.array_list.Managed(*Node);

pub const EntryKind = enum { file, dir };

pub const Node = struct {
    name: []const u8,
    kind: EntryKind,
    expanded: bool,
    checked: bool,
    children: Children,
    parent: ?*Node,
};

pub const State = struct {
    allocator: std.mem.Allocator,
    root: *Node,
    selected: ?*Node,
    visible: NodeList,
    wd_path: []const u8,
    last_mouse_pos: c.ImVec2,
    content_width: f32,
    borderActive: bool,
    watchlist_check: ?*const fn (*anyopaque, []const u8) bool,
    watchlist_ctx: ?*anyopaque,
    selected_paths: std.StringHashMapUnmanaged(void),

    pub fn init(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !State {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = try std.Io.Dir.realPath(dir, io, &cwd_buf);
        const wd_path = try allocator.dupeZ(u8, cwd_buf[0..cwd_len]);

        var gitignore = try git.Gitignore.load(allocator, wd_path);
        defer gitignore.deinit();

        var walk_dir = try std.Io.Dir.openDirAbsolute(io, wd_path, .{ .iterate = true });
        defer walk_dir.close(io);

        var walker = try walk_dir.walk(allocator);
        defer walker.deinit();

        const root_children = try Children.initCapacity(allocator, 0);
        const root = try allocator.create(Node);
        root.* = .{
            .name = wd_path,
            .kind = .dir,
            .expanded = true,
            .checked = false,
            .children = root_children,
            .parent = null,
        };

        while (try walker.next(io)) |entry| {
            if (entry.kind != .file and entry.kind != .directory) continue;
            if (gitignore.matches(entry.path)) continue;

            const kind: EntryKind = if (entry.kind == .directory) .dir else .file;
            try insertEntry(root, allocator, entry.path, kind);
        }

        sortChildren(root);

        const list = try NodeList.initCapacity(allocator, 0);
        return .{
            .allocator = allocator,
            .root = root,
            .selected = root,
            .visible = list,
            .wd_path = wd_path,
            .last_mouse_pos = .{ .x = -1, .y = -1 },
            .content_width = 0,
            .borderActive = false,
            .watchlist_check = null,
            .watchlist_ctx = null,
            .selected_paths = .{},
        };
    }

    pub fn deinit(self: *State) void {
        var it = self.selected_paths.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.selected_paths.deinit(self.allocator);
        self.visible.deinit();
        self.allocator.free(self.wd_path);
        freeNode(self.allocator, self.root);
    }

    pub fn rebuild(self: *State, io: std.Io) !void {
        const wd_path = try self.allocator.dupeZ(u8, self.wd_path[self.wd_path.len..]);
        _ = wd_path;

        const new_state = try init(self.allocator, io, blk: {
            var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            const cwd_len = try std.Io.Dir.realPath(std.Io.Dir.cwd(), io, &cwd_buf);
            const dir = try std.Io.Dir.openDirAbsolute(io, cwd_buf[0..cwd_len], .{ .iterate = true });
            break :blk dir;
        });
        defer {
            var tmp = new_state;
            tmp.visible.deinit();
            self.allocator.free(tmp.wd_path);
            freeNode(self.allocator, tmp.root);
        }

        self.visible.deinit();
        self.allocator.free(self.wd_path);
        freeNode(self.allocator, self.root);

        self.* = new_state;
    }

    pub fn render(self: *State) void {
        self.buildVisible();

        const mouse = c.ImGui_GetMousePos();
        const mouse_moved = mouse.x != self.last_mouse_pos.x or mouse.y != self.last_mouse_pos.y;
        self.last_mouse_pos = mouse;

        self.content_width = 0;

        for (self.visible.items, 0..) |node, i| {
            const is_selected = if (self.selected) |s| s == node else false;
            _ = i;
            self.renderEntry(node, nodeDepth(node), is_selected, mouse_moved);
        }
    }

    fn buildVisible(self: *State) void {
        self.visible.clearRetainingCapacity();
        self.buildVisibleRecurse(self.root);
    }

    fn buildVisibleRecurse(self: *State, node: *Node) void {
        self.visible.append(node) catch {};
        if (node.kind == .dir and node.expanded) {
            for (node.children.items) |child| {
                self.buildVisibleRecurse(child);
            }
        }
    }

    fn selectedIndex(self: *const State) ?usize {
        const sel = self.selected orelse return null;
        for (self.visible.items, 0..) |node, i| {
            if (node == sel) return i;
        }
        return null;
    }

    fn nodeDepth(node: *const Node) usize {
        var depth: usize = 0;
        var current: ?*const Node = node.parent;
        while (current) |p| : (current = p.parent) {
            depth += 1;
        }
        return depth;
    }

    pub fn cursorUp(self: *State) ?[]const u8 {
        if (self.selected == null and self.visible.items.len > 0) {
            self.selected = self.visible.items[0];
            return self.buildPath() catch null;
        }
        if (self.selectedIndex()) |idx| {
            if (idx > 0) {
                self.selected = self.visible.items[idx - 1];
                return self.buildPath() catch null;
            }
        }
        return null;
    }

    pub fn cursorDown(self: *State) ?[]const u8 {
        if (self.selected == null and self.visible.items.len > 0) {
            self.selected = self.visible.items[0];
            return self.buildPath() catch null;
        }
        if (self.selectedIndex()) |idx| {
            if (idx + 1 < self.visible.items.len) {
                self.selected = self.visible.items[idx + 1];
                return self.buildPath() catch null;
            }
        }
        return null;
    }

    pub fn cursorLeft(self: *State) ?[]const u8 {
        const sel = self.selected orelse return null;
        if (sel.kind == .dir and sel.expanded) {
            sel.expanded = false;
        } else if (sel.parent) |p| {
            self.selected = p;
            return self.buildPath() catch null;
        }
        return null;
    }

    pub fn cursorRight(self: *State) ?[]const u8 {
        const sel = self.selected orelse return null;
        if (sel.kind == .dir and !sel.expanded) {
            sel.expanded = true;
        } else if (sel.kind == .dir and sel.children.items.len > 0) {
            self.selected = sel.children.items[0];
            return self.buildPath() catch null;
        }
        return null;
    }

    pub fn cursorToggle(self: *State) void {
        if (self.selected) |_| {
            const rel = self.buildPath() catch return;
            defer self.allocator.free(rel);
            const result = self.selected_paths.getOrPutContext(self.allocator, rel, .{}) catch return;
            if (result.found_existing) {
                self.allocator.free(result.key_ptr.*);
                _ = self.selected_paths.removeContext(rel, .{});
            } else {
                result.key_ptr.* = self.allocator.dupe(u8, rel) catch {
                    _ = self.selected_paths.removeContext(rel, .{});
                    return;
                };
            }
        }
    }

    fn buildPath(self: *State) ![]const u8 {
        return selectedPath(self, self.allocator);
    }

    fn renderEntry(self: *State, node: *Node, depth: usize, is_selected: bool, mouse_moved: bool) void {
        var label_buf: [2048]u8 = undefined;
        var pos: usize = 0;

        label_buf[pos] = ' ';
        pos += 1;
        label_buf[pos] = ' ';
        pos += 1;

        const rel = nodePath(node, self.allocator) catch &.{};
        defer if (rel.len > 0) self.allocator.free(rel);

        const in_watchlist = if (self.watchlist_check) |check|
            check(self.watchlist_ctx.?, rel)
        else
            false;
        label_buf[pos] = if (in_watchlist) 'W' else ' ';
        pos += 1;

        label_buf[pos] = ' ';
        pos += 1;
        label_buf[pos] = ' ';
        pos += 1;

        label_buf[pos] = ' ';
        pos += 1;
        label_buf[pos] = ' ';
        pos += 1;

        for (0..depth * 2) |_| {
            label_buf[pos] = ' ';
            pos += 1;
        }

        for (node.name) |ch| {
            label_buf[pos] = ch;
            pos += 1;
        }
        label_buf[pos] = 0;

        const cursor = c.ImGui_GetCursorScreenPos();

        const label_size = c.ImGui_CalcTextSize(@ptrCast(&label_buf));
        const entry_end = cursor.x + label_size.x;
        if (entry_end > self.content_width) {
            self.content_width = entry_end;
        }

        const no_hover: c.ImVec4 = .{ .x = 0, .y = 0, .z = 0, .w = 0 };
        c.ImGui_PushStyleColorImVec4(c.ImGuiCol_HeaderHovered, no_hover);
        defer c.ImGui_PopStyleColor();

        if (c.ImGui_SelectableEx(@ptrCast(&label_buf), is_selected, 0, .{ .x = 0, .y = 0 })) {
            self.selected = node;
            if (node.kind == .dir) {
                node.expanded = !node.expanded;
            }
        }
        if (mouse_moved and c.ImGui_IsItemHovered(0)) {
            self.selected = node;
        }

        const font_size = c.ImGui_GetFontSize();
        const line_h = c.ImGui_GetTextLineHeight();
        const color = c.ImGui_GetColorU32(c.ImGuiCol_Text);
        const dl = c.ImGui_GetWindowDrawList();
        const half_s = font_size * 0.2;

        if (rel.len > 0 and self.selected_paths.contains(rel)) {
            const cx = cursor.x + font_size * 0.5;
            const cy = cursor.y + line_h * 0.5;
            c.ImDrawList_AddLine(dl,
                .{ .x = cx - half_s, .y = cy },
                .{ .x = cx - half_s * 0.3, .y = cy + half_s * 1.3 },
                color,
            );
            c.ImDrawList_AddLine(dl,
                .{ .x = cx - half_s * 0.3, .y = cy + half_s * 1.3 },
                .{ .x = cx + half_s * 1.5, .y = cy - half_s * 1.0 },
                color,
            );
        }

        if (node.kind == .dir) {
            const cx = cursor.x + font_size * 5 * 0.4;
            const cy = cursor.y + line_h * 0.5;

            if (node.expanded) {
                c.ImDrawList_AddTriangleFilled(dl,
                    .{ .x = cx - half_s, .y = cy - half_s * 0.6 },
                    .{ .x = cx + half_s, .y = cy - half_s * 0.6 },
                    .{ .x = cx, .y = cy + half_s * 1.4 },
                    color,
                );
            } else {
                c.ImDrawList_AddTriangleFilled(dl,
                    .{ .x = cx - half_s * 0.6, .y = cy - half_s },
                    .{ .x = cx + half_s * 1.4, .y = cy },
                    .{ .x = cx - half_s * 0.6, .y = cy + half_s },
                    color,
                );
            }
        }
    }
};

fn sortChildren(node: *Node) void {
    const items = node.children.items;
    std.mem.sort(*Node, items, {}, struct {
        fn lessThan(_: void, a: *Node, b: *Node) bool {
            if (a.kind != b.kind) return a.kind == .dir;
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.lessThan);

    for (items) |child| {
        sortChildren(child);
    }
}

fn insertEntry(root: *Node, allocator: std.mem.Allocator, rel_path: []const u8, kind: EntryKind) !void {
    var parts = std.mem.splitScalar(u8, rel_path, '/');
    var current = root;

    var part_count: usize = 0;
    var counter = std.mem.splitScalar(u8, rel_path, '/');
    while (counter.next()) |_| {
        part_count += 1;
    }

    var i: usize = 0;
    while (parts.next()) |part| : (i += 1) {
        const is_last = i == part_count - 1;
        const node_kind: EntryKind = if (is_last) kind else .dir;

        var found: ?*Node = null;
        for (current.children.items) |child| {
            if (std.mem.eql(u8, child.name, part)) {
                found = child;
                break;
            }
        }

        if (found) |child| {
            if (!is_last) child.kind = .dir;
            current = child;
        } else {
            const name = try allocator.dupe(u8, part);
            const child = try allocator.create(Node);
            const child_children = try Children.initCapacity(allocator, 0);
            child.* = .{
                .name = name,
                .kind = node_kind,
                .expanded = false,
                .checked = false,
                .children = child_children,
                .parent = current,
            };
            try current.children.append(child);
            current = child;
        }
    }
}

pub fn selectedPath(self: *const State, allocator: std.mem.Allocator) ![]const u8 {
        return nodePath(self.selected orelse return error.NoSelection, allocator);
    }

    fn nodePath(node: *const Node, allocator: std.mem.Allocator) ![]const u8 {
    var depth: usize = 0;
    var cur: ?*const Node = node;
    while (cur) |n| : (cur = n.parent) {
        if (n.parent == null) break;
        depth += 1;
    }

    var parts = try allocator.alloc([]const u8, depth);
    defer allocator.free(parts);

    var i: usize = depth;
    cur = node;
    while (cur) |n| : (cur = n.parent) {
        if (n.parent == null) break;
        i -= 1;
        parts[i] = n.name;
    }

    return std.fs.path.join(allocator, parts);
}

fn freeNode(allocator: std.mem.Allocator, node: *Node) void {
    for (node.children.items) |child| {
        freeNode(allocator, child);
    }
    node.children.deinit();
    allocator.free(node.name);
    allocator.destroy(node);
}