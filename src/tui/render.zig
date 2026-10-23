//! Pure rendering of a job-tree snapshot into the terminal frame: a fixed top
//! bar (build start time, OK/running/failed counters, elapsed) followed by one
//! indented line per job. A completed job's children are collapsed to the job's
//! own line unless a failure keeps them visible. No I/O, so the whole thing is
//! unit-testable.

const std = @import("std");
const model = @import("model.zig");
const sys = @import("sys");

/// Glyphs for the left margin state column. Every completed job shows the same
/// heavy check; the marker column immediately to its right says how the result
/// was obtained: a black right-pointing triangle when the job's op actually
/// ran, a flag when the value came from the task cache. Both markers are plain
/// text glyphs (U+25B8, U+26F3) that terminals draw with the cell-aligned text
/// font; emoji-presentation codepoints (e.g. U+1F528) render with the
/// color-emoji font, whose metrics do not match the tree's one-column margin.
/// The triangle replaces the U+27A4 arrowhead, whose glyph advances two cells
/// in some terminals. Pending and failed jobs leave the marker column blank. A
/// spawned job shows a dim ○ until it is started, and a job running while
/// parked in a claim (queuing) a Q until it is admitted.
const glyph_built = "▶ ";
const glyph_cached = "⏭ ";
const glyph_ok = "✔";
const glyph_failed = "✗";
const glyph_spawned = "○";
const glyph_queued = "Q";
const glyph_unavailable = "?";
const spinners = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

/// ANSI colors. Only emitted when Options.color is set; NO_COLOR handling is
/// the caller's job (the CLI). Orange is the xterm 256-color entry, since the
/// basic palette has no orange.
const col_dim = "\x1b[2m";
const col_reset = "\x1b[0m";
const col_green = "\x1b[32m";
const col_yellow = "\x1b[33m";
const col_orange = "\x1b[38;5;208m";
const col_bold_red = "\x1b[1;31m";

pub const Options = struct {
    width: usize = 80,
    max_lines: usize = 24,
    color: bool = false,
    /// spinner is the animation frame; the reporter increments it per paint.
    spinner: usize = 0,
};

/// render formats one frame: the top bar plus the tree, newline-separated with
/// no trailing newline. Every line fits `opts.width` display columns, and at
/// most `opts.max_lines` lines are produced. A job that has finished collapses
/// its descendants to its own line (with its state glyph); failed jobs are kept
/// even when the tree must be cut to fit.
pub fn render(alloc: std.mem.Allocator, snap: *const model.Snapshot, opts: Options) ![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;

    // One duration width for the whole frame, so the build's root line and
    // every job line have their bodies start in the same column.
    const dur_width = durationWidth(snap);

    try renderBar(&out, alloc, snap, opts, dur_width);
    const tree_budget = if (opts.max_lines > 0) opts.max_lines - 1 else 0;
    if (tree_budget > 0) try renderTree(&out, alloc, snap, opts, tree_budget, dur_width);
    return out.toOwnedSlice(alloc);
}

/// buildElapsedMs is the whole build's elapsed time: now minus the start time
/// the CLI captured when the build command began.
fn buildElapsedMs(snap: *const model.Snapshot) u64 {
    const ms = snap.now_ms - snap.started_ms;
    return if (ms <= 0) 0 else @intCast(ms);
}

