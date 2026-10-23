const std = @import("std");
const ordered = @import("ordered");
const framectx = @import("../framectx.zig");
const viewport = @import("../viewport.zig");
const icons = @import("../icons.zig");
const sys = @import("sys");
const myc = @import("mycelium");

const JobState = @TypeOf(@as(sys.JobInfo, undefined).state);
const anyvalue_field_lines: usize = 4;
const btree_branching_factor = 8;

pub const IOKind = enum { input, output, children, telemetry };

const NodeKey = struct {
    root_id: sys.FQJobID,
    ptr: usize,
};

const IOKey = struct {
    node: NodeKey,
    kind: IOKind,
};

// JobLog holds the UI-side state for a job's telemetry (log) view. The sys
// LogReader is stateless (positional), so the owning offset and accumulated
// tail live here. Log data is read on a background fiber so that the UI can
// show a spinner instead of blocking on the read. All access is serialized
// against the render thread via the shared state_lock (the render holds it for
// the whole frame; the fiber acquires it around its buffer mutations).
const JobLog = struct {
    reader: ?*sys.LogReader = null,
    buffer: std.ArrayListUnmanaged(u8) = .empty,
    offset: u64 = 0,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    eof: bool = false,
    future: ?std.Io.Future(void) = null,
    active_name: ?[]u8 = null,
    follow: bool = true,
    viewport: viewport.State = .{},
};

const TelemReadCtx = struct {
    job: *sys.Job,
    log: *JobLog,
    io: std.Io,
    state_lock: *std.Io.Mutex,
};

fn telemFreeName(alloc: std.mem.Allocator, log: *JobLog) void {
    if (log.active_name) |n| {
        alloc.free(n);
        log.active_name = null;
    }
}

fn sectionDefaultExpanded(kind: IOKind) bool {
    _ = kind;
    return false;
}

pub const JobTree = struct {
    root_id: sys.FQJobID,
    root_job: *sys.Job,

    fn height(self: JobTree, forrest: *const JobForrest, ctx: framectx.FrameCtx) f32 {
        const line_h = ctx.lineHeight();
        const header_h: f32 = line_h + 10;
        var total = header_h + nodeHeight(forrest, self.root_id, self.root_job, ctx, true, false) + 16;

        const output_header_h = line_h;
        total += output_header_h;
        const out_key: IOKey = .{ .node = .{ .root_id = self.root_id, .ptr = @intFromPtr(self.root_job) }, .kind = .output };
        const root_info = self.root_job.info();
        const has_output = rootDoneValue(root_info) != null;
        total += @as(f32, @floatFromInt(ioLineCount(forrest, out_key, has_output, false) - 1)) * line_h;

        const children_key: IOKey = .{ .node = .{ .root_id = self.root_id, .ptr = @intFromPtr(self.root_job) }, .kind = .children };
        total += line_h;
        if (forrest.ioExpanded(children_key, sectionDefaultExpanded(.children))) {
            total += childrenViewportHeight(ctx);
        }
        return total;
    }

    pub fn draw(self: JobTree, forrest: *JobForrest, ctx: framectx.FrameCtx, io: std.Io, is_selected: bool) void {
        const size = ctx.size();
        const card_x: f32 = 8;
        const card_y: f32 = 0;
        const card_w = @max(size.x - 16, 120);
        const line_h = ctx.lineHeight();
        const header_h: f32 = line_h + 10;
        const card_h = self.height(forrest, ctx);

        const card_bg: framectx.U32 = 0xFF343434;
        const header_bg: framectx.U32 = 0xFF454545;
        const selection_col: framectx.U32 = framectx.selectionFlicker(forrest.selection_color, ctx.time, std.math.pi * 2.0, 0.5);
        const selection_left_w: f32 = 6;

        const root_info = self.root_job.info();
        if (isRunning(root_info.state)) {
            const stripe_w: f32 = card_w;
            const travel = card_w + stripe_w;
            const phase = @as(f32, @floatCast(@mod(ctx.time * 560.0, travel)));
            const stripe_x0 = card_x - stripe_w + phase;
            const stripe_x1 = stripe_x0 + stripe_w;
            const peak_x = stripe_x0 + stripe_w * 0.86;
            const col_zero: framectx.U32 = 0x00005A00;
            const col_hi: framectx.U32 = 0xE8F4FFF4;
            drawClippedGradientSegment(ctx, card_x, card_x + card_w, card_y, header_h, stripe_x0, peak_x, col_zero, col_hi);
            drawClippedGradientSegment(ctx, card_x, card_x + card_w, card_y, header_h, peak_x, stripe_x1, col_hi, col_zero);
        }

        ctx.rectFilled(card_x, card_y, card_w, card_h, card_bg);
        ctx.rectFilled(card_x, card_y, card_w, header_h, header_bg);
        if (is_selected) {
            ctx.rectFilled(card_x, card_y, selection_left_w, card_h, selection_col);
            ctx.rectFilled(card_x + selection_left_w, card_y, card_w - selection_left_w, 1, selection_col);
            ctx.rectFilled(card_x + card_w - 1, card_y, 1, card_h, selection_col);
            ctx.rectFilled(card_x + selection_left_w, card_y + card_h - 1, card_w - selection_left_w, 1, selection_col);
        }

        const id_ctx = ctx.transform(.{ .x = card_x + 10, .y = card_y + 6 });
        drawFQJobID(id_ctx, io, self.root_id);

        const content_x: f32 = card_x + 10;
        const content_w: f32 = @max(1, card_w - 20);
        const body_h: f32 = @max(1, card_h - header_h - 12);

        const body_ctx = ctx.transformSized(
            .{ .x = content_x, .y = card_y + header_h + 4 },
            .{ .x = content_w, .y = body_h },
        );
        var y: f32 = 0;
        drawNodeRows(forrest, io, self.root_id, self.root_job, body_ctx, &y, 0, null, false);

        const out_key: IOKey = .{ .node = .{ .root_id = self.root_id, .ptr = @intFromPtr(self.root_job) }, .kind = .output };
        const layout = nodeLayout(body_ctx);
        const io_x = layout.disclosure_w + layout.icon_gap + layout.io_extra_indent;

        const tail_ctx = ctx.transformSized(
            .{ .x = content_x, .y = card_y + header_h + 8 + y },
            .{ .x = content_w, .y = @max(1, card_h - (header_h + 8 + y)) },
        );
        var tail_y: f32 = 0;
        drawJobIO(
            forrest,
            tail_ctx,
            io_x,
            &tail_y,
            @max(1, tail_ctx.size().x - io_x - 8),
            "output",
            out_key,
            rootDoneValue(root_info),
            false,
        );

        drawJobChildren(
            forrest,
            io,
            self.root_id,
            self.root_job,
            tail_ctx,
            &tail_y,
            io_x,
            @max(1, tail_ctx.size().x - io_x - 8),
            0,
            true,
        );
    }
};

