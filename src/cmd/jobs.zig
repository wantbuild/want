//! jobs.zig implements `want jobs`: it prints a table of every root job the
//! system knows about, newest last. Each row carries the job's fully-qualified
//! ID, the op it ran, the CPU/memory/timeout ceilings it was spawned with, and
//! when it was created.
const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");

/// run implements `want jobs`: write the root-job table to stdout.
pub fn run(io: std.Io, system: *sys.System, alloc: std.mem.Allocator) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);
    try write(system, alloc, &stdout_file_writer.interface);
    try stdout_file_writer.interface.flush();
}

/// write renders the root-job table to `w`. It is separate from run so tests
/// can capture the table without touching the process stdio.
///
/// `listRootJobs` returns jobs both from the in-memory cache (spawned this
/// session) and from an on-disk directory scan, so the result is sorted by
/// creation time before printing.
pub fn write(system: *sys.System, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    const ids = try system.listRootJobs(alloc);
    defer alloc.free(ids);
    std.mem.sort(sys.FQJobID, ids, {}, lessThan);

    try w.print("{s:<33}  {s:<28}  {s:>12}  {s:>10}  {s:>9}  {s}\n", .{
        "ID", "OP", "CPU", "MEM", "TIMEOUT", "CREATED_AT",
    });

    for (ids) |id| {
        const job = system.getRootJob(id) catch continue;
        // Copy the packed op name out before slicing: a pointer into the
        // packed Task cannot coerce to a normal pointer in Zig 0.17.
        const op_name = job.task.op_name;
        const op = op_name.str();

        var id_buf: [33]u8 = undefined;
        var cpu_buf: [16]u8 = undefined;
        var mem_buf: [16]u8 = undefined;
        var timeout_buf: [16]u8 = undefined;
        var created_buf: [24]u8 = undefined;

        try w.print("{s:<33}  {s:<28}  {s:>12}  {s:>10}  {s:>9}  {s}\n", .{
            formatID(&id_buf, job.fqid),
            op,
            formatCpu(&cpu_buf, job.budget.cpu),
            formatBytes(&mem_buf, job.budget.memory),
            formatTimeout(&timeout_buf, job.budget.timeout),
            formatCreatedAt(&created_buf, job.fqid.created_at),
        });
    }
}

/// lessThan orders root jobs by creation time, breaking ties with the random
/// half so the order is total and stable.
fn lessThan(_: void, a: sys.FQJobID, b: sys.FQJobID) bool {
    return sys.compareFQJobIDs(a, b) == .lt;
}

/// formatID renders an FQJobID as `{timestamp hex}-{random hex}`: the two
/// zero-padded 16-digit hex halves of the on-disk name, joined by a dash.
fn formatID(buf: *[33]u8, id: sys.FQJobID) []const u8 {
    _ = std.fmt.bufPrint(buf, "{x:0>16}-{x:0>16}", .{ id.created_at, id.random }) catch unreachable;
    return buf;
}

/// formatCpu renders a CPU ceiling explicitly in microseconds per second (the
/// unit the scheduler enforces; 1_000_000 is one core). Zero means the job has
/// no CPU ceiling.
fn formatCpu(buf: []u8, cpu: u64) []const u8 {
    if (cpu == 0) return "-";
    return std.fmt.bufPrint(buf, "{d} us/s", .{cpu}) catch "?";
}

/// formatBytes renders a byte ceiling in binary units: whole bytes below 1 KiB
/// and one decimal from KiB up ("1.5 MiB", "2.0 GiB"). Zero means no ceiling.
fn formatBytes(buf: []u8, n: u64) []const u8 {
    if (n == 0) return "-";
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB", "PiB" };
    if (n < 1024) return std.fmt.bufPrint(buf, "{d} B", .{n}) catch "?";
    var value: f64 = @floatFromInt(n);
    var unit: usize = 0;
    while (value >= 1024 and unit + 1 < units.len) : (unit += 1) value /= 1024;
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ value, units[unit] }) catch "?";
}

/// formatTimeout renders a wall-clock timeout in seconds. Zero means no
/// ceiling.
fn formatTimeout(buf: []u8, secs: u64) []const u8 {
    if (secs == 0) return "-";
    return std.fmt.bufPrint(buf, "{d}s", .{secs}) catch "?";
}

/// formatCreatedAt renders the FQJobID's Unix-millisecond creation time as
/// `YYYY-MM-DD HH:MM:SSZ` (UTC; the std epoch has no timezone database).
fn formatCreatedAt(buf: []u8, ms: u64) []const u8 {
    const secs: u64 = ms / std.time.ms_per_s;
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

test "write renders the root-job table" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    // An unknown op finishes as a system-error failure without dispatching to
    // any executor, so the test stays hermetic.
    const rw = system.store.rw();
    const op_name = try myccanon.SmallString.init("no.such.op");
    const input = try zigcelium.makeAnyValue([]const u8, io, rw.wo(), @as([]const u8, "in"));
    const spawned = try system.spawnWithBudget(rw.ro(), .{ .op_name = op_name, .input = input }, .{
        .memory = 512 * 1024 * 1024,
        .cpu = 2 * sys.cpu_per_core,
        .timeout = 30,
    });
    _ = spawned[1].await() catch {};

    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    try write(&system, alloc, &out.writer);

    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "ID") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "CREATED_AT") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "no.such.op") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "2000000 us/s") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "512.0 MiB") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "30s") != null);
    // The ID is the timestamp and random halves joined by a dash.
    try std.testing.expect(std.mem.indexOf(u8, text, "-") != null);
}

test "formatCreatedAt renders a fixed timestamp" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01 00:00:00Z", formatCreatedAt(&buf, 0));
    // 2024-05-06T07:08:09Z.
    try std.testing.expectEqualStrings("2024-05-06 07:08:09Z", formatCreatedAt(&buf, 1714979289 * std.time.ms_per_s));
}

test "formatCpu and formatBytes treat zero as no ceiling" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("-", formatCpu(&buf, 0));
    try std.testing.expectEqualStrings("1000000 us/s", formatCpu(&buf, sys.cpu_per_core));
    try std.testing.expectEqualStrings("3000000 us/s", formatCpu(&buf, 3 * sys.cpu_per_core));

    var bytes_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("-", formatBytes(&bytes_buf, 0));
    try std.testing.expectEqualStrings("512 B", formatBytes(&bytes_buf, 512));
    try std.testing.expectEqualStrings("1.5 MiB", formatBytes(&bytes_buf, 3 * 1024 * 1024 / 2));
}
