//! Pure rendering of a build's section view into the terminal frame. The
//! frame is the status bar, then completed wantfile/submodule sections
//! (alphabetical), then running sections (alphabetical) with one row per
//! target and the active job tree beneath each active target. Completed jobs
//! are elided; `▶`/`⏭` are aggregate markers, never per-job. No I/O, so the
//! whole thing is unit-testable.

const std = @import("std");
const model = @import("model.zig");
const sys = @import("sys");

/// Glyphs. `▶` (built) and `⏭` (cached) are the aggregate markers; the target
/// rows use `✔`/`⏭`/`✗` and the live state glyphs. The aggregate markers carry
/// U+FE0E (text presentation) so a terminal picks its text font and gives them
/// one cell, keeping the two icons and their counts aligned; `⏭` otherwise
/// defaults to a double-width emoji.
const glyph_built = "▶\u{FE0E}";
const glyph_cached = "⏭\u{FE0E}";
const glyph_ok = "✔";
const glyph_failed = "✗";
const glyph_spawned = "○";
const glyph_queued = "Q";
const spinners = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

/// ANSI colors; emitted only when Options.color is set.
const col_dim = "\x1b[2m";
const col_reset = "\x1b[0m";
const col_green = "\x1b[32m";
const col_yellow = "\x1b[33m";
const col_orange = "\x1b[38;5;208m";
const col_bold_red = "\x1b[1;31m";
const col_cyan = "\x1b[36m";

pub const Options = struct {
    width: usize = 80,
    max_lines: usize = 24,
    color: bool = false,
    /// spinner is the animation frame; the reporter increments it per paint.
    spinner: usize = 0,
};

/// Detail is how much of a frame to paint; render tries richer levels first
/// and falls back until the frame fits the terminal.
const Detail = enum { full, running_only, collapsed };

/// render formats one frame, newline-separated with no trailing newline. It
/// paints the richest detail level that fits `opts.max_lines`, guaranteeing
/// running work is visible.
pub fn render(alloc: std.mem.Allocator, snap: *const model.Snapshot, opts: Options) ![]u8 {
    // The view borrows its strings from a per-frame arena; the returned text
    // is independent.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const view = try model.buildView(arena.allocator(), snap);

    const full = try renderDetail(alloc, &view, snap, opts, .full);
    if (countLines(full) <= opts.max_lines) return full;
    alloc.free(full);

    const running = try renderDetail(alloc, &view, snap, opts, .running_only);
    if (countLines(running) <= opts.max_lines) return running;
    alloc.free(running);

    // Even collapsed, the frame may not fit: cap running rows with an overflow
    // line rather than dropping the live region.
    const collapsed = try renderDetail(alloc, &view, snap, opts, .collapsed);
    if (countLines(collapsed) <= opts.max_lines) return collapsed;
    alloc.free(collapsed);
    return renderMinimal(alloc, &view, snap, opts);
}

fn countLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    var n: usize = 1;
    for (text) |c| if (c == '\n') {
        n += 1;
    };
    return n;
}

fn renderDetail(
    alloc: std.mem.Allocator,
    view: *const model.ModuleView,
    snap: *const model.Snapshot,
    opts: Options,
    detail: Detail,
) ![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    const tot = model.totals(view);
    const dur_w = durationWidth(view, snap);
    const path_col = maxSectionPathCol(view);
    try renderBar(&out, alloc, snap, tot, dur_w, opts);
    try renderModule(&out, alloc, view, snap, opts, detail, dur_w, path_col, 0);
    return out.toOwnedSlice(alloc);
}

/// renderMinimal is the last resort: the status bar plus as many running
/// target rows as fit, then a `… +N running` line.
fn renderMinimal(
    alloc: std.mem.Allocator,
    view: *const model.ModuleView,
    snap: *const model.Snapshot,
    opts: Options,
) ![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    const tot = model.totals(view);
    const dur_w = durationWidth(view, snap);
    try renderBar(&out, alloc, snap, tot, dur_w, opts);

    var rows = std.ArrayListUnmanaged(TargetRow).empty;
    defer rows.deinit(alloc);
    try collectRunningTargets(alloc, view, &rows);

    const budget = if (opts.max_lines > 1) opts.max_lines - 1 else 0;
    const shown = @min(rows.items.len, if (budget > 1) budget - 1 else 0);
    for (rows.items[0..shown]) |row| {
        try renderTargetRow(&out, alloc, row.target, snap, opts, 0, dur_w);
    }
    if (rows.items.len > shown) {
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "… +{d} running", .{rows.items.len - shown}) catch "…";
        try appendLine(&out, alloc, text);
    }
    return out.toOwnedSlice(alloc);
}