fn compareFQJobIDs(a: sys.FQJobID, b: sys.FQJobID) std.math.Order {
    const created_order = std.math.order(a.created_at, b.created_at);
    if (created_order != .eq) return created_order.invert();
    return std.math.order(a.random, b.random).invert();
}

const RootTreeMap = ordered.BTreeMap(sys.FQJobID, JobTree, compareFQJobIDs, btree_branching_factor);

pub const JobForrest = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    state_lock: *std.Io.Mutex,
    selection_color: framectx.U32,
    roots: RootTreeMap,
    cursor: ?sys.FQJobID = null,
    expanded: std.AutoHashMapUnmanaged(NodeKey, void) = .{},
    io_state: std.AutoHashMapUnmanaged(IOKey, bool) = .{},
    viewport_state: viewport.State = .{},
    children_viewports: std.AutoHashMapUnmanaged(NodeKey, viewport.State) = .{},
    log_states: std.AutoHashMapUnmanaged(NodeKey, *JobLog) = .{},
    prev_max_created_at: ?u64 = null,

    pub const Action = enum {
        cursor_up,
        cursor_down,
        cursor_left,
        cursor_right,
        cursor_toggle,
    };

    pub fn init(alloc: std.mem.Allocator, io: std.Io, state_lock: *std.Io.Mutex, selection_color: framectx.U32) JobForrest {
        return .{
            .alloc = alloc,
            .io = io,
            .state_lock = state_lock,
            .selection_color = selection_color,
            .roots = RootTreeMap.init(alloc),
            .cursor = null,
            .expanded = .{},
            .io_state = .{},
            .viewport_state = .{},
            .children_viewports = .{},
            .log_states = .{},
        };
    }

    pub fn deinit(self: *JobForrest, alloc: std.mem.Allocator) void {
        _ = alloc;
        self.telemStopAll();
        self.roots.deinit();
        self.expanded.deinit(self.alloc);
        self.io_state.deinit(self.alloc);
        self.children_viewports.deinit(self.alloc);
        var lit = self.log_states.iterator();
        while (lit.next()) |entry| {
            telemFreeName(self.alloc, entry.value_ptr.*);
            entry.value_ptr.*.buffer.deinit(self.alloc);
            self.alloc.destroy(entry.value_ptr.*);
        }
        self.log_states.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn refreshFromSystem(self: *JobForrest, alloc: std.mem.Allocator, system: *sys.System) void {
        _ = alloc;
        const ids = system.listRootJobs(self.alloc) catch return;
        defer self.alloc.free(ids);

        var next = RootTreeMap.init(self.alloc);
        defer next.deinit();

        for (ids) |id| {
            const root_job = system.getRootJob(id) catch continue;
            next.put(id, .{ .root_id = id, .root_job = root_job }) catch return;
        }

        // Prune telemetry state for roots that no longer exist, joining any
        // in-flight read fibers before the underlying jobs go away.
        var dead = std.ArrayList(NodeKey).empty;
        defer dead.deinit(self.alloc);
        var lit = self.log_states.iterator();
        while (lit.next()) |entry| {
            if (next.get(entry.key_ptr.root_id) == null) {
                dead.append(self.alloc, entry.key_ptr.*) catch return;
            }
        }
        for (dead.items) |nk| {
            const log = self.log_states.get(nk) orelse continue;
            telemJoin(self, log);
            telemFreeName(self.alloc, log);
            log.buffer.deinit(self.alloc);
            self.alloc.destroy(log);
            _ = self.log_states.remove(nk);
        }

        self.roots.deinit();
        self.roots = next;
        next = RootTreeMap.init(self.alloc);

        if (ids.len == 0) {
            self.cursor = null;
        } else if (self.cursor == null or self.roots.get(self.cursor.?) == null) {
            var it = self.roots.iterator() catch return;
            defer it.deinit();
            if ((it.next() catch null)) |first| {
                self.cursor = first.key;
            } else {
                self.cursor = null;
            }
        }
    }

    pub fn apply(self: *JobForrest, alloc: std.mem.Allocator, action: Action) void {
        _ = alloc;
        const ids = self.orderedRootIDs() catch return;
        defer self.alloc.free(ids);

        if (ids.len == 0) {
            self.cursor = null;
            return;
        }
        if (self.cursor == null) self.cursor = ids[0];

        var idx: usize = 0;
        while (idx < ids.len and !rootJobIDEql(ids[idx], self.cursor.?)) : (idx += 1) {}
        if (idx >= ids.len) idx = 0;

        switch (action) {
            .cursor_up => {
                if (idx > 0) self.cursor = ids[idx - 1];
            },
            .cursor_down => {
                if (idx + 1 < ids.len) self.cursor = ids[idx + 1];
            },
            .cursor_left => {
                const tree_ptr = self.roots.get(ids[idx]) orelse return;
                _ = self.expanded.remove(.{ .root_id = ids[idx], .ptr = @intFromPtr(tree_ptr.root_job) });
            },
            .cursor_right => {
                const tree_ptr = self.roots.get(ids[idx]) orelse return;
                self.expanded.put(self.alloc, .{ .root_id = ids[idx], .ptr = @intFromPtr(tree_ptr.root_job) }, {}) catch return;
            },
            .cursor_toggle => {
                const tree_ptr = self.roots.get(ids[idx]) orelse return;
                const key: NodeKey = .{ .root_id = ids[idx], .ptr = @intFromPtr(tree_ptr.root_job) };
                if (self.expanded.contains(key)) {
                    _ = self.expanded.remove(key);
                } else {
                    self.expanded.put(self.alloc, key, {}) catch return;
                }
            },
        }
    }

    pub fn draw(self: *JobForrest, ctx: framectx.FrameCtx, io: std.Io, focused: bool) void {
        const pad_y: f32 = 8;
        const spacing: f32 = 10;

        var content_h: f32 = 0;
        var selected_content_y: ?f32 = null;
        var selected_card_h: f32 = 0;
        var current_max_created_at: u64 = 0;
        var new_top_delta: f32 = 0;
        const prev_max = self.prev_max_created_at;
        var it_h = self.roots.iterator() catch return;
        defer it_h.deinit();
        while ((it_h.next() catch null)) |entry| {
            const h = entry.value.height(self, ctx);
            if (prev_max == null or entry.key.created_at > prev_max.?) {
                new_top_delta += h + spacing;
            }
            if (entry.key.created_at > current_max_created_at) current_max_created_at = entry.key.created_at;
            if (self.cursor) |cur| if (rootJobIDEql(cur, entry.key)) {
                selected_content_y = content_h;
                selected_card_h = h;
            };
            content_h += h + spacing;
        }
        if (content_h > 0) content_h -= spacing;
        if (self.roots.len > 0) self.prev_max_created_at = current_max_created_at;

        const vp_region = framectx.Region{
            .x = 0,
            .y = 0,
            .w = @max(1, ctx.size().x),
            .h = @max(1, ctx.size().y),
        };
        var session = self.viewport_state.begin(ctx, vp_region, content_h);
        _ = session.consumeWheel(ctx.lineHeight() * 3);
        session.tick();

        if (new_top_delta > 0 and self.viewport_state.offset_y > 0) {
            self.viewport_state.offset_y = std.math.clamp(
                self.viewport_state.offset_y + new_top_delta,
                0,
                session.max_scroll,
            );
        }

        if (selected_content_y) |scy| {
            if (selected_card_h <= vp_region.h) {
                const margin: f32 = 6;
                const current_screen_top = pad_y - self.viewport_state.offset_y + scy;
                const current_screen_bot = current_screen_top + selected_card_h;
                var desired_screen_top = current_screen_top;
                const top_off = current_screen_top < 0;
                const bot_off = current_screen_bot > vp_region.h;
                if (top_off and bot_off) {
                    const top_fix = margin - current_screen_top;
                    const bot_fix = (vp_region.h - margin - selected_card_h) - current_screen_top;
                    desired_screen_top = if (@abs(top_fix) <= @abs(bot_fix)) margin else vp_region.h - margin - selected_card_h;
                } else if (top_off) {
                    desired_screen_top = margin;
                } else if (bot_off) {
                    desired_screen_top = vp_region.h - margin - selected_card_h;
                }
                if (desired_screen_top != current_screen_top) {
                    var new_off = pad_y + scy - desired_screen_top;
                    new_off = std.math.clamp(new_off, 0, session.max_scroll);
                    if (new_off != self.viewport_state.offset_y) {
                        self.viewport_state.offset_y = new_off;
                        self.viewport_state.velocity_y = 0;
                    }
                }
            }
        }

        session.beginClip();
        defer session.endClip();
        const list_ctx = session.contentCtx();

        const min_y: f32 = 0;
        const max_y = vp_region.h;
        var y: f32 = pad_y - session.offsetY();

        var it = self.roots.iterator() catch return;
        defer it.deinit();
        while ((it.next() catch null)) |entry| {
            const tree = entry.value;
            const card_h = tree.height(self, ctx);

            if (y + card_h < min_y) {
                y += card_h + spacing;
                continue;
            }
            if (y > max_y) break;

            const card_ctx = list_ctx.transform(.{ .x = 0, .y = y });
            const is_selected = if (self.cursor) |cur| rootJobIDEql(cur, entry.key) else false;
            tree.draw(self, card_ctx, io, is_selected and focused);
            y += card_h + spacing;
        }
    }

    pub fn toggleSectionSelected(self: *JobForrest, kind: IOKind) void {
        const root_id = self.cursor orelse return;
        const tree = self.roots.get(root_id) orelse return;
        const key: IOKey = .{ .node = .{ .root_id = root_id, .ptr = @intFromPtr(tree.root_job) }, .kind = kind };
        self.toggleIO(key, sectionDefaultExpanded(kind));
    }

    pub fn toggleSectionAll(self: *JobForrest, kind: IOKind) void {
        var entries = std.ArrayList(struct { key: IOKey, expanded: bool }).empty;
        defer entries.deinit(self.alloc);

        var all_expanded = true;
        var it = self.roots.iterator() catch return;
        defer it.deinit();
        while ((it.next() catch null)) |entry| {
            const key: IOKey = .{
                .node = .{ .root_id = entry.key, .ptr = @intFromPtr(entry.value.root_job) },
                .kind = kind,
            };
            const expanded = self.ioExpanded(key, sectionDefaultExpanded(kind));
            if (!expanded) all_expanded = false;
            entries.append(self.alloc, .{ .key = key, .expanded = expanded }) catch return;
        }

        const target = !all_expanded;
        for (entries.items) |item| {
            self.io_state.put(self.alloc, item.key, target) catch {};
        }
    }

    fn ioExpanded(self: *const JobForrest, key: IOKey, default_expanded: bool) bool {
        return self.io_state.get(key) orelse default_expanded;
    }

    fn toggleIO(self: *JobForrest, key: IOKey, default_expanded: bool) void {
        const next = !self.ioExpanded(key, default_expanded);
        self.io_state.put(self.alloc, key, next) catch {};
    }

    fn childrenViewportState(self: *JobForrest, key: NodeKey) *viewport.State {
        if (self.children_viewports.getPtr(key)) |v| return v;
        self.children_viewports.put(self.alloc, key, .{}) catch {};
        return self.children_viewports.getPtr(key).?;
    }

    fn logState(self: *JobForrest, key: NodeKey) *JobLog {
        if (self.log_states.getPtr(key)) |v| return v.*;
        const l = self.alloc.create(JobLog) catch @panic("OOM");
        l.* = .{};
        self.log_states.put(self.alloc, key, l) catch @panic("OOM");
        return self.log_states.getPtr(key).?.*;
    }

    // telemStopAll joins and tears down all telemetry read fibers.
    fn telemStopAll(self: *JobForrest) void {
        var it = self.log_states.iterator();
        while (it.next()) |entry| {
            telemJoin(self, entry.value_ptr.*);
        }
    }

    pub fn telemStop(self: *JobForrest) void {
        self.telemStopAll();
    }

    fn orderedRootIDs(self: *const JobForrest) ![]sys.FQJobID {
        var out = std.ArrayList(sys.FQJobID).empty;
        defer out.deinit(self.alloc);

        var it = try self.roots.iterator();
        defer it.deinit();
        while (try it.next()) |entry| {
            try out.append(self.alloc, entry.key);
        }
        return out.toOwnedSlice(self.alloc);
    }
};