/// renderBar draws the build's own line: the root of the tree, following the
/// same `{state}[time] body` pattern as every job. The body carries the start
/// time and the OK/running/failed counters.
fn renderBar(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, snap: *const model.Snapshot, opts: Options, dur_width: usize) !void {
    const counts = snap.counts();
    var bar = std.Io.Writer.Allocating.init(alloc);
    defer bar.deinit();

    var time_buf: [48]u8 = undefined;
    const started = formatUtcMs(&time_buf, snap.started_ms);
    var dur_buf: [24]u8 = undefined;
    const dur = formatDurationMs(&dur_buf, buildElapsedMs(snap));

    // The build is running until every job has finished; a failure freezes
    // the frame with the root marked failed. Spawned and queuing jobs count as
    // in flight, like running ones.
    const in_flight = counts.spawned + counts.queued + counts.running;
    const root_state: model.State = if (counts.failed > 0)
        .failed
    else if (in_flight > 0 or counts.total == 0)
        .running
    else
        .ok;

    // The build's own line has no built/cached marker; the blank marker column
    // to the right of its state glyph keeps the elapsed-time margins aligned
    // with every job's.
    if (opts.color) try bar.writer.writeAll(stateColor(root_state));
    try bar.writer.writeAll(stateGlyph(root_state, opts.spinner));
    if (opts.color) try bar.writer.writeAll(col_reset);
    try bar.writer.writeByte(' ');

    try bar.writer.writeByte('[');
    var pad = dur_width -| dur.len;
    while (pad > 0) : (pad -= 1) try bar.writer.writeByte(' ');
    try bar.writer.print("{s}s] ", .{dur});

    if (opts.color) try bar.writer.writeAll(col_dim);
    try bar.writer.writeAll("want build · started ");
    try bar.writer.writeAll(started);
    try bar.writer.writeAll(" · ");
    if (opts.color) try bar.writer.writeAll(col_reset);
    if (opts.color and counts.ok > 0) try bar.writer.writeAll(col_green);
    try bar.writer.print("OK: {d}", .{counts.ok});
    if (opts.color) try bar.writer.writeAll(col_reset);
    try bar.writer.writeAll(" · ");
    // run counts jobs still in flight: spawned, queuing, and running (they
    // are distinguished per line by the ○, the Q, and the spinner).
    if (opts.color and in_flight > 0) try bar.writer.writeAll(col_yellow);
    try bar.writer.print("run: {d}", .{in_flight});
    if (opts.color) try bar.writer.writeAll(col_reset);
    try bar.writer.writeAll(" · ");
    if (opts.color and counts.failed > 0) try bar.writer.writeAll(col_bold_red);
    try bar.writer.print("fail: {d}", .{counts.failed});
    if (opts.color) try bar.writer.writeAll(col_reset);

    // The build's own budget, so the root ceiling is visible even though the
    // root job's line is the bar rather than a tree node.
    try writeBudget(&bar.writer, snap.budget);

    const bar_line = try truncateAnsi(alloc, bar.written(), opts.width);
    defer alloc.free(bar_line);
    try appendLine(out, alloc, bar_line);
}

/// stateGlyph returns the left-margin glyph for a job state: a dim ○ before
/// the job is started, a Q while it is running but parked in a claim, a
/// spinner frame while it executes, a check or x once done.
fn stateGlyph(state: model.State, spinner: usize) []const u8 {
    return switch (state) {
        .spawned => glyph_spawned,
        .queued => glyph_queued,
        .running => spinners[spinner % spinners.len],
        .ok => glyph_ok,
        .failed => glyph_failed,
    };
}

/// stateColor returns the SGR sequence for a job state: dim while spawned,
/// orange while queuing, yellow while running, green once ok, bold red once
/// failed.
fn stateColor(state: model.State) []const u8 {
    return switch (state) {
        .spawned => col_dim,
        .queued => col_orange,
        .running => col_yellow,
        .ok => col_green,
        .failed => col_bold_red,
    };
}

/// Entry is one flattened tree node with the bookkeeping the render needs:
/// where it sits in the tree, whether a completed job above it collapsed it,
/// and whether a failure lies at or below it.
const Entry = struct {
    node: *const model.Node,
    depth: usize,
    parent: ?usize,
    sibling: usize,
    /// collapsed is set when a completed job sits above this entry. Collapsed
    /// entries are not rendered unless on_failure_path keeps them visible.
    collapsed: bool = false,
    on_failure_path: bool = false,
};