const TargetRow = struct {
    path: []const u8,
    target: model.TargetView,
};

fn collectRunningTargets(alloc: std.mem.Allocator, m: *const model.ModuleView, out: *std.ArrayListUnmanaged(TargetRow)) !void {
    for (m.sections) |*s| switch (s.*) {
        .wantfile => |*w| {
            for (w.targets) |tv| {
                if (model.nodeActive(tv.node)) try out.append(alloc, .{ .path = w.path, .target = tv });
            }
        },
        .submodule => |*sub| try collectRunningTargets(alloc, sub, out),
    };
}

// -- module / section lines ----------------------------------------------

fn renderModule(
    out: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    m: *const model.ModuleView,
    snap: *const model.Snapshot,
    opts: Options,
    detail: Detail,
    dur_w: usize,
    path_col: usize,
    depth: usize,
) anyerror!void {
    if (detail != .running_only) {
        for (m.sections) |*s| {
            if (!s.active()) try renderCompletedSection(out, alloc, s.*, snap, opts, dur_w, path_col, depth);
        }
    }
    // Module-level jobs (the planning pass) are not wantfiles; show them just
    // above the running sections so running work stays at the bottom.
    for (m.jobs) |j| {
        if (model.nodeActive(j)) try renderJobRow(out, alloc, j, snap, opts, depth, dur_w);
    }
    for (m.sections) |*s| {
        if (s.active()) try renderRunningSection(out, alloc, s, snap, opts, detail, dur_w, path_col, depth);
    }
}

fn renderCompletedSection(
    out: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    s: model.SectionView,
    snap: *const model.Snapshot,
    opts: Options,
    dur_w: usize,
    path_col: usize,
    depth: usize,
) !void {
    const agg = model.aggregateSection(s);
    const state: model.State = if (agg.failed > 0) .failed else .ok;
    try renderSectionLine(out, alloc, s.path(), state, agg, sectionElapsedMs(&s, snap.now_ms), opts, dur_w, path_col, depth);
}

fn renderRunningSection(
    out: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    s: *const model.SectionView,
    snap: *const model.Snapshot,
    opts: Options,
    detail: Detail,
    dur_w: usize,
    path_col: usize,
    depth: usize,
) anyerror!void {
    switch (s.*) {
        .wantfile => |*w| {
            const agg = model.Agg{ .built = w.built, .cached = w.cached, .failed = w.failed };
            const state: model.State = if (agg.failed > 0) .failed else .running;
            try renderSectionLine(out, alloc, w.path, state, agg, sectionElapsedMs(s, snap.now_ms), opts, dur_w, path_col, depth);
            for (w.targets) |tv| {
                try renderTargetRow(out, alloc, tv, snap, opts, depth + 1, dur_w);
                if (detail != .collapsed and model.isActiveState(tv.node.state)) {
                    var base = std.ArrayListUnmanaged(u8).empty;
                    defer base.deinit(alloc);
                    try appendIndent(&base, alloc, depth + 2);
                    try renderChildList(out, alloc, tv.node, base.items, snap, opts, dur_w);
                }
            }
        },
        .submodule => |*m| {
            const agg = model.aggregateSection(s.*);
            const state: model.State = if (agg.failed > 0) .failed else .running;
            try renderSectionLine(out, alloc, m.path, state, agg, sectionElapsedMs(s, snap.now_ms), opts, dur_w, path_col, depth);
            try renderModule(out, alloc, m, snap, opts, detail, dur_w, path_col, depth + 1);
        },
    }
}

/// renderSectionLine is the shared wantfile/submodule header: state glyph,
/// path padded so every header's aggregate starts in the same column, the
/// section's running time, then the `▶/⏭/✗` aggregate.
fn renderSectionLine(
    out: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    path: []const u8,
    state: model.State,
    agg: model.Agg,
    elapsed_ms: u64,
    opts: Options,
    dur_w: usize,
    path_col: usize,
    depth: usize,
) !void {
    var line = std.ArrayListUnmanaged(u8).empty;
    defer line.deinit(alloc);
    try appendIndent(&line, alloc, depth);
    try appendGlyph(&line, alloc, state, spawner(0), opts);
    try line.append(alloc, ' ');
    try line.appendSlice(alloc, path);
    var path_pad = path_col -| (depth * 2 + displayWidth(path));
    while (path_pad > 0) : (path_pad -= 1) try line.append(alloc, ' ');
    try appendDurBracket(&line, alloc, elapsed_ms, dur_w);
    try line.appendSlice(alloc, "  ");
    try appendAgg(&line, alloc, agg, opts);
    try appendTruncatedAnsi(out, alloc, line.items, opts.width);
}

