const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const Package = @import("package.zig");
const File = Package.File;

/// Position is a 1-based line/column location in a source file.
pub const Position = struct {
    line: u32,
    col: u32,
};

/// Diagnostic is a single error or warning produced while parsing or
/// compiling a source file. Locations are resolved to line/column positions in
/// one of the Diagnostics' source files. `beg`/`end` are transient raw byte
/// offsets used only while the parser/compiler resolves a location; renderers
/// never show them.
pub const Diagnostic = struct {
    /// msg is the error message.
    msg: []const u8,

    /// beg/end are unresolved byte offsets during compilation only.
    beg: u32 = 0,
    end: u32 = 0,

    /// file is an index into Diagnostics.files, or null when unlocated.
    file: ?u32 = null,
    line_beg: u32 = 0,
    col_beg: u32 = 0,
    line_end: u32 = 0,
    col_end: u32 = 0,
};

/// WireDiagnostic is the task-result form of a Diagnostic: no raw offsets.
pub const WireDiagnostic = struct {
    msg: []const u8,
    file: ?u32,
    line_beg: u32,
    col_beg: u32,
    line_end: u32,
    col_end: u32,
};

/// CompileFailure is the result.err payload of a failing spore compile task.
/// Each referenced source file appears once in `files`; diagnostics reference
/// it by index.
pub const CompileFailure = struct {
    code: []const u8,
    files: []const File,
    diagnostics: []const WireDiagnostic,
};

/// detail_max bounds a pending detail message: the formatted context an
/// error site attaches to an error it is about to return (e.g. which symbol
/// was undefined).
pub const detail_max = 192;

/// Detail is a pending error detail: the message an error site formatted for
/// `err` before returning it. errors.recordErr consumes it when the recorded
/// error matches, so the diagnostic carries the site's context instead of
/// the error's generic message. A detail whose error was swallowed (never
/// recorded) stays pending until the next setDetail overwrites it;
/// takeDetail only releases it to a matching error, so a stale detail never
/// decorates an unrelated diagnostic.
const Detail = struct {
    err: anyerror,
    msg: [detail_max]u8,
    len: usize,
};

/// RenderOptions controls how diagnostics are rendered.
pub const RenderOptions = struct {
    /// include_source controls whether the source excerpt and caret are shown.
    include_source: bool = true,
    /// fallback_file is used when a diagnostic has no file (for example a
    /// one-file script compiled under the empty name).
    fallback_file: ?[]const u8 = null,
};