fn renderTree(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, snap: *const model.Snapshot, opts: Options, budget: usize, dur_width: usize) !void {
    var entries = std.ArrayListUnmanaged(Entry).empty;
    defer entries.deinit(alloc);
    for (snap.roots, 0..) |*root, i| {
        try flatten(&entries, alloc, root, 0, null, i, false);
    }
    if (entries.items.len == 0) return;

    // A failure keeps itself and its ancestors rendered even when the tree
    // does not fit, so a red x can never scroll out of the visible frame.
    for (entries.items) |*entry| {
        if (entry.node.state != .failed) continue;
        entry.on_failure_path = true;
        var parent = entry.parent;
        while (parent) |p| {
            if (entries.items[p].on_failure_path) break;
            entries.items[p].on_failure_path = true;
            parent = entries.items[p].parent;
        }
    }

    // A completed job collapses its descendants: they are rendered only when
    // they are on a failure path, so a collapsed subtree can never hide a
    // failure.
    const visible = try alloc.alloc(bool, entries.items.len);
    defer alloc.free(visible);
    var visible_count: usize = 0;
    for (entries.items, 0..) |entry, i| {
        visible[i] = entry.on_failure_path or !entry.collapsed;
        if (visible[i]) visible_count += 1;
    }

    const rendered = try alloc.alloc(bool, entries.items.len);
    defer alloc.free(rendered);
    @memset(rendered, false);
    var selected: usize = 0;

    // Reserve a line for the "… +N more" summary when the visible tree must
    // be cut. Collapsed entries do not count towards the budget: they are
    // hidden, not cut.
    const fits = visible_count <= budget;
    const cap = if (fits) budget else if (budget >= 2) budget - 1 else budget;

    // Failures win the first slots (their ancestors follow as context), then
    // the rest of the visible tree fills the remaining slots in DFS order.
    for (entries.items, 0..) |entry, i| {
        if (selected >= cap) break;
        if (entry.node.state != .failed) continue;
        rendered[i] = true;
        selected += 1;
    }
    for (entries.items, 0..) |entry, i| {
        if (selected >= cap) break;
        if (!entry.on_failure_path or rendered[i]) continue;
        rendered[i] = true;
        selected += 1;
    }
    for (entries.items, 0..) |_, i| {
        if (selected >= cap) break;
        if (!visible[i] or rendered[i]) continue;
        rendered[i] = true;
        selected += 1;
    }

    // next_sibling[i] is the index of the next rendered sibling of entry i,
    // which decides whether it draws a `├─` or a `└─` connector.
    const next_sibling = try alloc.alloc(?usize, entries.items.len);
    defer alloc.free(next_sibling);
    @memset(next_sibling, null);
    {
        var last_for_parent = std.AutoHashMapUnmanaged(usize, usize){};
        defer last_for_parent.deinit(alloc);
        var i = entries.items.len;
        while (i > 0) {
            i -= 1;
            if (!rendered[i]) continue;
            const parent_key = entries.items[i].parent orelse entries.items.len; // roots share a synthetic parent
            if (last_for_parent.get(parent_key)) |later| next_sibling[i] = later;
            try last_for_parent.put(alloc, parent_key, i);
        }
    }

    const stack = try alloc.alloc(bool, countDepth(entries.items) + 1);
    defer alloc.free(stack);
    @memset(stack, false);

    for (entries.items, 0..) |entry, i| {
        if (!rendered[i]) continue;

        var prefix = std.ArrayListUnmanaged(u8).empty;
        defer prefix.deinit(alloc);
        if (entry.depth > 0) {
            var a: usize = 1;
            while (a < entry.depth) : (a += 1) {
                try prefix.appendSlice(alloc, if (stack[a]) "│  " else "   ");
            }
            try prefix.appendSlice(alloc, if (next_sibling[i] != null) "├─ " else "└─ ");
        }
        stack[entry.depth] = next_sibling[i] != null;

        try appendNodeLine(out, alloc, entry.node, prefix.items, snap.now_ms, dur_width, opts);
    }

    if (visible_count > selected and selected < budget) {
        var summary: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&summary, "… +{d} more job(s), {d} failed", .{
            visible_count - selected,
            countHiddenFailures(entries.items, rendered),
        }) catch "…";
        try appendLine(out, alloc, truncateWidth(text, opts.width));
    }
}

fn countDepth(entries: []const Entry) usize {
    var max_depth: usize = 0;
    for (entries) |entry| max_depth = @max(max_depth, entry.depth);
    return max_depth;
}

fn countHiddenFailures(entries: []const Entry, rendered: []const bool) usize {
    var n: usize = 0;
    for (entries, 0..) |entry, i| {
        if (!rendered[i] and entry.node.state == .failed) n += 1;
    }
    return n;
}

fn flatten(
    entries: *std.ArrayListUnmanaged(Entry),
    alloc: std.mem.Allocator,
    node: *const model.Node,
    depth: usize,
    parent: ?usize,
    sibling: usize,
    under_complete: bool,
) !void {
    try entries.append(alloc, .{
        .node = node,
        .depth = depth,
        .parent = parent,
        .sibling = sibling,
        .collapsed = under_complete,
    });
    const self_idx = entries.items.len - 1;
    // A finished job keeps its own line but collapses its descendants: they
    // stay in the entry list (for failure-path marking and hidden-job
    // accounting) but are not rendered. Queuing and running jobs stay open.
    const children_under_complete = under_complete or !node.isActive();
    for (node.children, 0..) |*child, i| {
        try flatten(entries, alloc, child, depth + 1, self_idx, i, children_under_complete);
    }
}