/// renderJobRow prints a module-level job (the planning pass) as a row.
fn renderJobRow(
    out: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    node: *const model.Node,
    snap: *const model.Snapshot,
    opts: Options,
    depth: usize,
    dur_w: usize,
) !void {
    var line = std.ArrayListUnmanaged(u8).empty;
    defer line.deinit(alloc);
    try appendIndent(&line, alloc, depth);
    try appendNodeBody(&line, alloc, node, snap, opts, dur_w);
    try appendTruncatedAnsi(out, alloc, line.items, opts.width);
}

fn renderTargetRow(
    out: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    tv: model.TargetView,
    snap: *const model.Snapshot,
    opts: Options,
    depth: usize,
    dur_w: usize,
) !void {
    var line = std.ArrayListUnmanaged(u8).empty;
    defer line.deinit(alloc);
    try appendIndent(&line, alloc, depth);
    const node = tv.node;
    try appendNodeGlyph(&line, alloc, node, opts);
    try line.append(alloc, ' ');
    try line.appendSlice(alloc, tv.output);
    try appendNodeTail(&line, alloc, node, snap, opts, dur_w);
    try appendTruncatedAnsi(out, alloc, line.items, opts.width);
}

// -- active job subtree ---------------------------------------------------

fn renderChildList(
    out: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    parent: *const model.Node,
    base_prefix: []const u8,
    snap: *const model.Snapshot,
    opts: Options,
    dur_w: usize,
) !void {
    var vis = std.ArrayListUnmanaged(*const model.Node).empty;
    defer vis.deinit(alloc);
    for (parent.children) |*c| {
        if (model.nodeActive(c)) try vis.append(alloc, c);
    }
    for (vis.items, 0..) |child, i| {
        const last = i + 1 == vis.items.len;
        var line = std.ArrayListUnmanaged(u8).empty;
        defer line.deinit(alloc);
        try line.appendSlice(alloc, base_prefix);
        try line.appendSlice(alloc, if (last) "└─ " else "├─ ");
        try appendNodeBody(&line, alloc, child, snap, opts, dur_w);
        try appendTruncatedAnsi(out, alloc, line.items, opts.width);

        var child_prefix = std.ArrayListUnmanaged(u8).empty;
        defer child_prefix.deinit(alloc);
        try child_prefix.appendSlice(alloc, base_prefix);
        try child_prefix.appendSlice(alloc, if (last) "   " else "│  ");
        try renderChildList(out, alloc, child, child_prefix.items, snap, opts, dur_w);
    }
}

/// appendNodeBody writes `glyph op [transfer]  [dur]  in=@…`.
fn appendNodeBody(
    line: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    node: *const model.Node,
    snap: *const model.Snapshot,
    opts: Options,
    dur_w: usize,
) !void {
    try appendNodeGlyph(line, alloc, node, opts);
    try line.append(alloc, ' ');
    try line.appendSlice(alloc, node.op);
    try appendNodeTail(line, alloc, node, snap, opts, dur_w);
    if (node.transfer) |transfer| {
        try line.appendSlice(alloc, "  ");
        try writeTransfer(line, alloc, transfer, snap.now_ms);
    }
}

/// appendDurBracket writes the right-aligned `  [<millis>s]` margin shared
/// by section headers, targets, and job rows.
fn appendDurBracket(line: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, ms: u64, dur_w: usize) !void {
    var dur_buf: [24]u8 = undefined;
    const dur = formatDurationMs(&dur_buf, ms);
    try line.appendSlice(alloc, "  [");
    var pad = dur_w -| dur.len;
    while (pad > 0) : (pad -= 1) try line.append(alloc, ' ');
    try line.appendSlice(alloc, dur);
    try line.appendSlice(alloc, "s]");
}

