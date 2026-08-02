const std = @import("std");
const git = @import("../git.zig");
const framectx = @import("../framectx.zig");

const Children = std.array_list.Managed(*Node);
const NodeList = std.array_list.Managed(*Node);

pub const EntryKind = enum { file, dir };

pub const Node = struct {
    name: []const u8,
    kind: EntryKind,
    expanded: bool,
    children: Children,
    parent: ?*Node,
};

pub const State = struct {
    root: *Node,
    selected: ?*Node,
    visible: NodeList,
    wd_path: []const u8,
    content_width: f32,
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
            .root = root,
            .selected = root,
            .visible = list,
            .wd_path = wd_path,
            .content_width = 0,
            .watchlist_check = null,
            .watchlist_ctx = null,
            .selected_paths = .{},
        };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        var it = self.selected_paths.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        self.selected_paths.deinit(allocator);
        self.visible.deinit();
        allocator.free(self.wd_path);
        freeNode(allocator, self.root);
    }

    pub fn rebuild(self: *State, allocator: std.mem.Allocator, io: std.Io) !void {
        const wd_path = try allocator.dupeZ(u8, self.wd_path[self.wd_path.len..]);
        _ = wd_path;

        const new_state = try init(allocator, io, blk: {
            var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            const cwd_len = try std.Io.Dir.realPath(std.Io.Dir.cwd(), io, &cwd_buf);
            const dir = try std.Io.Dir.openDirAbsolute(io, cwd_buf[0..cwd_len], .{ .iterate = true });
            break :blk dir;
        });
        defer {
            var tmp = new_state;
            tmp.visible.deinit();
            allocator.free(tmp.wd_path);
            freeNode(allocator, tmp.root);
        }

        self.visible.deinit();
        allocator.free(self.wd_path);
        freeNode(allocator, self.root);

        self.* = new_state;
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

    pub fn cursorUp(self: *State, allocator: std.mem.Allocator) ?[]const u8 {
        if (self.selected == null and self.visible.items.len > 0) {
            self.selected = self.visible.items[0];
            return self.buildPath(allocator) catch null;
        }
        if (self.selectedIndex()) |idx| {
            if (idx > 0) {
                self.selected = self.visible.items[idx - 1];
                return self.buildPath(allocator) catch null;
            }
        }
        return null;
    }

    pub fn cursorDown(self: *State, allocator: std.mem.Allocator) ?[]const u8 {
        if (self.selected == null and self.visible.items.len > 0) {
            self.selected = self.visible.items[0];
            return self.buildPath(allocator) catch null;
        }
        if (self.selectedIndex()) |idx| {
            if (idx + 1 < self.visible.items.len) {
                self.selected = self.visible.items[idx + 1];
                return self.buildPath(allocator) catch null;
            }
        }
        return null;
    }

    pub fn cursorLeft(self: *State, allocator: std.mem.Allocator) ?[]const u8 {
        const sel = self.selected orelse return null;
        if (sel.kind == .dir and sel.expanded) {
            sel.expanded = false;
        } else if (sel.parent) |p| {
            self.selected = p;
            return self.buildPath(allocator) catch null;
        }
        return null;
    }

    pub fn cursorRight(self: *State, allocator: std.mem.Allocator) ?[]const u8 {
        const sel = self.selected orelse return null;
        if (sel.kind == .dir and !sel.expanded) {
            sel.expanded = true;
        } else if (sel.kind == .dir and sel.children.items.len > 0) {
            self.selected = sel.children.items[0];
            return self.buildPath(allocator) catch null;
        }
        return null;
    }

    pub fn cursorToggle(self: *State, allocator: std.mem.Allocator) void {
        const rel = self.buildPath(allocator) catch return;
        defer allocator.free(rel);
        const result = self.selected_paths.getOrPutContext(allocator, rel, .{}) catch return;
        if (result.found_existing) {
            allocator.free(result.key_ptr.*);
            _ = self.selected_paths.removeContext(rel, .{});
        } else {
            result.key_ptr.* = allocator.dupe(u8, rel) catch {
                _ = self.selected_paths.removeContext(rel, .{});
                return;
            };
        }
    }

    pub fn setSelectedIndex(self: *State, idx: usize) void {
        if (idx < self.visible.items.len) {
            self.selected = self.visible.items[idx];
        }
    }

    pub fn buildPath(self: *State, allocator: std.mem.Allocator) ![]const u8 {
        return selectedPath(self, allocator);
    }

    pub fn buildVisible(self: *State) void {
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

pub fn draw(self: *const State, allocator: std.mem.Allocator, ctx: framectx.FrameCtx) f32 {
        const font_size = ctx.fontSize();
        const line_h = ctx.lineHeight();
        const text_color = ctx.color(framectx.Col.Text);
        const half_s = font_size * 0.2;
        const col_w = font_size * 0.4;

        var max_w: f32 = 0;
        var label_buf: [2048]u8 = undefined;
        for (self.visible.items, 0..) |node, i| {
            const is_selected = if (self.selected) |s| s == node else false;
            const depth = nodeDepth(node);
            const y = @as(f32, @floatFromInt(i)) * line_h;

            const rel = nodePath(node, allocator) catch &.{};
            defer if (rel.len > 0) allocator.free(rel);

            const checked = rel.len > 0 and self.selected_paths.contains(rel);
            const in_wl = if (self.watchlist_check) |check| check(self.watchlist_ctx.?, rel) else false;

const label = buildLabel(node, depth, &label_buf);

            const label_size = ctx.textSize(@ptrCast(label.ptr));
            const entry_w = 7 * col_w + label_size.x;
            if (entry_w > max_w) max_w = entry_w;

            self.drawEntry(ctx, label, node.kind, node.expanded, y, is_selected, checked, in_wl, font_size, half_s, line_h, text_color);
        }
        return max_w;
    }

    fn buildLabel(node: *const Node, depth: usize, buf: []u8) []u8 {
        var pos: usize = 0;
        for (0..depth * 2) |_| {
            buf[pos] = ' ';
            pos += 1;
        }
        for (node.name) |ch| {
            buf[pos] = ch;
            pos += 1;
        }
        if (node.kind == .dir) {
            buf[pos] = '/';
            pos += 1;
        }
        buf[pos] = 0;
        return buf[0..pos];
    }

    fn drawEntry(
        self: *const State,
        ctx: framectx.FrameCtx,
        label: []const u8,
        kind: EntryKind,
        expanded: bool,
        y: f32,
        is_selected: bool,
        checked: bool,
        in_watchlist: bool,
        font_size: f32,
        half_s: f32,
        line_h: f32,
        text_color: framectx.U32,
    ) void {
        const col_w = font_size * 0.4;

        if (is_selected) {
            ctx.rectFilled(0, y, self.content_width, line_h, ctx.color(framectx.Col.Header));
        }

        if (checked) {
            const cx = col_w;
            const cy = y + line_h * 0.5;
            ctx.line(.{ .x = cx - half_s, .y = cy }, .{ .x = cx - half_s * 0.3, .y = cy + half_s * 1.3 }, text_color);
            ctx.line(.{ .x = cx - half_s * 0.3, .y = cy + half_s * 1.3 }, .{ .x = cx + half_s * 1.5, .y = cy - half_s * 1.0 }, text_color);
        }

        if (in_watchlist) {
            ctx.text(2 * col_w, y, "W");
        }

        if (kind == .dir) {
            const ax = col_w * 5;
            const ay = y + line_h * 0.5;
            if (expanded) {
                ctx.triangleFilled(
                    .{ .x = ax - half_s, .y = ay - half_s * 0.6 },
                    .{ .x = ax + half_s, .y = ay - half_s * 0.6 },
                    .{ .x = ax, .y = ay + half_s * 1.4 },
                    text_color,
                );
            } else {
                ctx.triangleFilled(
                    .{ .x = ax - half_s * 0.6, .y = ay - half_s },
                    .{ .x = ax + half_s * 1.4, .y = ay },
                    .{ .x = ax - half_s * 0.6, .y = ay + half_s },
                    text_color,
                );
            }
        }

        ctx.text(7 * col_w, y, label);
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