fn appendNodeLine(
    out: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    node: *const model.Node,
    prefix: []const u8,
    now_ms: i128,
    dur_width: usize,
    opts: Options,
) !void {
    var rest = std.Io.Writer.Allocating.init(alloc);
    defer rest.deinit();

    try rest.writer.writeAll(node.op);
    try writeBudget(&rest.writer, node.budget);
    if (node.transfer) |transfer| {
        try rest.writer.writeAll("  ");
        try writeTransfer(&rest.writer, transfer, now_ms);
    }
    if (node.label.len > 0 and !std.mem.eql(u8, node.label, node.op)) {
        try rest.writer.print("  {s}", .{node.label});
    }
    try rest.writer.print("  job={x:0>8}", .{@as(u32, @truncate(node.random))});
    var ref_buf: [64]u8 = undefined;
    try rest.writer.print("  in={s}", .{formatRef(&ref_buf, node.input_cid)});
    if (node.result_cid) |cid| {
        var rbuf: [64]u8 = undefined;
        try rest.writer.print("  out={s}", .{formatRef(&rbuf, cid)});
    }
    if (node.is_target) {
        // A target root: describe what the plan says it writes and reads.
        try rest.writer.print("  [{s}]", .{if (node.target_unit) "unit" else "multi"});
        if (node.target_root.len > 0) try rest.writer.print("  root \"{s}\"", .{node.target_root});
        if (node.target_out.len > 0) try rest.writer.print("  writes {s}", .{node.target_out});
        if (node.target_in.len > 0) try rest.writer.print("  reads {s}", .{node.target_in});
    }
    if (node.children.len > 0) {
        try rest.writer.print("  ({d} children)", .{node.children.len});
    }

    // The marker column says how a completed job got its result — the triangle
    // when its op ran, the flag when the task cache served it — and stays
    // blank for every other state so the elapsed-time margins line up.
    const marker = switch (node.state) {
        .ok => if (node.computed_by != null) glyph_cached else glyph_built,
        else => " ",
    };
    const glyph = stateGlyph(node.state, opts.spinner);

    // The left margin is the state glyph, the built/cached marker, and the
    // job's elapsed time in brackets: a completed job's check followed by the
    // triangle or flag, a blank column otherwise, a dim ○ before the job is
    // started, a Q while it runs parked in a claim, a spinner while it
    // executes, and the duration either way. The number is right-aligned to
    // the widest duration in the frame so the bodies line up.
    var dur_buf: [24]u8 = undefined;
    const dur = formatDurationMs(&dur_buf, node.elapsedMs(now_ms));
    var margin_buf: [64]u8 = undefined;
    var mi: usize = 0;
    margin_buf[mi] = '[';
    mi += 1;
    var pad = dur_width -| dur.len;
    while (pad > 0) : (pad -= 1) {
        margin_buf[mi] = ' ';
        mi += 1;
    }
    @memcpy(margin_buf[mi..][0..dur.len], dur);
    mi += dur.len;
    margin_buf[mi] = 's';
    mi += 1;
    margin_buf[mi] = ']';
    mi += 1;
    const margin = margin_buf[0..mi];

    // Width: prefix + glyph + marker + margin + space + the rest, truncated to
    // the terminal. The prefix and margin are plain text, and `rest` is
    // truncated before any color codes are added, so a cut can never land
    // inside an escape sequence.
    const prefix_trunc = truncateWidth(prefix, opts.width -| 2);
    const fixed_w = displayWidth(prefix_trunc) + displayWidth(marker) + 1 + margin.len + 1;
    const avail = opts.width -| fixed_w;
    const rest_trunc = truncateWidth(rest.written(), avail);

    var line = std.ArrayListUnmanaged(u8).empty;
    defer line.deinit(alloc);
    try line.appendSlice(alloc, prefix_trunc);
    if (opts.color) try line.appendSlice(alloc, stateColor(node.state));
    try line.appendSlice(alloc, glyph);
    if (opts.color) try line.appendSlice(alloc, col_reset);
    try line.appendSlice(alloc, marker);
    try line.appendSlice(alloc, margin);
    try line.append(alloc, ' ');
    try line.appendSlice(alloc, rest_trunc);

    try appendLine(out, alloc, line.items);
}

