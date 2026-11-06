//! Reporter owns the terminal for one build: it paints the live region on
//! stdout while the build runs, coordinates with the std.log lines written to
//! stderr, and erases its region when the build ends (success or failure) so
//! the emitted logs stay in scrollback.
//!
//! The tree lives in a bottom-anchored region drawn in place: each frame moves
//! the cursor up over the previous frame, clears each line, and rewrites it
//! (ninja-style). Log lines are emitted through `logBegin`/`logEnd`, which
//! erase the region first so a log always scrolls above the tree and the next
//! frame repaints below it.

const std = @import("std");
const sys = @import("sys");
const model = @import("model.zig");
const render = @import("render.zig");

/// Finish is kept for call-site clarity: the live region is erased when a
/// build ends whether it succeeded or failed, leaving the emitted failure
/// summaries and logs in the terminal's scrollback.
pub const Finish = enum {
    /// erase (success): the normal log summary and command output stay clean.
    ok,
    /// erase (failure): failure logs were already emitted above the region.
    failed,
};

const refresh_interval_ms = 100;

pub const Reporter = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    system: *sys.System,
    /// root is the build's root job (a want.build job): the whole build tree
    /// the reporter paints. The job is owned by the system's root-job cache
    /// and must outlive the reporter.
    root: *sys.Job,
    started_ms: i128,
    color: bool,
    /// lock serializes every write to the shared terminal: frames from the
    /// repaint fiber, and the erase/repaint around a log line.
    lock: std.Io.Mutex = .init,
    /// region_lines is how many lines the live region currently occupies; the
    /// cursor sits at the start of the line just below it.
    region_lines: usize = 0,
    spinner: usize = 0,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker: ?std.Io.Future(void) = null,
    finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// start allocates a reporter and starts its repaint fiber. The caller
    /// must stop it with finish (or deinit, which freezes).
    pub fn start(
        alloc: std.mem.Allocator,
        io: std.Io,
        system: *sys.System,
        root: *sys.Job,
        started_ms: i128,
        color: bool,
    ) !*Reporter {
        const self = try alloc.create(Reporter);
        errdefer alloc.destroy(self);
        self.* = .{
            .io = io,
            .alloc = alloc,
            .system = system,
            .root = root,
            .started_ms = started_ms,
            .color = color,
        };
        self.worker = std.Io.async(io, loop, .{self});
        return self;
    }

    /// finish stops the repaint fiber and erases the live region, leaving
    /// whatever was emitted above it in scrollback. Idempotent.
    pub fn finish(self: *Reporter, status: Finish) void {
        if (self.finished.swap(true, .acq_rel)) return;

        self.stop.store(true, .release);
        if (self.worker) |*worker| {
            _ = worker.cancel(self.io);
            worker.await(self.io);
            self.worker = null;
        }

        _ = status;
        self.erase();
    }

    /// deinit finishes (erasing the live region if the caller never finished)
    /// and frees the reporter. The root job it borrows is owned by the
    /// system's root-job cache.
    pub fn deinit(self: *Reporter) void {
        if (!self.finished.load(.acquire)) self.finish(.failed);
        self.alloc.destroy(self);
    }

    /// loop repaints the region every refresh interval until finish stops it.
    fn loop(self: *Reporter) void {
        while (!self.stop.load(.acquire)) {
            self.frame() catch {};
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(refresh_interval_ms), .awake) catch return;
        }
    }

    /// logBegin erases the live region so a std.log line can be written above
    /// it. The reporter lock stays held until logEnd (the logger must call
    /// both, in that order); the region repaints on the next frame.
    pub fn logBegin(self: *Reporter) void {
        self.lock.lockUncancelable(self.io);
        if (self.finished.load(.acquire) or self.region_lines == 0) return;
        var buf: [64]u8 = undefined;
        var fw = std.Io.File.Writer.init(.stdout(), self.io, &buf);
        fw.interface.print("\x1b[{d}A\x1b[0J", .{self.region_lines}) catch {};
        fw.interface.flush() catch {};
        self.region_lines = 0;
    }

    /// logEnd releases the reporter lock taken by logBegin.
    pub fn logEnd(self: *Reporter) void {
        self.lock.unlock(self.io);
    }

    /// eraseForSignal erases the live region from a signal handler. It uses
    /// only async-signal-safe primitives (a stack-formatted escape sequence
    /// and one write) and is best-effort: a signal that interrupts a frame
    /// mid-write can still leave the terminal dirty.
    pub fn eraseForSignal(self: *Reporter) void {
        const n = self.region_lines;
        if (n == 0) return;

        var buf: [48]u8 = undefined;
        var i: usize = 0;
        const pre = "\x1b[";
        @memcpy(buf[i .. i + pre.len], pre);
        i += pre.len;
        var digits: [20]u8 = undefined;
        var d: usize = 0;
        var v = n;
        while (v > 0) : (v /= 10) {
            digits[d] = @intCast('0' + (v % 10));
            d += 1;
        }
        while (d > 0) {
            d -= 1;
            buf[i] = digits[d];
            i += 1;
        }
        const post = "A\x1b[0J";
        @memcpy(buf[i .. i + post.len], post);
        i += post.len;

        _ = std.posix.system.write(std.posix.STDOUT_FILENO, buf[0..i].ptr, i);
        self.region_lines = 0;
    }

    /// frame takes one snapshot and repaints the region.
    fn frame(self: *Reporter) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        const snap = try model.buildSnapshot(a, self.system, &.{self.root}, self.started_ms);
        const size = terminalSize(self.io) catch TerminalSize{ .rows = 24, .cols = 80 };
        const width: usize = if (size.cols > 0) size.cols else 80;
        const rows: usize = if (size.rows > 0) size.rows else 24;

        // Cap at rows-1: the frame's trailing newline must never scroll the
        // terminal, or the cursor accounting breaks.
        const max_lines = @max(1, rows - 1);
        self.spinner +%= 1;
        const text = try render.render(a, &snap, .{
            .width = width,
            .max_lines = max_lines,
            .color = self.color,
            .spinner = self.spinner,
        });

        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        var buf: [4096]u8 = undefined;
        var fw = std.Io.File.Writer.init(.stdout(), self.io, &buf);
        const w = &fw.interface;

        if (self.region_lines > 0) try w.print("\x1b[{d}A", .{self.region_lines});
        var lines: usize = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            try w.writeAll("\x1b[2K");
            try w.writeAll(line);
            try w.writeByte('\n');
            lines += 1;
        }
        if (lines < self.region_lines) try w.writeAll("\x1b[0J");
        try w.flush();
        self.region_lines = lines;
    }

    /// erase clears the live region and leaves the cursor at its top, where
    /// the command's own output continues.
    fn erase(self: *Reporter) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.region_lines == 0) return;

        var buf: [64]u8 = undefined;
        var fw = std.Io.File.Writer.init(.stdout(), self.io, &buf);
        fw.interface.print("\x1b[{d}A\x1b[0J", .{self.region_lines}) catch {};
        fw.interface.flush() catch {};
        self.region_lines = 0;
    }
};

const TerminalSize = struct { rows: u16, cols: u16 };

/// terminalSize asks stdout for its window size.
fn terminalSize(io: std.Io) !TerminalSize {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const rc = (try io.operate(.{ .device_io_control = .{
        .file = std.Io.File.stdout(),
        .code = std.posix.T.IOCGWINSZ,
        .arg = &ws,
    } })).device_io_control;
    if (rc < 0 or ws.row == 0 or ws.col == 0) return error.TerminalSizeUnavailable;
    return .{ .rows = ws.row, .cols = ws.col };
}