/// Diagnostics collects the errors produced by a single parse or compile.
/// The caller owns it and frees it with `deinit`, so there is no ambiguity
/// about how to free the messages it owns.
pub const Diagnostics = struct {
    allocator: std.heap.ArenaAllocator,
    items: std.ArrayList(Diagnostic) = .empty,
    files: std.ArrayList(File) = .empty,
    detail: ?Detail = null,

    pub fn init(allocator: std.heap.ArenaAllocator) Diagnostics {
        return .{ .allocator = allocator };
    }

    /// gpa returns the allocation interface of the Diagnostics' arena: the
    /// messages are allocated in the arena and freed all at once by deinit.
    fn gpa(self: *Diagnostics) std.mem.Allocator {
        return self.allocator.allocator();
    }

    pub fn deinit(self: *Diagnostics) void {
        self.allocator.deinit();
    }

    pub fn count(self: *const Diagnostics) usize {
        return self.items.items.len;
    }

    /// addFile adds (or reuses) a source file in the diagnostics table and
    /// returns its index. The table is kept sorted by file name, so inserting
    /// a new file remaps any existing diagnostic that references a file at or
    /// after the insertion point. All copied data lives in the arena.
    pub fn addFile(self: *Diagnostics, name: []const u8, contents: []const u8) !u32 {
        for (self.files.items, 0..) |f, i| {
            if (std.mem.eql(u8, f.name, name) and std.mem.eql(u8, f.contents, contents)) {
                return @intCast(i);
            }
        }
        var newline_count: usize = 0;
        for (contents) |ch| {
            if (ch == '\n') newline_count += 1;
        }
        const owned_name = try self.gpa().dupe(u8, name);
        errdefer self.gpa().free(owned_name);
        const owned_contents = try self.gpa().dupe(u8, contents);
        errdefer self.gpa().free(owned_contents);
        const newlines = try self.gpa().alloc(u32, newline_count);
        var n: usize = 0;
        for (contents, 0..) |ch, off| {
            if (ch == '\n') {
                newlines[n] = @intCast(off);
                n += 1;
            }
        }
        var pos: usize = 0;
        while (pos < self.files.items.len and std.mem.order(u8, self.files.items[pos].name, name) != .gt) : (pos += 1) {}
        try self.files.insert(self.gpa(), pos, .{
            .name = owned_name,
            .newlines = newlines,
            .contents = owned_contents,
        });
        const idx: u32 = @intCast(pos);
        for (self.items.items) |*d| {
            if (d.file) |fi| {
                if (fi >= idx) d.file = fi + 1;
            }
        }
        return idx;
    }

    /// render renders every diagnostic into a single newline-separated string,
    /// owned by `allocator`. An empty diagnostics set renders to an empty
    /// slice. Rendering includes source excerpts when the source is available.
    pub fn render(self: *const Diagnostics, allocator: std.mem.Allocator) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        try self.renderTo(&aw.writer, .{});
        return aw.toOwnedSlice();
    }

    /// renderTo writes every diagnostic to `w`. Diagnostics are separated by a
    /// newline; no trailing newline is written.
    pub fn renderTo(self: *const Diagnostics, w: *std.Io.Writer, opts: RenderOptions) !void {
        for (self.items.items, 0..) |d, i| {
            if (i > 0) try w.writeByte('\n');
            try renderOne(w, self.files.items, d.msg, d.file, d.line_beg, d.col_beg, d.line_end, d.col_end, opts);
        }
    }

    /// append records a raw, not-yet-located diagnostic. The compiler resolves
    /// the offsets into a file index and line/column range before returning.
    pub fn append(self: *Diagnostics, msg: []const u8, beg: u32, end: u32) !void {
        const owned = try self.gpa().dupe(u8, msg);
        try self.items.append(self.gpa(), .{
            .msg = owned,
            .beg = beg,
            .end = end,
        });
    }

    /// appendUnlocated records a diagnostic with no source location.
    pub fn appendUnlocated(self: *Diagnostics, msg: []const u8) !void {
        try self.append(msg, 0, 0);
    }

    /// appendLocated records an already-located diagnostic.
    pub fn appendLocated(
        self: *Diagnostics,
        msg: []const u8,
        file: ?u32,
        line_beg: u32,
        col_beg: u32,
        line_end: u32,
        col_end: u32,
    ) !void {
        const owned = try self.gpa().dupe(u8, msg);
        try self.items.append(self.gpa(), .{
            .msg = owned,
            .file = file,
            .line_beg = line_beg,
            .col_beg = col_beg,
            .line_end = line_end,
            .col_end = col_end,
        });
    }

    /// setDetail attaches a formatted detail message to `e`, which the
    /// caller returns immediately after. Best effort: an oversized message
    /// is dropped and the error reports generically.
    pub fn setDetail(self: *Diagnostics, e: anyerror, comptime fmt: []const u8, args: anytype) void {
        var buf: [detail_max]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
        self.detail = .{ .err = e, .msg = undefined, .len = msg.len };
        @memcpy(self.detail.?.msg[0..msg.len], msg);
    }

    /// takeDetail returns (and clears) the pending detail when it describes
    /// `e`; null otherwise. The message is duplicated into the arena so it
    /// outlives the pending slot.
    pub fn takeDetail(self: *Diagnostics, e: anyerror) ?[]const u8 {
        const d = self.detail orelse return null;
        self.detail = null;
        if (d.err != e) return null;
        return self.gpa().dupe(u8, d.msg[0..d.len]) catch null;
    }
};

/// lineColAt converts a byte offset into a 1-based line/column pair in `buf`.
pub fn lineColAt(buf: []const u8, offset: usize) Position {
    const end = @min(offset, buf.len);
    var line: u32 = 1;
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < end) : (i += 1) {
        if (buf[i] == '\n') {
            line += 1;
            line_start = i + 1;
        }
    }
    return .{ .line = line, .col = @intCast(end - line_start + 1) };
}

/// renderParseDiagnostics renders parser diagnostics (which have line/column
/// positions resolved against a single source) to `w`.
pub fn renderParseDiagnostics(
    w: *std.Io.Writer,
    file_name: []const u8,
    source: []const u8,
    diags: []const Diagnostic,
    opts: RenderOptions,
) !void {
    const files = [_]File{.{ .name = file_name, .newlines = &.{}, .contents = source }};
    for (diags, 0..) |d, i| {
        if (i > 0) try w.writeByte('\n');
        try renderOne(w, &files, d.msg, if (d.file != null) d.file else 0, d.line_beg, d.col_beg, d.line_end, d.col_end, opts);
    }
}

/// Failure is the plain application-error shape carried by many task results:
/// a product of three strings.
const PlainFailure = struct {
    code: []const u8,
    message: []const u8,
    trace: []const u8,
};