/// writeBudget renders a resource ceiling compactly so a per-job budget fits
/// in a narrow tree line: `CPU=<µs/s>,MEM=<bytes>,TO=<seconds>`. CPU is shown
/// in microseconds per second (one core is 1M), memory in bytes; each is
/// scaled by a single-letter magnitude suffix (`1M`, `12M`, `5.7G`).
fn writeBudget(w: *std.Io.Writer, budget: sys.Cost) !void {
    var cpu_buf: [16]u8 = undefined;
    var mem_buf: [16]u8 = undefined;
    try w.print("  CPU={s},MEM={s},TO={d}", .{
        formatMagnitude(&cpu_buf, budget.cpu, 1000),
        formatMagnitude(&mem_buf, budget.memory, 1024),
        budget.timeout,
    });
}

/// formatMagnitude renders `n` scaled by `base` with a single-letter suffix
/// (K/M/G/T/P) and at most one decimal place: `1G`, `12M`, `5.7G`, `812`.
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

/// writeTransfer renders a download job's live progress: the bytes received
/// so far (and the expected total, when known), plus the average rate since
/// the transfer started. The rate is omitted until there is progress to
/// average.
fn writeTransfer(w: *std.Io.Writer, transfer: model.Transfer, now_ms: i128) !void {
    var done_buf: [24]u8 = undefined;
    const done = formatBytes(&done_buf, transfer.done);
    if (transfer.total > 0) {
        var total_buf: [24]u8 = undefined;
        const total = formatBytes(&total_buf, transfer.total);
        try w.print("{s}/{s}", .{ done, total });
    } else {
        try w.writeAll(done);
    }
    if (transfer.done == 0 or transfer.started_ms <= 0 or now_ms <= transfer.started_ms) return;
    const elapsed_ms: u64 = @intCast(now_ms - transfer.started_ms);
    if (elapsed_ms == 0) return;
    var rate_buf: [24]u8 = undefined;
    const rate = formatBytes(&rate_buf, transfer.done * std.time.ms_per_s / elapsed_ms);
    try w.print("  {s}/s", .{rate});
}

/// formatBytes renders a byte count in binary units: whole bytes below 1 KiB,
/// one decimal from KiB up ("812 B", "1.5 MiB", "2.0 GiB").
fn formatBytes(buf: []u8, n: u64) []const u8 {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB", "PiB" };
    if (n < 1024) return std.fmt.bufPrint(buf, "{d} B", .{n}) catch "?";
    var value: f64 = @floatFromInt(n);
    var unit: usize = 0;
    while (value >= 1024 and unit + 1 < units.len) : (unit += 1) value /= 1024;
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ value, units[unit] }) catch "?";
}

fn appendLine(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, line: []const u8) !void {
    if (out.items.len > 0) try out.append(alloc, '\n');
    try out.appendSlice(alloc, line);
}

/// formatRef renders the short form of a content ID: `@` plus its first 8 hex
/// digits.
fn formatRef(buf: []u8, cid: u256) []const u8 {
    var full: [64]u8 = undefined;
    const hex = std.fmt.bufPrint(&full, "{x:0>64}", .{cid}) catch return "@?";
    return std.fmt.bufPrint(buf, "@{s}", .{hex[0..8]}) catch "@?";
}

/// formatUtcMs renders a wall-clock millisecond timestamp as
/// `YYYY-MM-DD HH:MM:SSZ` (UTC; the std epoch has no timezone database).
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

/// formatDurationMs renders a duration for a left margin: seconds with
/// millisecond precision (`1.200`, `30.001`, `0.041`). The margin adds the `s`
/// suffix.
fn formatDurationMs(buf: []u8, ms: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{d}.{d:0>3}", .{ ms / 1000, ms % 1000 }) catch "?";
}

/// durationWidth returns the formatted width of the longest duration in the
/// frame — the build's own elapsed time and every job's (at least `1.200`'s 5
/// columns) — so the bodies of every line start in the same column.
fn durationWidth(snap: *const model.Snapshot) usize {
    var root_buf: [24]u8 = undefined;
    var width: usize = formatDurationMs(&root_buf, buildElapsedMs(snap)).len;
    width = @max(width, 5);
    for (snap.roots) |*root| width = @max(width, nodeDurationWidth(root, snap.now_ms));
    return width;
}

fn nodeDurationWidth(node: *const model.Node, now_ms: i128) usize {
    var buf: [24]u8 = undefined;
    var width: usize = formatDurationMs(&buf, node.elapsedMs(now_ms)).len;
    for (node.children) |*child| width = @max(width, nodeDurationWidth(child, now_ms));
    return width;
}

/// ansiEnd returns the index just past the escape sequence starting at `i`
/// (`ESC [ ... final`); ordinary bytes return i + 1.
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

