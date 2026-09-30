const std = @import("std");
const ordered = @import("ordered");
const framectx = @import("../framectx.zig");
const icons = @import("../icons.zig");
const wantfs = @import("wantfs");

const Children = std.ArrayListUnmanaged(*Node);
const NodeList = std.ArrayListUnmanaged(*Node);

pub const EntryKind = enum { file, dir };
pub const SelectionInfo = struct {
    mode: u32,
    is_dir: bool,
};

fn pathCompare(a: wantfs.Path, b: wantfs.Path) std.math.Order {
    return std.mem.order(u8, a, b);
}

const PathTree = ordered.RedBlackTreeSet(wantfs.Path, pathCompare);

pub const PathSet = struct {
    tree: ?PathTree = null,

    pub fn deinit(self: *PathSet, allocator: std.mem.Allocator) void {
        if (self.tree) |*t| {
            var it = t.iterator() catch {
                t.deinit();
                self.tree = null;
                return;
            };
            defer it.deinit();
            while ((it.next() catch null)) |path| {
                allocator.free(path);
            }
            t.deinit();
            self.tree = null;
        }
    }

    pub fn contains(self: *const PathSet, path: wantfs.Path) bool {
        if (self.tree) |*t| {
            return t.contains(path);
        }
        return false;
    }

    pub fn toggle(self: *PathSet, allocator: std.mem.Allocator, path: wantfs.Path) void {
        if (self.tree) |*t| {
            if (t.remove(path)) |removed| {
                allocator.free(removed);
                return;
            }
        }

        const duped = allocator.dupe(u8, path) catch return;
        errdefer allocator.free(duped);

        if (self.tree == null) {
            self.tree = PathTree.init(allocator);
        }
        self.tree.?.put(duped) catch {};
    }
};

pub const Node = struct {
    name: []const u8,
    rel_path: []const u8,
    kind: EntryKind,
    mode: u32,
    expanded: bool,
    children: Children,
    parent: ?*Node,
};