fn nodeExpanded(forrest: *const JobForrest, root_id: sys.FQJobID, job: *const sys.Job, is_root: bool) bool {
    const key: NodeKey = .{ .root_id = root_id, .ptr = @intFromPtr(job) };
    if (forrest.expanded.contains(key)) return true;
    return is_root;
}

fn nodeHeight(forrest: *const JobForrest, root_id: sys.FQJobID, job: *const sys.Job, ctx: framectx.FrameCtx, is_root: bool, show_children_section: bool) f32 {
    _ = is_root;
    const line_h = ctx.lineHeight();
    const in_key: IOKey = .{ .node = .{ .root_id = root_id, .ptr = @intFromPtr(job) }, .kind = .input };

    var total = line_h;
    total += @as(f32, @floatFromInt(ioLineCount(forrest, in_key, true, sectionDefaultExpanded(.input)))) * line_h;
    if (show_children_section) {
        const children_key: IOKey = .{ .node = .{ .root_id = root_id, .ptr = @intFromPtr(job) }, .kind = .children };
        total += line_h;
        if (forrest.ioExpanded(children_key, sectionDefaultExpanded(.children))) {
            total += childrenViewportHeight(ctx);
        }
    }
    const telem_key: IOKey = .{ .node = .{ .root_id = root_id, .ptr = @intFromPtr(job) }, .kind = .telemetry };
    total += line_h;
    if (forrest.ioExpanded(telem_key, sectionDefaultExpanded(.telemetry))) {
        total += line_h; // tab bar
        total += childrenViewportHeight(ctx);
    }
    return total;
}