/// truncateAnsi cuts a line that may contain SGR color sequences to
/// `max_cols` display columns. Sequences are copied whole and count as zero
/// columns; if the cut leaves a color open, a reset is appended.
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
        try out.appendSlice(alloc, s[i .. i + len]);
        i += len;
        cols += 1;
    }
    if (open) try out.appendSlice(alloc, col_reset);
    return out.toOwnedSlice(alloc);
}

/// displayWidth counts display columns as UTF-8 codepoints, ignoring ANSI
/// escape sequences; every glyph this renderer emits is single-width.
fn displayWidth(s: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i = ansiEnd(s, i);
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += @min(len, s.len - i);
        cols += 1;
    }
    return cols;
}

/// truncateWidth cuts `s` to at most `max_cols` display columns, never
/// splitting a codepoint.
fn truncateWidth(s: []const u8, max_cols: usize) []const u8 {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len and cols < max_cols) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + len > s.len) break;
        i += len;
        cols += 1;
    }
    return s[0..i];
}

// -- tests ---------------------------------------------------------------

const testing = std.testing;

fn testLeaf(state: model.State, op: []const u8) model.Node {
    return .{
        .created_at = 1,
        .random = 0xdead_beef,
        .op = op,
        .state = state,
        .created_ms = 1000,
        .done_ms = if (state == .spawned or state == .queued or state == .running) null else 1200,
        .input_cid = 0x1234_5678_9abc_def0,
        .result_cid = if (state == .spawned or state == .queued or state == .running) null else 0xaaaa_bbbb_cccc_dddd,
    };
}

test "render draws the build root line with the counters and start time" {
    var roots = [_]model.Node{ testLeaf(.ok, "want.plan"), testLeaf(.failed, "mvm.apply") };
    const snap = model.Snapshot{ .started_ms = 1_000_000, .now_ms = 3_600_000, .roots = &roots };

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 10 });
    defer testing.allocator.free(text);

    // The build itself is the root line: failed glyph, total duration in the
    // left margin, then the start time and counters.
    try testing.expect(std.mem.indexOf(u8, text, "✗ [2600.000s] want build · started 1970-01-01 00:16:40Z") != null);
    try testing.expect(std.mem.indexOf(u8, text, "OK: 1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "run: 0") != null);
    try testing.expect(std.mem.indexOf(u8, text, "fail: 1") != null);
    // Both jobs have a line (failed roots stay rendered).
    try testing.expect(std.mem.indexOf(u8, text, "want.plan") != null);
    try testing.expect(std.mem.indexOf(u8, text, "mvm.apply") != null);
}

test "render draws the build root with a spinner while it runs" {
    var roots = [_]model.Node{testLeaf(.running, "want.plan")};
    const snap = model.Snapshot{ .started_ms = 0, .now_ms = 1000, .roots = &roots };

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 10 });
    defer testing.allocator.free(text);

    try testing.expect(std.mem.startsWith(u8, text, "⠋ [1.000s] want build · started 1970-01-01 00:00:00Z"));
}

test "render draws spawned, queued, and running jobs with their state glyphs" {
    var roots = [_]model.Node{ testLeaf(.spawned, "want.init"), testLeaf(.queued, "want.plan"), testLeaf(.running, "mvm.apply") };
    const snap = model.Snapshot{ .started_ms = 0, .now_ms = 1400, .roots = &roots };

    // Spawned, queued, and running jobs all count as in flight in the bar,
    // and each leaves the built/cached marker column blank.
    const plain = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 10 });
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "○ [0.400s] want.init") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "Q [0.400s] want.plan") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "⠋ [0.400s] mvm.apply") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "run: 3") != null);

    // The ○ is dim, the Q orange (xterm 256-color 208), the spinner yellow.
    const colored = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 10, .color = true });
    defer testing.allocator.free(colored);
    try testing.expect(std.mem.indexOf(u8, colored, "\x1b[2m○") != null);
    try testing.expect(std.mem.indexOf(u8, colored, "\x1b[38;5;208mQ") != null);
    try testing.expect(std.mem.indexOf(u8, colored, "\x1b[33m⠋") != null);
}

test "render keeps failures visible when the tree is capped" {
    var kids = [_]model.Node{
        testLeaf(.ok, "child-a"),
        testLeaf(.ok, "child-b"),
        testLeaf(.failed, "child-c"),
    };
    var roots = [_]model.Node{testLeaf(.running, "root")};
    roots[0].children = &kids;
    const snap = model.Snapshot{ .started_ms = 0, .now_ms = 2000, .roots = &roots };

    // Budget of 3 lines: bar + two tree lines + summary. The failure must be
    // one of them even though it is last in DFS order.
    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 3 });
    defer testing.allocator.free(text);

    try testing.expect(std.mem.indexOf(u8, text, "child-c") != null);
    // The failure wins the only tree slot, ahead of the earlier siblings.
    try testing.expect(std.mem.indexOf(u8, text, "child-a") == null);
    try testing.expect(std.mem.indexOf(u8, text, "more job(s)") != null);
}