pub const State = struct {
    root: ?*Node,
    active: ?*Node,
    visible: NodeList,
    content_width: f32,
    watchlist: PathSet,
    selected: PathSet,

    pub fn init() State {
        return .{
            .root = null,
            .active = null,
            .visible = .empty,
            .content_width = 0,
            .watchlist = .{},
            .selected = .{},
        };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.watchlist.deinit(allocator);
        self.selected.deinit(allocator);
        self.visible.deinit(allocator);
        if (self.root) |root| freeNode(allocator, root);
        self.* = undefined;
    }

    pub fn replaceFromFS(self: *State, allocator: std.mem.Allocator, fs: wantfs.MemFS) !void {
        const prev_selected = if (self.currentSelectedPath()) |p|
            allocator.dupe(u8, p) catch null
        else
            null;
        defer if (prev_selected) |p| allocator.free(p);
        var expanded = std.StringHashMapUnmanaged(void){};
        defer {
            var it = expanded.keyIterator();
            while (it.next()) |key| allocator.free(key.*);
            expanded.deinit(allocator);
        }
        try self.collectExpandedPaths(allocator, &expanded);

        const root = try createRootNode(allocator);
        errdefer freeNode(allocator, root);

        for (fs.entries) |entry| {
            if (entry.key.end_at != 0) continue;
            switch (entry.value) {
                .info => |info| {
                    const kind: EntryKind = if ((info.mode & 0o040000) != 0) .dir else .file;
                    try insertEntry(root, allocator, entry.key.path, kind, info.mode, &expanded);
                },
                .extent => {},
            }
        }

        for (fs.entries) |entry| {
            if (entry.key.end_at == 0) continue;
            try insertEntry(root, allocator, entry.key.path, .file, 0o100644, &expanded);
        }

        sortChildren(root);

        if (self.root) |old_root| freeNode(allocator, old_root);
        self.root = root;

        if (prev_selected) |p| {
            self.active = findNodeByPath(root, p) orelse root;
        } else {
            self.active = root;
        }

        try self.rebuildVisible(allocator);
    }

    pub fn rebuildVisible(self: *State, allocator: std.mem.Allocator) !void {
        self.visible.clearRetainingCapacity();
        if (self.root) |root| {
            if (root.expanded) {
                for (root.children.items) |child| {
                    try self.buildVisibleRecurse(allocator, child);
                }
            }
        }
    }

    fn buildVisibleRecurse(self: *State, allocator: std.mem.Allocator, node: *Node) !void {
        try self.visible.append(allocator, node);
        if (node.kind == .dir and node.expanded) {
            for (node.children.items) |child| {
                try self.buildVisibleRecurse(allocator, child);
            }
        }
    }

    fn selectedIndex(self: *const State) ?usize {
        const sel = self.active orelse return null;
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
        if (depth > 0) {
            return depth - 1;
        }
        return depth;
    }

    pub fn cursorUp(self: *State) ?[]const u8 {
        if (self.active == null) {
            self.active = self.root;
            return self.currentSelectedPath();
        }
        if (self.active == self.root) {
            return null;
        }
        if (self.selectedIndex()) |idx| {
            if (idx > 0) {
                self.active = self.visible.items[idx - 1];
                return self.currentSelectedPath();
            } else {
                self.active = self.root;
                return self.currentSelectedPath();
            }
        }
        return null;
    }

    pub fn cursorDown(self: *State) ?[]const u8 {
        if (self.active == null) {
            self.active = self.root;
            return self.currentSelectedPath();
        }
        if (self.active == self.root) {
            if (self.root) |root| {
                if (root.expanded and self.visible.items.len > 0) {
                    self.active = self.visible.items[0];
                    return self.currentSelectedPath();
                }
            }
            return null;
        }
        if (self.selectedIndex()) |idx| {
            if (idx + 1 < self.visible.items.len) {
                self.active = self.visible.items[idx + 1];
                return self.currentSelectedPath();
            }
        }
        return null;
    }

    pub fn cursorLeft(self: *State) ?[]const u8 {
        const sel = self.active orelse return null;
        if (sel.kind == .dir and sel.expanded) {
            sel.expanded = false;
            return self.currentSelectedPath();
        }
        if (sel.parent) |p| {
            self.active = p;
            return self.currentSelectedPath();
        }
        return null;
    }

    pub fn cursorRight(self: *State) ?[]const u8 {
        const sel = self.active orelse return null;
        if (sel.kind == .dir and !sel.expanded) {
            sel.expanded = true;
            return self.currentSelectedPath();
        }
        if (sel.kind == .dir and sel.children.items.len > 0) {
            self.active = sel.children.items[0];
            return self.currentSelectedPath();
        }
        return null;
    }

    pub fn cursorToggle(self: *State, allocator: std.mem.Allocator) void {
        const rel = self.currentSelectedPath() orelse return;
        self.selected.toggle(allocator, rel);
    }

    pub fn toggleWatchlist(self: *State, allocator: std.mem.Allocator) void {
        const rel = self.currentSelectedPath() orelse return;
        self.watchlist.toggle(allocator, rel);
    }

    pub fn setSelectedIndex(self: *State, idx: usize) void {
        if (idx < self.visible.items.len) {
            self.active = self.visible.items[idx];
        }
    }

    pub fn clickRow(self: *State, ctx: framectx.FrameCtx, idx: usize, mouse_x: f32) bool {
        if (idx >= self.visible.items.len) return false;
        const node = self.visible.items[idx];
        if (node.kind != .dir) return false;

        const font_size = ctx.fontSize();
        const icon_gap = @max(6.0, font_size * 0.32);
        const left_pad = @max(4.0, font_size * 0.2);
        const depth_indent = @max(10.0, font_size * 0.8);
        const sel_w = ctx.textSize(icons.selection).x;
        const wl_w = ctx.textSize("W").x;
        const arrow_w = @max(
            ctx.textSize(icons.expanded).x,
            ctx.textSize(icons.collapsed).x,
        );

        const wl_x = left_pad + sel_w + icon_gap;
        const tree_x = wl_x + wl_w + icon_gap;
        const indent_w = @as(f32, @floatFromInt(nodeDepth(node))) * depth_indent;
        const arrow_x = tree_x + indent_w;
        const arrow_hit_w = arrow_w + icon_gap * 0.5;

        if (mouse_x >= arrow_x and mouse_x < arrow_x + arrow_hit_w) {
            node.expanded = !node.expanded;
            return true;
        }
        return false;
    }

    pub fn currentSelectedPath(self: *const State) ?[]const u8 {
        const node = self.active orelse return null;
        return node.rel_path;
    }

    pub fn currentSelectedInfo(self: *const State) ?SelectionInfo {
        const node = self.active orelse return null;
        return .{
            .mode = node.mode,
            .is_dir = node.kind == .dir,
        };
    }

    pub fn pathIsDir(self: *const State, rel_path: []const u8) bool {
        const root = self.root orelse return false;
        const node = findNodeByPath(root, rel_path) orelse return false;
        return node.kind == .dir;
    }

    pub fn draw(self: *const State, ctx: framectx.FrameCtx) f32 {
        const font_size = ctx.fontSize();
        const line_h = ctx.lineHeight();

        const icon_gap = @max(6.0, font_size * 0.32);
        const left_pad = @max(4.0, font_size * 0.2);
        const depth_indent = @max(10.0, font_size * 0.8);

        const sel_w = ctx.textSize(icons.selection).x;
        const wl_w = ctx.textSize("W").x;
        const arrow_w = @max(
            ctx.textSize(icons.expanded).x,
            ctx.textSize(icons.collapsed).x,
        );

        const wl_x = left_pad + sel_w + icon_gap;
        const tree_x = wl_x + wl_w + icon_gap;

        var max_w: f32 = 0;
        var label_buf: [2048]u8 = undefined;
        for (self.visible.items, 0..) |node, i| {
            const is_selected = if (self.active) |s| s == node else false;
            const depth = nodeDepth(node);
            const y = @as(f32, @floatFromInt(i)) * line_h;
            const indent_w = @as(f32, @floatFromInt(depth)) * depth_indent;

            const checked = node.rel_path.len > 0 and self.selected.contains(node.rel_path);
            const in_wl = node.rel_path.len > 0 and self.watchlist.contains(node.rel_path);

            const label = buildLabel(node, &label_buf);

            const label_size = ctx.textSize(label);
            const label_x = tree_x + indent_w + arrow_w + icon_gap;
            const entry_w = label_x + label_size.x;
            if (entry_w > max_w) max_w = entry_w;

            self.drawEntry(
                ctx,
                label,
                node.kind,
                node.expanded,
                y,
                is_selected,
                checked,
                in_wl,
                depth,
                line_h,
                left_pad,
                depth_indent,
                icon_gap,
                wl_x,
                tree_x,
                arrow_w,
            );
        }
        return max_w;
    }

    fn collectExpandedPaths(self: *const State, allocator: std.mem.Allocator, out: *std.StringHashMapUnmanaged(void)) !void {
        if (self.root) |root| {
            try collectExpandedPathsNode(root, allocator, out);
        }
    }

    fn buildLabel(node: *const Node, buf: []u8) []u8 {
        var pos: usize = 0;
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
        _: *const State,
        ctx: framectx.FrameCtx,
        label: []const u8,
        kind: EntryKind,
        expanded: bool,
        y: f32,
        is_selected: bool,
        checked: bool,
        in_watchlist: bool,
        depth: usize,
        line_h: f32,
        left_pad: f32,
        depth_indent: f32,
        icon_gap: f32,
        wl_x: f32,
        tree_x: f32,
        arrow_w: f32,
    ) void {
        const indent_w = @as(f32, @floatFromInt(depth)) * depth_indent;
        const arrow_x = tree_x + indent_w;
        const label_x = arrow_x + arrow_w + icon_gap;

        if (is_selected) {
            ctx.rectFilled(0, y, ctx.size().x, line_h, ctx.color(framectx.Col.Header));
        }

        if (checked) {
            ctx.text(left_pad, y, icons.selection);
        }

        if (in_watchlist) {
            ctx.text(wl_x, y, "W");
        }

        if (kind == .dir) {
            ctx.text(arrow_x, y, if (expanded) icons.expanded else icons.collapsed);
        }

        ctx.text(label_x, y, label);
    }
};

