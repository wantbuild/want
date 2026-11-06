//! joblogs.zig renders job log streams for the CLI: `want logs` and the build
//! command's failure reporting both walk a job subtree and print one header
//! per job and one name line per non-empty stream (see printSubtree/printJob).
const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");

/// printSubtree prints the log streams of `job` and every descendant that has
/// any, depth-first. `logname` restricts the output to that one stream when
/// set.
pub fn printSubtree(io: std.Io, alloc: std.mem.Allocator, job: *sys.Job, logname: ?[]const u8, w: *std.Io.Writer) !void {
    try printJob(io, alloc, job, logname, w);

    // Snapshot the children list under the lock; the list grows while
    // descendants run, but callers read a quiescent tree (a finished build or
    // an explicitly requested subtree), so a copy is enough.
    job.children_lock.lockUncancelable(io);
    const ch = job.children;
    const n = if (ch) |c| c.jobs.items.len else 0;
    const kids = try alloc.alloc(*sys.Job, n);
    if (ch) |c| @memcpy(kids, c.jobs.items);
    job.children_lock.unlock(io);

    for (kids) |kid| try printSubtree(io, alloc, kid, logname, w);
}

/// printJob prints a job's non-empty log streams under a header naming the
/// job. The header waits until a stream turns out to have bytes, so a job with
/// only empty logs prints nothing. Streams are read positionally in chunks, so
/// an arbitrarily large log costs no memory beyond the chunk. When `logname`
/// is set, only that stream is considered.
pub fn printJob(io: std.Io, alloc: std.mem.Allocator, job: *sys.Job, logname: ?[]const u8, w: *std.Io.Writer) !void {
    // With a name, the list is a borrowed one-element slice; without one,
    // logNames returns an owned list that must be freed per element.
    var one: [1][]const u8 = undefined;
    var names: []const []const u8 = undefined;
    var owned = false;
    if (logname) |name| {
        one[0] = name;
        names = &one;
    } else {
        names = job.logNames(alloc) catch return;
        owned = true;
    }
    defer if (owned) {
        for (names) |name| alloc.free(name);
        alloc.free(names);
    };
    if (names.len == 0) return;

    const info = job.info();
    // The random half is unique per job within a subtree, so its low 32 bits
    // name the row compactly; the input hash ties the failure to the work it
    // was computing.
    const short_id: u32 = @truncate(job.fqid.random);
    var cid_buf: [64]u8 = undefined;
    const cid_hex = std.fmt.bufPrint(&cid_buf, "{x:0>64}", .{info.task.input.ref.cid}) catch "?";
    var header_written = false;

    for (names) |name| {
        // Flush the in-memory writer so the job's last lines are on disk.
        _ = job.flushLog(name);
        const reader = job.openLogReader(name) orelse continue;

        var chunk: [4096]u8 = undefined;
        var offset: u64 = 0;
        var wrote = false;
        var last: u8 = '\n';
        while (true) {
            const got = reader.readPositional(io, &chunk, offset) catch break;
            if (got == 0) break;
            if (!wrote) {
                wrote = true;
                if (!header_written) {
                    header_written = true;
                    try w.print("--- logs for {s} (job {x:0>8}, in=@{s}) ---\n", .{ info.opName(), short_id, cid_hex[0..8] });
                }
                try w.print("{s}:\n", .{name});
            }
            try w.writeAll(chunk[0..got]);
            last = chunk[got - 1];
            offset += got;
        }
        if (wrote and last != '\n') try w.writeByte('\n');
    }
    if (header_written) {
        try w.print("--- end logs for {s} (job {x:0>8}) ---\n", .{ info.opName(), short_id });
    }
}

test "printSubtree prints parent and child logs and honors the filter" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const op_name = try myccanon.SmallString.init("no.such.op");
    const input = try zigcelium.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "in"));

    // The parent never runs: a job with an outcome accepts no children, and
    // the test only needs the parent's and child's logs, not their outcomes.
    const parent = try system.alloc.create(sys.Job);
    parent.* = try sys.Job.init(&system, null, .init(parent, sys.Job.setupDir), rw.ro(), .{ .op_name = op_name, .input = input }, sys.FQJobID.init(io), try sys.hostCost());
    defer {
        parent.deinit();
        system.alloc.destroy(parent);
    }

    const child_id = try parent.spawn(.{ .op_name = op_name, .input = input }, try sys.hostCost());
    const child = try parent.getChild(child_id);

    try parent.openLog("stdout").file_writer.interface.writeAll("parent-out\n");
    try parent.openLog("stderr").file_writer.interface.writeAll("parent-err\n");
    try child.openLog("stderr").file_writer.interface.writeAll("child-err\n");

    // The subtree walk allocates a child snapshot per job and never frees it,
    // so drive it through an arena, as the command does.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    try printSubtree(io, arena.allocator(), parent, null, &out.writer);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "parent-out") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "parent-err") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "child-err") != null);

    // --logname keeps only the named stream from every job in the subtree.
    var filtered = std.Io.Writer.Allocating.init(alloc);
    defer filtered.deinit();
    try printSubtree(io, arena.allocator(), parent, "stderr", &filtered.writer);
    const ftext = filtered.written();
    try std.testing.expect(std.mem.indexOf(u8, ftext, "parent-err") != null);
    try std.testing.expect(std.mem.indexOf(u8, ftext, "child-err") != null);
    try std.testing.expect(std.mem.indexOf(u8, ftext, "parent-out") == null);
}