fn drawNodeRows(forrest: *JobForrest, io: std.Io, root_id: sys.FQJobID, job: *const sys.Job, ctx: framectx.FrameCtx, y: *f32, depth: usize, job_id: ?sys.Ctx.JobHandle, show_children_section: bool) void {
    const size = ctx.size();
    if (size.x <= 0 or size.y <= 0 or y.* >= size.y) return;

    const line_h = ctx.lineHeight();
    const layout = nodeLayout(ctx);
    const indent = @as(f32, @floatFromInt(depth)) * layout.indent_step;
    const op_x = indent + layout.disclosure_w + layout.icon_gap;
    const has_children = if (job.children) |ch| ch.jobs.items.len > 0 else false;
    const expanded = nodeExpanded(forrest, root_id, job, depth == 0);

    const info = @constCast(job).info();

    if (has_children) {
        drawDisclosureArrow(ctx, indent, y.*, expanded, ctx.color(framectx.Col.Text), ctx.fontSize() * 0.2);
    }

    var op_buf: [320]u8 = undefined;
    const op_line = if (job_id) |jid|
        (std.fmt.bufPrint(&op_buf, "job={d} {s}  op={s}", .{ jid, stateLabel(info.state), info.opName() }) catch "op")
    else
        (std.fmt.bufPrint(&op_buf, "{s}  op={s}", .{ stateLabel(info.state), info.opName() }) catch "op");
    ctx.textEx(op_x, y.*, op_line);
    y.* += line_h;

    const in_key: IOKey = .{ .node = .{ .root_id = root_id, .ptr = @intFromPtr(job) }, .kind = .input };
    const io_x = op_x + layout.io_extra_indent;
    const io_w = @max(40, ctx.size().x - io_x - 8);
    drawJobIO(forrest, ctx, io_x, y, io_w, "input", in_key, info.task.input, sectionDefaultExpanded(.input));

    if (show_children_section) {
        drawJobChildren(forrest, io, root_id, job, ctx, y, io_x, io_w, depth, expanded);
    }

    drawJobTelemetry(forrest, root_id, @constCast(job), ctx, y, io_x, io_w);
}

pub const Output = struct {
    value: myc.AnyValue,

    pub fn draw(self: Output, ctx: framectx.FrameCtx, x: f32, y: f32) void {
        drawAnyValue(ctx, x, y, "output", self.value, ctx.lineHeight());
    }
};