pub fn selectedPath(self: *const State, allocator: std.mem.Allocator) ![]const u8 {
    const rel = self.currentSelectedPath() orelse return error.NoSelection;
    return allocator.dupe(u8, rel);
}

fn createRootNode(allocator: std.mem.Allocator) !*Node {
    const root = try allocator.create(Node);
    root.* = .{
        .name = try allocator.dupe(u8, "."),
        .rel_path = try allocator.dupe(u8, ""),
        .kind = .dir,
        .mode = 0o040000,
        .expanded = true,
        .children = .empty,
        .parent = null,
    };
    return root;
}

fn collectExpandedPathsNode(node: *const Node, allocator: std.mem.Allocator, out: *std.StringHashMapUnmanaged(void)) !void {
    if (node.kind == .dir and node.expanded and node.rel_path.len > 0) {
        const duped = try allocator.dupe(u8, node.rel_path);
        errdefer allocator.free(duped);
        try out.put(allocator, duped, {});
    }
    for (node.children.items) |child| {
        try collectExpandedPathsNode(child, allocator, out);
    }
}

fn findNodeByPath(root: *Node, rel_path: []const u8) ?*Node {
    if (std.mem.eql(u8, root.rel_path, rel_path)) return root;
    for (root.children.items) |child| {
        if (findNodeByPath(child, rel_path)) |found| return found;
    }
    return null;
}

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