test "render collapses a finished subtree while the build still runs" {
    var grandkids = [_]model.Node{testLeaf(.ok, "grand-a")};
    var kids = [_]model.Node{ testLeaf(.ok, "child-a"), testLeaf(.running, "child-b") };
    kids[0].children = &grandkids;
    var roots = [_]model.Node{testLeaf(.running, "root")};
    roots[0].children = &kids;
    const snap = model.Snapshot{ .started_ms = 0, .now_ms = 2000, .roots = &roots };

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 10 });
    defer testing.allocator.free(text);

    // The running job and its children show; the finished child keeps its
    // line but its own finished child is collapsed.
    try testing.expect(std.mem.indexOf(u8, text, "root") != null);
    try testing.expect(std.mem.indexOf(u8, text, "child-a") != null);
    try testing.expect(std.mem.indexOf(u8, text, "child-b") != null);
    try testing.expect(std.mem.indexOf(u8, text, "grand-a") == null);
}

test "render keeps a failure visible under a completed ancestor" {
    var grandkids = [_]model.Node{testLeaf(.ok, "grand-a")};
    var kids = [_]model.Node{ testLeaf(.ok, "child-a"), testLeaf(.failed, "child-b") };
    kids[1].children = &grandkids;
    var roots = [_]model.Node{testLeaf(.ok, "root")};
    roots[0].children = &kids;
    const snap = model.Snapshot{ .started_ms = 0, .now_ms = 2000, .roots = &roots };

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 10 });
    defer testing.allocator.free(text);

    // The failed chain stays rendered (root → child-b); child-b's own
    // finished child collapses, and the finished sibling stays hidden.
    try testing.expect(std.mem.indexOf(u8, text, "root") != null);
    try testing.expect(std.mem.indexOf(u8, text, "child-b") != null);
    try testing.expect(std.mem.indexOf(u8, text, "child-a") == null);
    try testing.expect(std.mem.indexOf(u8, text, "grand-a") == null);
}

test "render truncates lines to the requested width" {
    var roots = [_]model.Node{testLeaf(.ok, "a-very-long-operation-name-that-will-not-fit")};
    const snap = model.Snapshot{ .started_ms = 0, .now_ms = 2000, .roots = &roots };

    inline for (.{ false, true }) |color| {
        const text = try render(testing.allocator, &snap, .{ .width = 40, .max_lines = 10, .color = color });
        defer testing.allocator.free(text);

        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            try testing.expect(displayWidth(line) <= 40);
            // Every escape sequence is complete: never cut mid-code, and
            // never leave a color open at end of line.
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

test "render shows a build step's planning file and target specs" {
    var roots = [_]model.Node{testLeaf(.running, "mvm.apply")};
    roots[0].label = "build/zig-pkg.want";
    roots[0].is_target = true;
    roots[0].target_unit = true;
    roots[0].target_root = "build";
    roots[0].target_out = "unit \"zig-pkg\"";
    roots[0].target_in = "prefix \"src\"";
    const snap = model.Snapshot{ .started_ms = 0, .now_ms = 2000, .roots = &roots };

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 10 });
    defer testing.allocator.free(text);

    try testing.expect(std.mem.indexOf(u8, text, "mvm.apply  CPU=0,MEM=0,TO=0  build/zig-pkg.want") != null);
    try testing.expect(std.mem.indexOf(u8, text, "[unit]") != null);
    try testing.expect(std.mem.indexOf(u8, text, "root \"build\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "writes unit \"zig-pkg\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "reads prefix \"src\"") != null);
}

test "render shows a labelled non-target without target specs" {
    // A sub-build job carries a label (its module's WANT) but runs no target:
    // it must not grow a "[multi]" tail.
    var roots = [_]model.Node{testLeaf(.running, "want.build")};
    roots[0].label = "vendor/foo/WANT";
    const snap = model.Snapshot{ .started_ms = 0, .now_ms = 2000, .roots = &roots };

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 10 });
    defer testing.allocator.free(text);

    try testing.expect(std.mem.indexOf(u8, text, "want.build  CPU=0,MEM=0,TO=0  vendor/foo/WANT") != null);
    try testing.expect(std.mem.indexOf(u8, text, "[multi]") == null);
    try testing.expect(std.mem.indexOf(u8, text, "[unit]") == null);
}