fn drawAnyValue(ctx: framectx.FrameCtx, x: f32, y: f32, prefix: []const u8, value: myc.AnyValue, line_h: f32) void {
    var ref_buf: [80]u8 = undefined;
    const ref_txt = formatRef(&ref_buf, value.ref);

    var type_ref_buf: [80]u8 = undefined;
    const type_ref_txt = formatRef(&type_ref_buf, value._type.ref);

    var line1_buf: [256]u8 = undefined;
    const line1 = std.fmt.bufPrint(&line1_buf, "{s}.ref={s}", .{ prefix, ref_txt }) catch "ref";
    ctx.textEx(x, y, line1);

    var line2_buf: [256]u8 = undefined;
    const line2 = std.fmt.bufPrint(&line2_buf, "{s}._type.ref={s}", .{ prefix, type_ref_txt }) catch "type.ref";
    ctx.textEx(x, y + line_h, line2);

    var line3_buf: [256]u8 = undefined;
    const line3 = std.fmt.bufPrint(&line3_buf, "{s}._type.type2.code={s}", .{ prefix, @tagName(value._type.type2.code) }) catch "type.code";
    ctx.textEx(x, y + line_h * 2, line3);

    var line4_buf: [256]u8 = undefined;
    const line4 = std.fmt.bufPrint(&line4_buf, "{s}._type.type2.data={d}", .{ prefix, value._type.type2.data }) catch "type.data";
    ctx.textEx(x, y + line_h * 3, line4);
}

fn drawJobIO(forrest: *JobForrest, ctx: framectx.FrameCtx, x: f32, y: *f32, width: f32, label: []const u8, key: IOKey, maybe_value: ?myc.AnyValue, default_expanded: bool) void {
    const line_h = ctx.lineHeight();
    const header_h = line_h;
    const region = framectx.Region{ .x = x, .y = y.*, .w = width, .h = header_h };
    if (ctx.mouseIn(region)) {
        forrest.toggleIO(key, default_expanded);
    }

    const expanded = forrest.ioExpanded(key, default_expanded);
    const disclosure_w = disclosureWidth(ctx);
    const icon_gap = @max(ctx.fontSize() * 0.4, 8.0);
    const label_x = x + disclosure_w + icon_gap;
    drawDisclosureArrow(ctx, x, y.*, expanded, ctx.color(framectx.Col.Text), ctx.fontSize() * 0.2);
    ctx.textEx(label_x, y.*, label);
    y.* += line_h;

    if (!expanded) return;
    const value_x = label_x;
    if (maybe_value) |value| {
        const value_h = @as(f32, @floatFromInt(anyvalue_field_lines)) * line_h;
        const backdrop_pad: f32 = 4;
        const value_w = @max(1, x + width - value_x - backdrop_pad);
        ctx.rectFilled(value_x - backdrop_pad, y.* - 1, value_w + backdrop_pad * 2, value_h + 2, ctx.color(framectx.Col.ChildBg));
        drawAnyValue(ctx, value_x, y.*, label, value, line_h);
        y.* += value_h;
    } else {
        ctx.textEx(value_x, y.*, "<none>");
        y.* += line_h;
    }
}

fn drawJobChildren(forrest: *JobForrest, io: std.Io, root_id: sys.FQJobID, job: *const sys.Job, ctx: framectx.FrameCtx, y: *f32, x: f32, width: f32, depth: usize, expanded: bool) void {
    const line_h = ctx.lineHeight();
    const key_node: NodeKey = .{ .root_id = root_id, .ptr = @intFromPtr(job) };
    const key: IOKey = .{ .node = key_node, .kind = .children };
    const disclosure_w = disclosureWidth(ctx);
    const icon_gap = @max(ctx.fontSize() * 0.4, 8.0);
    const label_x = x + disclosure_w + icon_gap;

    const region = framectx.Region{ .x = x, .y = y.*, .w = width, .h = line_h };
    if (ctx.mouseIn(region)) {
        forrest.toggleIO(key, sectionDefaultExpanded(.children));
    }

    const section_open = forrest.ioExpanded(key, sectionDefaultExpanded(.children));
    drawDisclosureArrow(ctx, x, y.*, section_open, ctx.color(framectx.Col.Text), ctx.fontSize() * 0.2);
    ctx.textEx(label_x, y.*, "children");
    y.* += line_h;

    if (!section_open) return;

    const viewport_h = childrenViewportHeight(ctx);
    const viewport_region = framectx.Region{ .x = label_x, .y = y.*, .w = @max(1, x + width - label_x), .h = viewport_h };
    const backdrop_pad: f32 = 4;
    ctx.rectFilled(viewport_region.x - backdrop_pad, viewport_region.y - 1, viewport_region.w + backdrop_pad * 2, viewport_region.h + 2, ctx.color(framectx.Col.ChildBg));

    var content_h: f32 = 0;
    if (expanded) {
        if (job.children) |ch| {
            for (ch.jobs.items) |child| {
                content_h += nodeHeight(forrest, root_id, child, ctx, false, true);
            }
        }
    }

    var vps = forrest.childrenViewportState(key_node).begin(ctx, viewport_region, content_h);
    _ = vps.consumeWheel(line_h * 2);
    vps.tick();

    vps.beginClip();
    var inner_y: f32 = viewport_region.y - vps.offsetY();
    if (expanded) {
        if (job.children) |ch| {
            for (ch.jobs.items, 0..) |child, child_idx| {
                if (inner_y > viewport_region.y + viewport_region.h) break;

                const child_h = nodeHeight(forrest, root_id, child, ctx, false, true);
                if (inner_y + child_h < viewport_region.y) {
                    inner_y += child_h;
                    continue;
                }

                var child_local_y = inner_y - viewport_region.y;
                drawNodeRows(
                    forrest,
                    io,
                    root_id,
                    child,
                    ctx.transform(.{ .x = label_x, .y = viewport_region.y }),
                    &child_local_y,
                    depth + 1,
                    @intCast(child_idx),
                    true,
                );
                inner_y = viewport_region.y + child_local_y;
            }
        }
    }
    vps.endClip();

    y.* += viewport_h;
}

const telem_max_buffer = 128 * 1024;
const telem_read_chunk = 4096;