/// appendNodeTail writes the `[dur] CPU=…,MEM=…,TO=… in=@…` tail shared by
/// node and target lines, plus the result hash once the job is done.
fn appendNodeTail(
    line: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    node: *const model.Node,
    snap: *const model.Snapshot,
    opts: Options,
    dur_w: usize,
) !void {
    try appendDurBracket(line, alloc, node.elapsedMs(snap.now_ms), dur_w);
    try line.appendSlice(alloc, "  ");
    try writeBudget(line, alloc, node.budget);
    try line.appendSlice(alloc, "  in=");

    var ref_buf: [64]u8 = undefined;
    try line.append(alloc, '@');
    if (opts.color) try line.appendSlice(alloc, col_cyan);
    try line.appendSlice(alloc, shortHex(&ref_buf, node.input_cid));
    if (opts.color) try line.appendSlice(alloc, col_reset);

    if (node.result_cid) |cid| {
        try line.appendSlice(alloc, "  out=");
        try line.append(alloc, '@');
        if (opts.color) try line.appendSlice(alloc, col_cyan);
        try line.appendSlice(alloc, shortHex(&ref_buf, cid));
        if (opts.color) try line.appendSlice(alloc, col_reset);
    }
}

// -- status bar -----------------------------------------------------------

fn renderBar(
    out: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    snap: *const model.Snapshot,
    tot: model.Totals,
    dur_w: usize,
    opts: Options,
) !void {
    var line = std.ArrayListUnmanaged(u8).empty;
    defer line.deinit(alloc);

    const state: model.State = if (tot.failed > 0)
        .failed
    else if (tot.running > 0 or tot.built + tot.cached == 0)
        .running
    else
        .ok;
    try appendGlyph(&line, alloc, state, spawner(opts.spinner), opts);
    try line.append(alloc, ' ');

    var dur_buf: [24]u8 = undefined;
    const dur = formatDurationMs(&dur_buf, buildElapsedMs(snap));
    try line.append(alloc, '[');
    var pad = dur_w -| dur.len;
    while (pad > 0) : (pad -= 1) try line.append(alloc, ' ');
    try line.appendSlice(alloc, dur);
    try line.appendSlice(alloc, "s]  ");

    try appendAgg(&line, alloc, .{ .built = tot.built, .cached = tot.cached, .failed = tot.failed }, opts);
    try line.appendSlice(alloc, "  run ");
    try appendInt(&line, alloc, tot.running);
    try line.appendSlice(alloc, "  ");
    try writeBudget(&line, alloc, snap.budget);

    // The start time goes last so a narrow terminal truncates it before the
    // live counters and budget.
    var time_buf: [48]u8 = undefined;
    try line.appendSlice(alloc, "  started ");
    try line.appendSlice(alloc, formatUtcMs(&time_buf, snap.started_ms));

    try appendTruncatedAnsi(out, alloc, line.items, opts.width);
}

// -- shared line pieces ---------------------------------------------------

fn appendIndent(line: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, depth: usize) !void {
    var i: usize = 0;
    while (i < depth) : (i += 1) try line.appendSlice(alloc, "  ");
}

fn appendInt(line: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, n: usize) !void {
    var buf: [24]u8 = undefined;
    try line.appendSlice(alloc, std.fmt.bufPrint(&buf, "{d}", .{n}) catch return error.Overflow);
}

fn appendAgg(line: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, agg: model.Agg, opts: Options) !void {
    if (opts.color) try line.appendSlice(alloc, col_green);
    try appendFmt(line, alloc, "{s} {d: >3}", .{ glyph_built, agg.built });
    if (opts.color) try line.appendSlice(alloc, col_reset);
    try line.append(alloc, ' ');
    if (opts.color) try line.appendSlice(alloc, col_dim);
    try appendFmt(line, alloc, "{s} {d: >3}", .{ glyph_cached, agg.cached });
    if (opts.color) try line.appendSlice(alloc, col_reset);
    if (agg.failed > 0) {
        try line.append(alloc, ' ');
        if (opts.color) try line.appendSlice(alloc, col_bold_red);
        try appendFmt(line, alloc, "{s} {d: >3}", .{ glyph_failed, agg.failed });
        if (opts.color) try line.appendSlice(alloc, col_reset);
    }
}

fn appendFmt(line: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    var buf: [256]u8 = undefined;
    try line.appendSlice(alloc, std.fmt.bufPrint(&buf, fmt, args) catch return error.Overflow);
}

fn appendGlyph(line: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, state: model.State, spinner: []const u8, opts: Options) !void {
    if (opts.color) try line.appendSlice(alloc, stateColor(state));
    try line.appendSlice(alloc, stateGlyph(state, spinner));
    if (opts.color) try line.appendSlice(alloc, col_reset);
}

