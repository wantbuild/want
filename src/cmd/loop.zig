//! loop implements `want loop`: watch the current workspace with inotify and
//! print every filesystem change event until interrupted.
const std = @import("std");
const worktree = @import("worktree");

/// run mounts `dir` as a worktree, starts its watcher, and prints one line per
/// filesystem event. It returns when the watcher's queue closes.
pub fn run(io: std.Io, dir: std.Io.Dir, alloc: std.mem.Allocator) !void {
    const wt = try alloc.create(worktree.WorkTree);
    defer alloc.destroy(wt);
    wt.init(dir);
    defer wt.deinit(io);

    const watcher = try wt.watch(io, alloc);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    const w = &stdout_writer.interface;

    while (true) {
        const ev = watcher.next(io) catch |err| switch (err) {
            error.Closed => break,
            error.Canceled => return err,
        };
        try printEvent(w, ev);
        try w.flush();
    }
}

/// printEvent writes one event as
/// `<ACTIONS> <path> wd=<wd> cookie=<cookie> mask=<hex>`.
fn printEvent(w: *std.Io.Writer, ev: worktree.Event) !void {
    try writeActions(w, ev.mask);
    if (ev.path().len == 0) {
        try w.writeAll(" .");
    } else {
        try w.writeByte(' ');
        try w.writeAll(ev.path());
    }
    if (ev.truncated) try w.writeAll(" (truncated)");
    try w.print(" wd={d} cookie={d} mask=0x{x}\n", .{ ev.wd, ev.cookie, ev.mask });
}

/// writeActions renders the inotify mask's action bits as a `|`-joined list.
fn writeActions(w: *std.Io.Writer, mask: u32) !void {
    const IN = std.os.linux.IN;
    const actions = [_]struct { bit: u32, name: []const u8 }{
        .{ .bit = IN.CREATE, .name = "CREATE" },
        .{ .bit = IN.DELETE, .name = "DELETE" },
        .{ .bit = IN.MODIFY, .name = "MODIFY" },
        .{ .bit = IN.ATTRIB, .name = "ATTRIB" },
        .{ .bit = IN.CLOSE_WRITE, .name = "CLOSE_WRITE" },
        .{ .bit = IN.MOVED_FROM, .name = "MOVED_FROM" },
        .{ .bit = IN.MOVED_TO, .name = "MOVED_TO" },
        .{ .bit = IN.DELETE_SELF, .name = "DELETE_SELF" },
        .{ .bit = IN.MOVE_SELF, .name = "MOVE_SELF" },
        .{ .bit = IN.IGNORED, .name = "IGNORED" },
        .{ .bit = IN.Q_OVERFLOW, .name = "Q_OVERFLOW" },
        .{ .bit = IN.ISDIR, .name = "ISDIR" },
    };

    var any = false;
    for (actions) |action| {
        if (mask & action.bit == 0) continue;
        if (any) try w.writeByte('|');
        try w.writeAll(action.name);
        any = true;
    }
    if (!any) try w.writeAll("UNKNOWN");
}