// telemReadLoop is the background fiber driving a single log stream. It reads
// positionally from the sys LogReader and appends into the JobLog tail buffer.
// It runs on an event-loop worker thread, serialized against the render thread
// via the shared state_lock.
fn telemReadLoop(ctx: *TelemReadCtx) void {
    const log = ctx.log;
    const job = ctx.job;
    const io = ctx.io;
    defer {
        log.running.store(false, .release);
        job.system.alloc.destroy(ctx);
    }

    var buf: [telem_read_chunk]u8 = undefined;
    while (true) {
        if (log.stop.load(.acquire)) break;

        // The render thread holds state_lock for the whole frame, so acquiring
        // it here makes our buffer access mutually exclusive with drawing.
        // Use tryLock (plus a yield) rather than a blocking lock so the fiber
        // never blocks indefinitely on the render thread's lock: this keeps
        // telemJoin deadlock-safe even when called while the lock is held.
        if (!ctx.state_lock.tryLock()) {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch break;
            continue;
        }

        const reader = log.reader orelse {
            ctx.state_lock.unlock(io);
            break;
        };
        const n = reader.readPositional(io, &buf, log.offset) catch {
            ctx.state_lock.unlock(io);
            break;
        };
        if (n > 0) {
            telemAppend(log, job.system.alloc, buf[0..n]);
            ctx.state_lock.unlock(io);
            // Let the render thread draw with the latest data.
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch break;
            continue;
        }

        // No new data right now.
        if (telemJobDone(job)) {
            _ = job.flushLog(reader.name);
            const t = reader.readPositional(io, &buf, log.offset) catch {
                ctx.state_lock.unlock(io);
                break;
            };
            if (t > 0) telemAppend(log, job.system.alloc, buf[0..t]);
            log.eof = true;
        }
        ctx.state_lock.unlock(io);

        if (log.eof) break;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch break;
    }
}

fn telemJobDone(job: *sys.Job) bool {
    const info = job.info();
    return switch (info.state) {
        .spawned, .running => false,
        .done => true,
    };
}

// Append a chunk read by the background fiber under state_lock. The buffer is
// pre-reserved to telem_max_buffer on the render thread, so telemAppend only
// ever shifts in place and never grows the allocation; the reserved capacity
// bounds any single append within its limit.
fn telemAppend(log: *JobLog, alloc: std.mem.Allocator, data_: []const u8) void {
    if (data_.len == 0) return;

    const keep_cap = telem_max_buffer;
    const data: []const u8 = if (data_.len > keep_cap) data_[data_.len - keep_cap ..] else data_;

    if (log.buffer.items.len + data.len > keep_cap) {
        const excess = log.buffer.items.len + data.len - keep_cap;
        const trim = @min(excess, log.buffer.items.len);
        const keep = log.buffer.items.len - trim;
        std.mem.copyForwards(u8, log.buffer.items[0..keep], log.buffer.items[trim..]);
        log.buffer.items.len = keep;
    }

    log.buffer.appendSlice(alloc, data) catch return;
    log.offset += data.len;
}

// telemJoin stops and joins a job's telemetry read fiber, if any.
fn telemJoin(forrest: *JobForrest, log: *JobLog) void {
    if (log.future) |*fut| {
        log.stop.store(true, .release);
        _ = fut.cancel(forrest.io);
        fut.await(forrest.io);
    }
    log.future = null;
    log.running.store(false, .release);
}

// telemSwitch stops any in-flight fiber, then starts a fresh one reading from
// the given log stream from offset 0.
fn telemSwitch(log: *JobLog, forrest: *JobForrest, job: *sys.Job, name: []const u8) void {
    telemJoin(forrest, log);
    telemFreeName(forrest.alloc, log);
    // Reserve the full cap up front on the render thread so the background
    // fiber (which runs on an event-loop worker thread) never allocates,
    // avoiding a heap race with the render thread's own allocations.
    log.buffer.ensureTotalCapacity(forrest.alloc, telem_max_buffer) catch @panic("OOM");
    log.buffer.clearRetainingCapacity();
    log.offset = 0;
    log.eof = false;
    log.follow = true;
    log.stop.store(false, .release);
    log.reader = job.openLogReader(name) orelse return; // retried next frame

    const ctx = forrest.alloc.create(TelemReadCtx) catch @panic("OOM");
    ctx.* = .{ .job = job, .log = log, .io = forrest.io, .state_lock = forrest.state_lock };
    log.active_name = forrest.alloc.dupe(u8, name) catch @panic("OOM");
    log.running.store(true, .release);
    log.future = std.Io.async(forrest.io, telemReadLoop, .{ctx});
}