/// appendNodeGlyph writes a target's or job's state glyph: `⏭` for a
/// task-cache hit, `✔` for a computed ok, otherwise the live state glyph.
fn appendNodeGlyph(line: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, node: *const model.Node, opts: Options) !void {
    const glyph: []const u8 = switch (node.state) {
        .ok => if (node.computed_by != null) glyph_cached else glyph_ok,
        .failed => glyph_failed,
        .spawned => glyph_spawned,
        .queued => glyph_queued,
        .running => spinners[opts.spinner % spinners.len],
    };
    if (opts.color) try line.appendSlice(alloc, stateColor(node.state));
    try line.appendSlice(alloc, glyph);
    if (opts.color) try line.appendSlice(alloc, col_reset);
}

fn stateGlyph(state: model.State, spinner: []const u8) []const u8 {
    return switch (state) {
        .spawned => glyph_spawned,
        .queued => glyph_queued,
        .running => spinner,
        .ok => glyph_ok,
        .failed => glyph_failed,
    };
}

fn stateColor(state: model.State) []const u8 {
    return switch (state) {
        .spawned => col_dim,
        .queued => col_orange,
        .running => col_yellow,
        .ok => col_green,
        .failed => col_bold_red,
    };
}

fn spawner(spinner: usize) []const u8 {
    return spinners[spinner % spinners.len];
}

/// buildElapsedMs is the whole build's elapsed time.
fn buildElapsedMs(snap: *const model.Snapshot) u64 {
    const ms = snap.now_ms - snap.started_ms;
    return if (ms <= 0) 0 else @intCast(ms);
}

/// maxSectionPathCol is the widest `indent + path` among every section in the
/// frame, so a header's aggregate can be padded to a single column.
fn maxSectionPathCol(view: *const model.ModuleView) usize {
    var m: usize = 0;
    walkSectionPathCols(view, 0, &m);
    return m;
}

fn walkSectionPathCols(m: *const model.ModuleView, depth: usize, out: *usize) void {
    for (m.sections) |*s| {
        out.* = @max(out.*, depth * 2 + displayWidth(s.path()));
        switch (s.*) {
            .submodule => |*sub| walkSectionPathCols(sub, depth + 1, out),
            .wantfile => {},
        }
    }
}

/// sectionElapsedMs is a section's wall-clock span: the earliest start to the
/// latest finish (or now, while anything is still in flight).
fn sectionElapsedMs(s: *const model.SectionView, now_ms: i128) u64 {
    var lo: i128 = std.math.maxInt(i128);
    var hi: i128 = std.math.minInt(i128);
    switch (s.*) {
        .wantfile => |*w| for (w.targets) |tv| spanNode(tv.node, now_ms, &lo, &hi),
        .submodule => |*m| spanModule(m, now_ms, &lo, &hi),
    }
    if (lo == std.math.maxInt(i128) or hi <= lo) return 0;
    return @intCast(hi - lo);
}

fn spanModule(m: *const model.ModuleView, now_ms: i128, lo: *i128, hi: *i128) void {
    spanNode(m.node, now_ms, lo, hi);
    for (m.jobs) |j| spanNode(j, now_ms, lo, hi);
    for (m.sections) |*s| switch (s.*) {
        .wantfile => |*w| for (w.targets) |tv| spanNode(tv.node, now_ms, lo, hi),
        .submodule => |*sub| spanModule(sub, now_ms, lo, hi),
    };
}

fn spanNode(node: *const model.Node, now_ms: i128, lo: *i128, hi: *i128) void {
    if (node.created_ms < lo.*) lo.* = node.created_ms;
    const end = node.done_ms orelse now_ms;
    if (end > hi.*) hi.* = end;
    for (node.children) |*c| spanNode(c, now_ms, lo, hi);
}

// -- widths and durations -------------------------------------------------

fn durationWidth(view: *const model.ModuleView, snap: *const model.Snapshot) usize {
    var w: usize = 5;
    var buf: [24]u8 = undefined;
    w = @max(w, formatDurationMs(&buf, buildElapsedMs(snap)).len);
    walkViewDurations(view, snap.now_ms, &w);
    return w;
}

fn walkViewDurations(view: *const model.ModuleView, now_ms: i128, w: *usize) void {
    for (view.jobs) |j| walkNodeDurations(j, now_ms, w);
    for (view.sections) |*s| switch (s.*) {
        .wantfile => |*wf| for (wf.targets) |tv| walkNodeDurations(tv.node, now_ms, w),
        .submodule => |*sub| walkViewDurations(sub, now_ms, w),
    };
}

fn walkNodeDurations(node: *const model.Node, now_ms: i128, w: *usize) void {
    var buf: [24]u8 = undefined;
    w.* = @max(w.*, formatDurationMs(&buf, node.elapsedMs(now_ms)).len);
    for (node.children) |*c| walkNodeDurations(c, now_ms, w);
}

