const std = @import("std");
const framectx = @import("../framectx.zig");
const filetree = @import("filetree.zig");
const viewport = @import("../viewport.zig");
const sys = @import("../../sys/root.zig");
const icons = @import("../icons.zig");

pub const TreeEntry = struct {
    name: []const u8,
    wt: *sys.WorkTree,
    tree: filetree.State,
};

pub const State = struct {
    entries: []TreeEntry,
    active_idx: usize,
    viewport_state: viewport.State,
    content_width: f32 = 0,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, worktrees: []const *sys.WorkTree) !State {
        var entries = try alloc.alloc(TreeEntry, worktrees.len);
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        for (worktrees, 0..) |wt, i| {
            const name_str = if (std.Io.Dir.realPath(wt.dir, io, &cwd_buf)) |len|
                std.fs.path.basename(cwd_buf[0..len])
            else |_|
                "Unknown";
            const name = try alloc.dupe(u8, name_str);
            
            entries[i] = .{
                .name = name,
                .wt = wt,
                .tree = filetree.State.init(),
            };
        }
        return .{
            .entries = entries,
            .active_idx = 0,
            .viewport_state = .{},
        };
    }

    pub fn deinit(self: *State, alloc: std.mem.Allocator) void {
        for (self.entries) |*entry| {
            alloc.free(entry.name);
            entry.tree.deinit(alloc);
        }
        alloc.free(self.entries);
    }
    
    pub fn currentSelectedPath(self: *const State) ?[]const u8 {
        if (self.entries.len == 0) return null;
        return self.entries[self.active_idx].tree.currentSelectedPath();
    }
    
    pub fn currentSelectedInfo(self: *const State) ?filetree.SelectionInfo {
        if (self.entries.len == 0) return null;
        return self.entries[self.active_idx].tree.currentSelectedInfo();
    }
    
    pub fn pathIsDir(self: *const State, path: []const u8) bool {
        if (self.entries.len == 0) return false;
        return self.entries[self.active_idx].tree.pathIsDir(path);
    }
    
    pub fn replaceFromFS(self: *State, alloc: std.mem.Allocator, wt: *sys.WorkTree, fs: anytype) !void {
        for (self.entries) |*entry| {
            if (entry.wt == wt) {
                try entry.tree.replaceFromFS(alloc, fs);
                break;
            }
        }
    }
    
    pub fn cursorUp(self: *State) void {
        if (self.entries.len == 0) return;
        const current_tree = &self.entries[self.active_idx].tree;
        
        if (current_tree.cursorUp() == null and self.active_idx > 0) {
            self.active_idx -= 1;
            const prev_tree = &self.entries[self.active_idx].tree;
            if (prev_tree.visible.items.len > 0) {
                prev_tree.setSelectedIndex(prev_tree.visible.items.len - 1);
            }
        }
    }

    pub fn cursorDown(self: *State) void {
        if (self.entries.len == 0) return;
        const current_tree = &self.entries[self.active_idx].tree;
        
        if (current_tree.cursorDown() == null and self.active_idx + 1 < self.entries.len) {
            self.active_idx += 1;
            const next_tree = &self.entries[self.active_idx].tree;
            next_tree.setSelectedIndex(0);
        }
    }

    pub fn cursorLeft(self: *State, alloc: std.mem.Allocator) void {
        if (self.entries.len == 0) return;
        if (self.entries[self.active_idx].tree.cursorLeft()) |_| {
            self.entries[self.active_idx].tree.rebuildVisible(alloc) catch {};
        }
    }

    pub fn cursorRight(self: *State, alloc: std.mem.Allocator) void {
        if (self.entries.len == 0) return;
        if (self.entries[self.active_idx].tree.cursorRight()) |_| {
            self.entries[self.active_idx].tree.rebuildVisible(alloc) catch {};
        }
    }
    
    pub fn cursorToggle(self: *State, alloc: std.mem.Allocator) void {
        if (self.entries.len == 0) return;
        self.entries[self.active_idx].tree.cursorToggle(alloc);
    }
    
    pub fn toggleWatchlist(self: *State, alloc: std.mem.Allocator) void {
        if (self.entries.len == 0) return;
        self.entries[self.active_idx].tree.toggleWatchlist(alloc);
    }
    
    pub fn draw(self: *State, ctx: framectx.FrameCtx) f32 {
        var total_h: f32 = 0;
        var max_w: f32 = 0;
        
        const line_h = ctx.lineHeight();
        
        // Calculate total height needed
        for (self.entries) |*entry| {
            total_h += line_h; 
            total_h += @as(f32, @floatFromInt(entry.tree.visible.items.len)) * line_h; 
        }
        
        var vp = self.viewport_state.begin(ctx, .{ .x = 0, .y = 0, .w = ctx.size().x, .h = ctx.size().y }, total_h);
        vp.tick();
        
        _ = vp.consumeWheel(line_h * 3.0);
        
        vp.beginClip();
        const content_ctx = vp.contentCtx();
        
        var current_y = -vp.offsetY();
        
        const font_size = ctx.fontSize();
        const icon_gap = @max(6.0, font_size * 0.32);
        const left_pad = @max(4.0, font_size * 0.2);

        const worktree_x = left_pad;
        
        for (self.entries, 0..) |*entry, i| {
            const is_active_wt = (self.active_idx == i);
            const is_root_selected = is_active_wt and (entry.tree.active == entry.tree.root);
            
            if (is_root_selected) {
                content_ctx.rectFilled(0, current_y, ctx.size().x, line_h, ctx.color(framectx.Col.Header));
            }

            const root_expanded = if (entry.tree.root) |r| r.expanded else false;
            content_ctx.text(worktree_x, current_y, entry.name);
            
            const name_w = ctx.textSize(entry.name).x;
            content_ctx.text(worktree_x + name_w + icon_gap, current_y, if (root_expanded) icons.expanded else icons.collapsed);
            
            current_y += line_h;
            
            const tree_ctx = content_ctx.transform(.{ .x = 0, .y = current_y });
            
            // Adjust active state across multiple sub-filetrees
            if (self.active_idx != i) {
                const prev_active = entry.tree.active;
                entry.tree.active = null; 
                const w = entry.tree.draw(tree_ctx);
                if (w > max_w) max_w = w;
                entry.tree.active = prev_active; // restore after drawing
            } else {
                const w = entry.tree.draw(tree_ctx);
                if (w > max_w) max_w = w;
            }
            
            current_y += @as(f32, @floatFromInt(entry.tree.visible.items.len)) * line_h;
        }
        
        vp.endClip();
        self.content_width = max_w;
        return max_w;
    }
};