fn drawJobTelemetry(forrest: *JobForrest, root_id: sys.FQJobID, job: *sys.Job, ctx: framectx.FrameCtx, y: *f32, x: f32, width: f32) void {
    const line_h = ctx.lineHeight();
    const node_key: NodeKey = .{ .root_id = root_id, .ptr = @intFromPtr(job) };
    const key: IOKey = .{ .node = node_key, .kind = .telemetry };
    const disclosure_w = disclosureWidth(ctx);
    const icon_gap = @max(ctx.fontSize() * 0.4, 8.0);
    const label_x = x + disclosure_w + icon_gap;

    const region = framectx.Region{ .x = x, .y = y.*, .w = width, .h = line_h };
    if (ctx.mouseIn(region)) {
        forrest.toggleIO(key, sectionDefaultExpanded(.telemetry));
    }

    const section_open = forrest.ioExpanded(key, sectionDefaultExpanded(.telemetry));
    drawDisclosureArrow(ctx, x, y.*, section_open, ctx.color(framectx.Col.Text), ctx.fontSize() * 0.2);
    ctx.textEx(label_x, y.*, "telemetry");
    y.* += line_h;

    if (!section_open) return;

    const log = forrest.logState(node_key);

    var names: ?[]const []const u8 = null;
    defer if (names) |ns| {
        for (ns) |nm| forrest.alloc.free(nm);
        forrest.alloc.free(ns);
    };
    names = job.logNames(forrest.alloc) catch null;
    const all_names = names orelse &[_][]const u8{};

    // Tab bar
    const tab_h = line_h;
    const tab_y = y.*;
    y.* += tab_h;

    if (all_names.len > 0) {
        // Map the active tab name onto the current set of names; pick the first
        // if the stored active tab is no longer present.
        var active_name: []const u8 = all_names[0];
        if (log.active_name) |at| {
            for (all_names) |n| {
                if (std.mem.eql(u8, n, at)) {
                    active_name = n;
                    break;
                }
            }
        }
        const still_active = if (log.active_name) |at| std.mem.eql(u8, at, active_name) else false;
        if (!still_active) {
            // First time (or stream changed externally): start reading.
            telemSwitch(log, forrest, job, active_name);
        }

        // Draw tabs
        var tab_x = label_x;
        for (all_names) |n| {
            const is_active = std.mem.eql(u8, n, active_name);
            const w = ctx.textSize(n).x + ctx.fontSize();
            const tab_region = framectx.Region{ .x = tab_x, .y = tab_y, .w = w, .h = tab_h };
            ctx.rectFilled(tab_x, tab_y, w, tab_h, if (is_active) ctx.color(framectx.Col.Header) else ctx.color(framectx.Col.ChildBg));
            ctx.textEx(tab_x + ctx.fontSize() * 0.5, tab_y, n);
            if (!is_active and ctx.mouseIn(tab_region)) {
                telemSwitch(log, forrest, job, n);
            }
            tab_x += w;
        }
    }

    // Content viewport
    const viewport_h = childrenViewportHeight(ctx);
    const viewport_region = framectx.Region{ .x = label_x, .y = y.*, .w = @max(1, x + width - label_x), .h = viewport_h };
    const backdrop_pad: f32 = 4;
    ctx.rectFilled(viewport_region.x - backdrop_pad, viewport_region.y - 1, viewport_region.w + backdrop_pad * 2, viewport_region.h + 2, ctx.color(framectx.Col.ChildBg));

    if (all_names.len > 0) {
        telemDrawContent(log, ctx, viewport_region, line_h);
    } else {
        ctx.textEx(viewport_region.x, viewport_region.y, "<no logs>");
    }
    y.* += viewport_h;
}

fn telemDrawContent(log: *JobLog, ctx: framectx.FrameCtx, region: framectx.Region, line_h: f32) void {
    // The render thread holds state_lock for the whole frame, which is the same
    // lock the read fiber acquires before mutating the buffer, so `data` is
    // stable for the entire draw.
    const data = log.buffer.items;
    var line_count: usize = if (data.len > 0) 1 else 0;
    for (data) |b| {
        if (b == '\n') line_count += 1;
    }
    const content_h = @as(f32, @floatFromInt(line_count)) * line_h;

    var vps = log.viewport.begin(ctx, region, content_h);
    const wheel = ctx.mouseWheelY();
    if (wheel != 0 and ctx.mouseOver(region)) {
        if (wheel > 0) log.follow = false; // scrolled up: stop following
        if (wheel < 0) log.follow = true;
    }
    _ = vps.consumeWheel(line_h * 2);
    vps.tick();
    if (log.follow) {
        log.viewport.offset_y = vps.max_scroll;
        log.viewport.velocity_y = 0;
    }

    vps.beginClip();
    const sub_ctx = ctx.transform(.{ .x = region.x, .y = region.y });
    var draw_y: f32 = -vps.offsetY();

    // `data` is stable for the entire draw: the read fiber can only append
    // while holding state_lock, which the render thread holds for this frame.
    var line_start: usize = 0;
    while (line_start < data.len) {
        if (draw_y > region.h) break;
        const line_end = std.mem.indexOfScalarPos(u8, data, line_start, '\n') orelse data.len;
        if (draw_y + line_h >= 0) {
            sub_ctx.textEx(0, draw_y, data[line_start..line_end]);
        }
        if (line_end < data.len) {
            line_start = line_end + 1;
        } else {
            line_start = line_end;
        }
        draw_y += line_h;
    }

    if (log.running.load(.acquire)) {
        const glyph = telemSpinnerGlyph(ctx);
        sub_ctx.textEx(0, @max(0, draw_y), glyph);
    }

    vps.endClip();
}

const telem_spinner = [_][]const u8{ "|", "/", "-", "\\" };

fn telemSpinnerGlyph(ctx: framectx.FrameCtx) []const u8 {
    const idx = @as(usize, @intFromFloat(@mod(ctx.time * 8.0, @as(f64, @floatFromInt(telem_spinner.len)))));
    return telem_spinner[idx];
}

fn childrenViewportHeight(ctx: framectx.FrameCtx) f32 {
    return @max(ctx.lineHeight() * 8.0, ctx.fontSize() * 10.0);
}

fn ioLineCount(forrest: *const JobForrest, key: IOKey, has_value: bool, default_expanded: bool) usize {
    var n: usize = 1;
    if (!forrest.ioExpanded(key, default_expanded)) return n;
    if (has_value) {
        n += anyvalue_field_lines;
    } else {
        n += 1;
    }
    return n;
}

fn formatRef(buf: []u8, ref: myc.Ref(myc.Opaque)) []const u8 {
    return std.fmt.bufPrint(buf, "@{x:0>64}", .{ref.cid}) catch "@<invalid-ref>";
}

fn rootJobIDEql(a: sys.FQJobID, b: sys.FQJobID) bool {
    return a.created_at == b.created_at and a.random == b.random;
}

pub fn drawFQJobID(ctx: framectx.FrameCtx, io: std.Io, id: sys.FQJobID) void {
    var buf: [192]u8 = undefined;
    const txt = formatFQJobID(&buf, io, id);
    ctx.textEx(0, 0, txt);
}