/// writeBudget appends the compact resource ceiling.
fn writeBudget(line: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, budget: sys.Cost) !void {
    var cpu_buf: [16]u8 = undefined;
    var mem_buf: [16]u8 = undefined;
    try appendFmt(line, alloc, "CPU={s},MEM={s},TO={d}", .{
        formatMagnitude(&cpu_buf, budget.cpu, 1000),
        formatMagnitude(&mem_buf, budget.memory, 1024),
        budget.timeout,
    });
}

fn formatMagnitude(buf: []u8, n: u64, base: u64) []const u8 {
    const units = [_][]const u8{ "", "K", "M", "G", "T", "P" };
    if (n < base) return std.fmt.bufPrint(buf, "{d}", .{n}) catch "?";
    var divisor: u64 = 1;
    var unit: usize = 0;
    while (n / divisor >= base and unit + 1 < units.len) : (unit += 1) divisor *= base;
    const whole = n / divisor;
    const frac = (n % divisor) * 10 / divisor;
    if (frac == 0) return std.fmt.bufPrint(buf, "{d}{s}", .{ whole, units[unit] }) catch "?";
    return std.fmt.bufPrint(buf, "{d}.{d}{s}", .{ whole, frac, units[unit] }) catch "?";
}

/// writeTransfer appends a download job's live progress and average rate.
fn writeTransfer(line: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, transfer: model.Transfer, now_ms: i128) !void {
    var done_buf: [24]u8 = undefined;
    const done = formatBytes(&done_buf, transfer.done);
    if (transfer.total > 0) {
        var total_buf: [24]u8 = undefined;
        const total = formatBytes(&total_buf, transfer.total);
        try line.append(alloc, ' ');
        try line.appendSlice(alloc, done);
        try line.append(alloc, '/');
        try line.appendSlice(alloc, total);
    } else {
        try line.append(alloc, ' ');
        try line.appendSlice(alloc, done);
    }
    if (transfer.done == 0 or transfer.started_ms <= 0 or now_ms <= transfer.started_ms) return;
    const elapsed_ms: u64 = @intCast(now_ms - transfer.started_ms);
    if (elapsed_ms == 0) return;
    var rate_buf: [24]u8 = undefined;
    const rate = formatBytes(&rate_buf, transfer.done * std.time.ms_per_s / elapsed_ms);
    try line.appendSlice(alloc, "  ");
    try line.appendSlice(alloc, rate);
    try line.appendSlice(alloc, "/s");
}

fn formatBytes(buf: []u8, n: u64) []const u8 {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB", "PiB" };
    if (n < 1024) return std.fmt.bufPrint(buf, "{d} B", .{n}) catch "?";
    var value: f64 = @floatFromInt(n);
    var unit: usize = 0;
    while (value >= 1024 and unit + 1 < units.len) : (unit += 1) value /= 1024;
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ value, units[unit] }) catch "?";
}

/// shortHex renders a CID's first 8 hex digits.
fn shortHex(buf: []u8, cid: u256) []const u8 {
    var full: [64]u8 = undefined;
    const hex = std.fmt.bufPrint(&full, "{x:0>64}", .{cid}) catch return "?";
    return std.fmt.bufPrint(buf, "{s}", .{hex[0..8]}) catch "?";
}

fn formatUtcMs(buf: []u8, ms: i128) []const u8 {
    const secs_i = @divTrunc(ms, std.time.ms_per_s);
    const secs: u64 = if (secs_i < 0) 0 else @intCast(secs_i);
    const epoch = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = epoch.getEpochDay();
    const day_secs = epoch.getDaySeconds();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    }) catch "????-??-?? ??:??:??Z";
}

fn formatDurationMs(buf: []u8, ms: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{d}.{d:0>3}", .{ ms / 1000, ms % 1000 }) catch "?";
}

// -- output helpers -------------------------------------------------------

fn appendLine(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, line: []const u8) !void {
    if (out.items.len > 0) try out.append(alloc, '\n');
    try out.appendSlice(alloc, line);
}

fn appendTruncatedAnsi(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, line: []const u8, width: usize) !void {
    const t = try truncateAnsi(alloc, line, width);
    defer alloc.free(t);
    try appendLine(out, alloc, t);
}

fn ansiEnd(s: []const u8, i: usize) usize {
    if (s[i] != 0x1b) return i + 1;
    var j = i + 1;
    if (j < s.len and s[j] == '[') {
        j += 1;
        while (j < s.len and !(s[j] >= 0x40 and s[j] <= 0x7e)) : (j += 1) {}
        if (j < s.len) j += 1;
    }
    return j;
}