test "render shows download progress and its average rate" {
    var roots = [_]model.Node{testLeaf(.running, "download.file")};
    roots[0].transfer = .{ .total = 2 * 1024 * 1024, .done = 1024 * 1024, .started_ms = 1000 };
    const snap = model.Snapshot{ .started_ms = 0, .now_ms = 3000, .roots = &roots };

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 10 });
    defer testing.allocator.free(text);

    // 1 MiB in 2s averages 512 KiB/s.
    try testing.expect(std.mem.indexOf(u8, text, "download.file  CPU=0,MEM=0,TO=0  1.0 MiB/2.0 MiB  512.0 KiB/s") != null);
}

test "render shows received bytes when the total is unknown" {
    var roots = [_]model.Node{testLeaf(.running, "download.tree")};
    roots[0].transfer = .{ .total = 0, .done = 812, .started_ms = 0 };
    const snap = model.Snapshot{ .started_ms = 0, .now_ms = 3000, .roots = &roots };

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 10 });
    defer testing.allocator.free(text);

    // No total and no start time: just the bytes received.
    try testing.expect(std.mem.indexOf(u8, text, "download.tree  CPU=0,MEM=0,TO=0  812 B") != null);
    try testing.expect(std.mem.indexOf(u8, text, "/s") == null);
}

test "render shows the packed budget on the build bar and each job" {
    var roots = [_]model.Node{testLeaf(.running, "mvm.apply")};
    roots[0].budget = .{
        .memory = 5 * 1024 * 1024 * 1024,
        .cpu = 9 * sys.cpu_per_core,
        .timeout = 600,
    };
    const snap = model.Snapshot{
        .started_ms = 0,
        .now_ms = 2000,
        .roots = &roots,
        .budget = roots[0].budget,
    };

    const text = try render(testing.allocator, &snap, .{ .width = 200, .max_lines = 10 });
    defer testing.allocator.free(text);

    var lines = std.mem.splitScalar(u8, text, '\n');
    const bar = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, bar, "CPU=9M,MEM=5G,TO=600") != null);
    const job = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, job, "CPU=9M,MEM=5G,TO=600") != null);
}

test "formatMagnitude compacts counts with a suffix" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("812", formatMagnitude(&buf, 812, 1024));
    try testing.expectEqualStrings("1K", formatMagnitude(&buf, 1024, 1024));
    try testing.expectEqualStrings("1.5K", formatMagnitude(&buf, 1536, 1024));
    try testing.expectEqualStrings("1G", formatMagnitude(&buf, 1_000_000_000, 1000));
    try testing.expectEqualStrings("12G", formatMagnitude(&buf, 12_000_000_000, 1000));
    try testing.expectEqualStrings("5.7G", formatMagnitude(&buf, 6_120_617_164, 1024));
}

test "formatBytes renders binary units" {
    var buf: [24]u8 = undefined;
    try testing.expectEqualStrings("0 B", formatBytes(&buf, 0));
    try testing.expectEqualStrings("812 B", formatBytes(&buf, 812));
    try testing.expectEqualStrings("1.0 KiB", formatBytes(&buf, 1024));
    try testing.expectEqualStrings("1.5 MiB", formatBytes(&buf, 1024 * 1024 * 3 / 2));
    try testing.expectEqualStrings("2.0 GiB", formatBytes(&buf, 2 * 1024 * 1024 * 1024));
}

test "render omits ANSI codes when color is disabled" {
    var roots = [_]model.Node{testLeaf(.failed, "mvm.apply")};
    const snap = model.Snapshot{ .started_ms = 0, .now_ms = 2000, .roots = &roots };

    const plain = try render(testing.allocator, &snap, .{ .width = 120, .max_lines = 10, .color = false });
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOfScalar(u8, plain, 0x1b) == null);
    // A failed job leaves the built/cached marker column blank.
    try testing.expect(std.mem.indexOf(u8, plain, "✗ [0.200s] mvm.apply") != null);

    const colored = try render(testing.allocator, &snap, .{ .width = 120, .max_lines = 10, .color = true });
    defer testing.allocator.free(colored);
    try testing.expect(std.mem.indexOfScalar(u8, colored, 0x1b) != null);
    try testing.expect(std.mem.indexOf(u8, colored, glyph_failed) != null);
}