fn formatFQJobID(buf: []u8, io: std.Io, id: sys.FQJobID) []const u8 {
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = @intCast(@divTrunc(id.created_at, 1000)) };
    const epoch_day = epoch_seconds.getEpochDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    const year = year_day.year;
    const month = month_day.month.numeric();
    const day = month_day.day_index + 1;
    const hour = day_seconds.getHoursIntoDay();
    const minute = day_seconds.getMinutesIntoHour();
    const second = day_seconds.getSecondsIntoMinute();
    const millisecond = @as(u16, @intCast(@mod(id.created_at, 1000)));

    const now_ms: i128 = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const then_ms: i128 = @intCast(id.created_at);
    const ago_seconds: u64 = if (now_ms > then_ms)
        @intCast(@divTrunc(now_ms - then_ms, 1000))
    else
        0;

    var ago_buf: [48]u8 = undefined;
    const ago = formatTimeAgo(&ago_buf, ago_seconds);

    return std.fmt.bufPrint(
        buf,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3} {x:0>16} ({s})",
        .{ year, month, day, hour, minute, second, millisecond, id.random, ago },
    ) catch "<invalid root job id>";
}

fn formatTimeAgo(buf: []u8, ago_seconds: u64) []const u8 {
    if (ago_seconds < 60) {
        return std.fmt.bufPrint(buf, "{d} seconds ago", .{ago_seconds}) catch "time ago";
    }

    const minutes = @divTrunc(ago_seconds, 60);
    const seconds = @mod(ago_seconds, 60);

    if (ago_seconds < 10 * 60) {
        return std.fmt.bufPrint(buf, "{d} minutes {d} seconds ago", .{ minutes, seconds }) catch "time ago";
    }

    return std.fmt.bufPrint(buf, "{d} minutes ago", .{minutes}) catch "time ago";
}

/// stateLabel names a job's state for the card's header line. A running job
/// that is currently parked in a claim reads as queued: queuing is a subset
/// of running (see JobInfo.Running.queuing_since).
fn stateLabel(state: JobState) []const u8 {
    return switch (state) {
        .spawned => "spawned",
        .running => |r| if (r.queuing_since != null) "queued" else "running",
        .done => "done",
    };
}

fn rootDoneValue(info: sys.JobInfo) ?myc.AnyValue {
    return switch (info.state) {
        .spawned, .running => null,
        .done => |d| if (d.result) |res| switch (res) {
            .ok => |v| v.value,
            .err => |v| v,
        } else |_| null,
    };
}

fn drawDisclosureArrow(ctx: framectx.FrameCtx, x: f32, y: f32, expanded: bool, color: framectx.U32, half_s: f32) void {
    _ = color;
    _ = half_s;
    ctx.textEx(x, y, if (expanded) icons.expanded else icons.collapsed);
}

fn disclosureWidth(ctx: framectx.FrameCtx) f32 {
    const down_w = ctx.textSize(icons.expanded).x;
    const right_w = ctx.textSize(icons.collapsed).x;
    return @max(@max(down_w, right_w), ctx.fontSize() * 0.9);
}

const NodeLayout = struct {
    indent_step: f32,
    disclosure_w: f32,
    icon_gap: f32,
    io_extra_indent: f32,
};

fn nodeLayout(ctx: framectx.FrameCtx) NodeLayout {
    const font_size = ctx.fontSize();
    return .{
        .indent_step = @max(font_size * 1.2, 18.0),
        .disclosure_w = disclosureWidth(ctx),
        .icon_gap = @max(font_size * 0.4, 8.0),
        .io_extra_indent = @max(font_size * 0.7, 10.0),
    };
}

/// isRunning reports whether the job is still in flight (spawned or running),
/// so its card keeps animating until it has an outcome.
fn isRunning(state: JobState) bool {
    return switch (state) {
        .spawned, .running => true,
        .done => false,
    };
}

fn lerpColor(a: framectx.U32, b: framectx.U32, t_raw: f32) framectx.U32 {
    const t = std.math.clamp(t_raw, 0, 1);

    const a_r: f32 = @floatFromInt((a >> 0) & 0xFF);
    const a_g: f32 = @floatFromInt((a >> 8) & 0xFF);
    const a_b: f32 = @floatFromInt((a >> 16) & 0xFF);
    const a_a: f32 = @floatFromInt((a >> 24) & 0xFF);

    const b_r: f32 = @floatFromInt((b >> 0) & 0xFF);
    const b_g: f32 = @floatFromInt((b >> 8) & 0xFF);
    const b_b: f32 = @floatFromInt((b >> 16) & 0xFF);
    const b_a: f32 = @floatFromInt((b >> 24) & 0xFF);

    const r: u32 = @intFromFloat(a_r + (b_r - a_r) * t);
    const g: u32 = @intFromFloat(a_g + (b_g - a_g) * t);
    const bl: u32 = @intFromFloat(a_b + (b_b - a_b) * t);
    const al: u32 = @intFromFloat(a_a + (b_a - a_a) * t);

    return (al << 24) | (bl << 16) | (g << 8) | r;
}

fn drawClippedGradientSegment(ctx: framectx.FrameCtx, clip_x0: f32, clip_x1: f32, y: f32, h: f32, seg_x0: f32, seg_x1: f32, col0: framectx.U32, col1: framectx.U32) void {
    if (seg_x1 <= seg_x0) return;

    const x0 = @max(clip_x0, seg_x0);
    const x1 = @min(clip_x1, seg_x1);
    if (x1 <= x0) return;

    const t0 = (x0 - seg_x0) / (seg_x1 - seg_x0);
    const t1 = (x1 - seg_x0) / (seg_x1 - seg_x0);
    const c0 = lerpColor(col0, col1, t0);
    const c1 = lerpColor(col0, col1, t1);
    ctx.rectFilledGradient(x0, y, x1 - x0, h, c0, c1, c1, c0);
}