/// renderTaskFailure renders a task's error payload in a human-readable form
/// and returns true when it recognizes the payload: a spore CompileFailure
/// (rendered as source diagnostics), a plain Failure (code and message), or a
/// string payload (such as a panic message). It never pretty-prints arbitrary
/// values; unrecognized payloads return false so the caller can report a
/// generic error.
pub fn renderTaskFailure(
    io: std.Io,
    allocator: std.mem.Allocator,
    ro: stores.RO,
    value: myc.AnyValue,
    w: *std.Io.Writer,
    opts: RenderOptions,
) !bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (zigcelium.unwrapAnyValue(CompileFailure, io, a, ro, value)) |cf| {
        if (cf.diagnostics.len == 0) {
            if (cf.code.len > 0) try w.writeAll(cf.code);
            return true;
        }
        for (cf.diagnostics, 0..) |d, i| {
            if (i > 0) try w.writeByte('\n');
            try renderOne(w, cf.files, d.msg, d.file, d.line_beg, d.col_beg, d.line_end, d.col_end, opts);
        }
        return true;
    } else |_| {}
    if (zigcelium.unwrapAnyValue(PlainFailure, io, a, ro, value)) |f| {
        if (f.code.len > 0 and f.message.len > 0) {
            try w.print("{s}: {s}", .{ f.code, f.message });
        } else if (f.message.len > 0) {
            try w.writeAll(f.message);
        } else if (f.code.len > 0) {
            try w.writeAll(f.code);
        } else {
            try w.writeAll("error");
        }
        return true;
    } else |_| {}
    if (zigcelium.unwrapAnyValue([]const u8, io, a, ro, value)) |msg| {
        try w.writeAll(msg);
        return true;
    } else |_| {}
    return false;
}

fn renderOne(
    w: *std.Io.Writer,
    files: []const File,
    msg: []const u8,
    file: ?u32,
    line_beg: u32,
    col_beg: u32,
    line_end: u32,
    col_end: u32,
    opts: RenderOptions,
) !void {
    var name: []const u8 = "";
    var contents: ?[]const u8 = null;
    if (file) |fi| {
        if (fi < files.len) {
            name = files[fi].name;
            contents = files[fi].contents;
        }
    }
    if (name.len == 0) name = opts.fallback_file orelse "<spore>";
    const located = line_beg != 0 and col_beg != 0;
    if (located) {
        const le = if (line_end != 0) line_end else line_beg;
        const ce = if (col_end != 0) col_end else col_beg;
        try w.print("{s}:{d}:{d}-{d}:{d}: {s}", .{ name, line_beg, col_beg, le, ce, msg });
    } else {
        try w.print("{s}: {s}", .{ name, msg });
        return;
    }
    if (!opts.include_source) return;
    const src = contents orelse return;
    const le = if (line_end != 0) line_end else line_beg;
    const last = @min(@max(le, line_beg), line_beg + 5);
    var line_no = line_beg;
    var first = true;
    var printed_any = false;
    try w.writeByte('\n');
    while (line_no <= last) : (line_no += 1) {
        const text = lineText(src, line_no) orelse break;
        if (!first) try w.writeByte('\n');
        first = false;
        try w.print("{d: >4} | {s}", .{ line_no, text });
        printed_any = true;
    }
    if (!printed_any) return;
    if (le > last) {
        try w.writeAll("\n     | ...");
    }
    if (line_beg == le) {
        const text = lineText(src, line_beg) orelse return;
        const end_col = if (col_end != 0) col_end else col_beg;
        const start = @min(col_beg, @as(u32, @intCast(text.len + 1)));
        const stop = @min(@max(end_col, start), @as(u32, @intCast(text.len + 1)));
        const caret_len = @max(@as(u32, 1), stop - start);
        try w.writeAll("\n     | ");
        var i: u32 = 1;
        while (i < start) : (i += 1) try w.writeByte(' ');
        var j: u32 = 0;
        while (j < caret_len) : (j += 1) try w.writeByte('^');
    }
}

/// lineText returns line `line_no` (1-based) of `src` without its newline or a
/// trailing carriage return, or null when the line does not exist.
fn lineText(src: []const u8, line_no: u32) ?[]const u8 {
    if (line_no == 0) return null;
    var current: u32 = 1;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= src.len) : (i += 1) {
        const at_end = i == src.len;
        if (at_end or src[i] == '\n') {
            if (current == line_no) {
                var end = i;
                if (end > start and src[end - 1] == '\r') end -= 1;
                return src[start..end];
            }
            if (at_end) return null;
            current += 1;
            start = i + 1;
        }
    }
    return null;
}