fn truncateAnsi(alloc: std.mem.Allocator, s: []const u8, max_cols: usize) ![]const u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    var cols: usize = 0;
    var i: usize = 0;
    var open = false;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            const end = ansiEnd(s, i);
            if (cols > max_cols) break;
            try out.appendSlice(alloc, s[i..end]);
            if (s[end - 1] == 'm') open = !std.mem.eql(u8, s[i..end], col_reset);
            i = end;
            continue;
        }
        if (cols >= max_cols) break;
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch 0xffff;
        try out.appendSlice(alloc, s[i .. i + len]);
        i += len;
        if (isZeroWidthCp(cp)) continue;
        cols += 1;
    }
    if (open) try out.appendSlice(alloc, col_reset);
    return out.toOwnedSlice(alloc);
}

fn displayWidth(s: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i = ansiEnd(s, i);
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch 0xffff;
        i += len;
        if (!isZeroWidthCp(cp)) cols += 1;
    }
    return cols;
}

fn truncateWidth(s: []const u8, max_cols: usize) []const u8 {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len and cols < max_cols) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch 0xffff;
        i += len;
        if (isZeroWidthCp(cp)) continue;
        cols += 1;
    }
    return s[0..i];
}

/// isZeroWidthCp reports whether a codepoint occupies no display cell: the
/// variation selectors that pick a glyph's text/emoji presentation.
fn isZeroWidthCp(cp: u21) bool {
    return cp == 0xFE0E or cp == 0xFE0F;
}

// -- tests ---------------------------------------------------------------

const testing = std.testing;

fn testNode(state: model.State, op: []const u8, children: []const model.Node) model.Node {
    return .{
        .created_at = 1,
        .random = 0xdead_beef,
        .op = op,
        .state = state,
        .created_ms = 1000,
        .done_ms = if (model.isActiveState(state)) null else 1200,
        .input_cid = @as(u256, 0x1234_5678) << 224,
        .result_cid = if (model.isActiveState(state)) null else @as(u256, 0xaaaa_bbbb) << 224,
        .children = children,
    };
}

fn testTarget(state: model.State, wantfile: []const u8, n: u32, unit: bool, children: []const model.Node) model.Node {
    var node = testNode(state, "mvm.apply", children);
    node.label = wantfile;
    node.is_target = true;
    node.target_unit = unit;
    node.target_n = n;
    node.target_out = if (unit) "" else "unit \"out\"";
    return node;
}

fn snapshot(roots: []const model.Node) model.Snapshot {
    return .{ .started_ms = 0, .now_ms = 2000, .roots = roots };
}

test "a completed wantfile collapses to one header line" {
    var targets = [_]model.Node{testTarget(.ok, "build/widget.want", 0, true, &.{})};
    var roots = [_]model.Node{testNode(.running, "want.build", &targets)};
    const snap = snapshot(&roots);

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 20 });
    defer testing.allocator.free(text);

    try testing.expect(std.mem.indexOf(u8, text, "build/widget.want") != null);
    try testing.expect(std.mem.indexOf(u8, text, glyph_built) != null);
    try testing.expect(std.mem.indexOf(u8, text, "1") != null);
    // The target's own row (label "widget") is gone; only the header shows.
    try testing.expect(std.mem.indexOf(u8, text, "widget  ") == null);
}

test "a running wantfile shows target rows and only active jobs" {
    var kids = [_]model.Node{
        testNode(.ok, "download.file", &.{}),
        testNode(.running, "gcc.compile", &.{}),
    };
    var targets = [_]model.Node{testTarget(.running, "build/foo.want", 0, true, &kids)};
    var roots = [_]model.Node{testNode(.running, "want.build", &targets)};
    const snap = snapshot(&roots);

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 20 });
    defer testing.allocator.free(text);

    try testing.expect(std.mem.indexOf(u8, text, "build/foo.want") != null);
    // The active child shows with a short input hash; the completed child is
    // elided.
    try testing.expect(std.mem.indexOf(u8, text, "gcc.compile") != null);
    try testing.expect(std.mem.indexOf(u8, text, "download.file") == null);
    try testing.expect(std.mem.indexOf(u8, text, "in=@12345678") != null);
}