fn insertEntry(root: *Node, allocator: std.mem.Allocator, rel_path: []const u8, kind: EntryKind, mode: u32, expanded: *const std.StringHashMapUnmanaged(void)) !void {
    // Directories are stored with a trailing slash (see wantfs.comparePaths);
    // the slash is a marker, not a component, so drop it before splitting.
    const path = std.mem.trimEnd(u8, rel_path, "/");
    if (path.len == 0) return;

    var parts = std.mem.splitScalar(u8, path, '/');
    var current = root;

    var part_count: usize = 0;
    var counter = std.mem.splitScalar(u8, path, '/');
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
            if (!is_last and child.kind != .dir) child.kind = .dir;
            if (is_last) {
                child.kind = kind;
                child.mode = mode;
            }
            current = child;
            continue;
        }

        const name = try allocator.dupe(u8, part);
        errdefer allocator.free(name);

        const child_rel = if (current.rel_path.len == 0)
            try allocator.dupe(u8, part)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ current.rel_path, part });
        errdefer allocator.free(child_rel);

        const child = try allocator.create(Node);
        child.* = .{
            .name = name,
            .rel_path = child_rel,
            .kind = node_kind,
            .mode = if (is_last) mode else 0o040000,
            .expanded = expanded.contains(child_rel),
            .children = .empty,
            .parent = current,
        };
        try current.children.append(allocator, child);
        current = child;
    }
}

fn freeNode(allocator: std.mem.Allocator, node: *Node) void {
    for (node.children.items) |child| {
        freeNode(allocator, child);
    }
    node.children.deinit(allocator);
    allocator.free(node.name);
    allocator.free(node.rel_path);
    allocator.destroy(node);
}