test "multi targets are labelled by target number" {
    var targets = [_]model.Node{
        testTarget(.running, "build/proto.wants", 1, false, &.{}),
        testTarget(.ok, "build/proto.wants", 0, false, &.{}),
    };
    var roots = [_]model.Node{testNode(.running, "want.build", &targets)};
    const snap = snapshot(&roots);

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 20 });
    defer testing.allocator.free(text);

    // The wantfile has active work, so all its targets keep rows, sorted by
    // target number.
    const idx0 = std.mem.indexOf(u8, text, "#0").?;
    const idx1 = std.mem.indexOf(u8, text, "#1").?;
    try testing.expect(idx0 < idx1);
}

test "completed sections sort alphabetically and before running ones" {
    const done_a = [_]model.Node{testTarget(.ok, "build/a.want", 0, true, &.{})};
    const done_z = [_]model.Node{testTarget(.ok, "build/z.want", 0, true, &.{})};
    const run_m = [_]model.Node{testTarget(.running, "build/m.want", 0, true, &.{})};
    var roots = [_]model.Node{testNode(.running, "want.build", &.{})};
    roots[0].children = &.{};
    // Build the root's children as one list.
    var kids = [_]model.Node{ done_a[0], done_z[0], run_m[0] };
    roots[0].children = &kids;
    const snap = snapshot(&roots);

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 20 });
    defer testing.allocator.free(text);

    const ia = std.mem.indexOf(u8, text, "build/a.want").?;
    const iz = std.mem.indexOf(u8, text, "build/z.want").?;
    const im = std.mem.indexOf(u8, text, "build/m.want").?;
    try testing.expect(ia < iz); // completed alphabetical
    try testing.expect(iz < im); // completed before running
}

test "failures roll into the section and status aggregates" {
    var targets = [_]model.Node{testTarget(.failed, "build/bad.want", 0, true, &.{})};
    var roots = [_]model.Node{testNode(.failed, "want.build", &targets)};
    const snap = snapshot(&roots);

    const text = try render(testing.allocator, &snap, .{ .width = 240, .max_lines = 20, .color = false });
    defer testing.allocator.free(text);

    try testing.expect(std.mem.indexOf(u8, text, glyph_failed) != null);
    try testing.expect(std.mem.indexOf(u8, text, "build/bad.want") != null);
}

test "every line fits the width and never cuts an escape" {
    var targets = [_]model.Node{testTarget(.running, "a/very-long-planning-file-name.want", 0, true, &.{})};
    var roots = [_]model.Node{testNode(.running, "want.build", &targets)};
    const snap = snapshot(&roots);

    inline for (.{ false, true }) |color| {
        const text = try render(testing.allocator, &snap, .{ .width = 40, .max_lines = 20, .color = color });
        defer testing.allocator.free(text);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            try testing.expect(displayWidth(line) <= 40);
            var i: usize = 0;
            while (std.mem.indexOfScalarPos(u8, line, i, 0x1b)) |esc| {
                const end = ansiEnd(line, esc);
                try testing.expect(end > esc + 1);
                try testing.expect(end <= line.len);
                i = end;
            }
        }
    }
}

test "section aggregates align to the longest path" {
    const short = testTarget(.ok, "a.want", 0, true, &.{});
    const long = testTarget(.ok, "a/very/long/path/name.want", 0, true, &.{});
    const kids = [_]model.Node{ short, long };
    var roots = [_]model.Node{testNode(.running, "want.build", &kids)};
    const snap = snapshot(&roots);

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 20 });
    defer testing.allocator.free(text);

    var it = std.mem.splitScalar(u8, text, '\n');
    _ = it.next(); // status bar
    var col: ?usize = null;
    while (it.next()) |line| {
        const idx = std.mem.indexOf(u8, line, glyph_built) orelse continue;
        const w = displayWidth(line[0..idx]);
        if (col) |c| try testing.expectEqual(c, w) else col = w;
    }
    try testing.expect(col != null);
}

test "target rows show elapsed, budget, and input hash" {
    var target = testTarget(.running, "build/foo.want", 0, true, &.{});
    target.budget = .{ .cpu = 9 * 1000000, .memory = 5 << 30, .timeout = 600 };
    var roots = [_]model.Node{testNode(.running, "want.build", &[_]model.Node{target})};
    const snap = snapshot(&roots);

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 20 });
    defer testing.allocator.free(text);

    try testing.expect(std.mem.indexOf(u8, text, "CPU=9M,MEM=5G,TO=600") != null);
    try testing.expect(std.mem.indexOf(u8, text, "in=@12345678") != null);
    // The wantfile header carries the section's running time.
    try testing.expect(std.mem.indexOf(u8, text, "[1.000s]") != null);
}
