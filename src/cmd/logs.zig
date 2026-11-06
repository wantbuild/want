//! logs.zig implements `want logs`: print the log streams of a root job and
//! its whole subtree. With no job id it picks the most recently created root
//! job. `--logname NAME` restricts the output to a single stream (for example
//! `--logname stderr`).
const std = @import("std");
const sys = @import("sys");
const joblogs = @import("joblogs.zig");

/// Options is parseArgs's result: the optional root job id and the optional
/// stream name filter.
const Options = struct {
    id: ?sys.FQJobID = null,
    logname: ?sys.LogName = null,
};

/// run implements `want logs [--logname NAME] [job-id]`.
pub fn run(io: std.Io, system: *sys.System, alloc: std.mem.Allocator, args: []const [:0]const u8, program_name: []const u8) !void {
    const opts = parseArgs(args) catch |err| {
        try printUsage(io, program_name, err);
        std.process.exit(2);
    };

    // With no id, the newest root job (the last row `want jobs` would print).
    const id = opts.id orelse (try lastRootJobId(system, alloc)) orelse {
        std.log.err("logs: no root jobs found", .{});
        std.process.exit(1);
    };

    const job = system.getRootJob(id) catch |err| {
        var id_buf: [33]u8 = undefined;
        std.log.err("logs: no such job {s} ({s})", .{ formatID(&id_buf, id), @errorName(err) });
        std.process.exit(1);
    };

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer = std.Io.File.Writer.init(.stdout(), io, &stdout_buffer);

    // The subtree walk allocates a child snapshot per job and never frees it;
    // an arena reclaims the whole walk in one deinit.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try joblogs.printSubtree(io, arena.allocator(), job, opts.logname, &stdout_file_writer.interface);
    try stdout_file_writer.interface.flush();
}

/// parseArgs parses `[--logname NAME] [job-id]`. The id accepts the display
/// form (with a dash) or the on-disk hex form.
fn parseArgs(args: []const [:0]const u8) !Options {
    var opts = Options{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--logname")) {
            i += 1;
            if (i >= args.len) return error.MissingLogname;
            opts.logname = sys.LogName.init(args[i]) catch return error.InvalidLogname;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--logname=")) {
            opts.logname = sys.LogName.init(arg["--logname=".len..]) catch return error.InvalidLogname;
            continue;
        }
        if (arg.len > 1 and arg[0] == '-') return error.UnknownFlag;
        if (opts.id != null) return error.TooManyArguments;
        opts.id = sys.FQJobID.parse(arg) catch return error.InvalidJobID;
    }
    return opts;
}

/// lastRootJobId returns the most recently created root job, or null when the
/// state directory holds none.
fn lastRootJobId(system: *sys.System, alloc: std.mem.Allocator) !?sys.FQJobID {
    const ids = try system.listRootJobs(alloc);
    defer alloc.free(ids);
    var best: ?sys.FQJobID = null;
    for (ids) |id| {
        if (best == null or sys.compareFQJobIDs(id, best.?) == .gt) best = id;
    }
    return best;
}

/// formatID renders an FQJobID as `{timestamp hex}-{random hex}`.
fn formatID(buf: *[33]u8, id: sys.FQJobID) []const u8 {
    _ = std.fmt.bufPrint(buf, "{x:0>16}-{x:0>16}", .{ id.created_at, id.random }) catch unreachable;
    return buf;
}

/// printUsage reports a `logs` argument error with usage.
fn printUsage(io: std.Io, program_name: []const u8, err: anyerror) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.init(.stderr(), io, &buf);
    const w = &fw.interface;
    const reason = switch (err) {
        error.MissingLogname => "--logname needs a value",
        error.UnknownFlag => "unknown flag",
        error.TooManyArguments => "too many arguments",
        error.InvalidJobID => "job id must be 32 hex digits, optionally split by a dash",
        else => "invalid arguments",
    };
    try w.print("error: {s}\n\n", .{reason});
    try w.print("usage: {s} logs [--logname NAME] [job-id]\n", .{program_name});
    try w.print("example: {s} logs --logname stderr 000001a146cc5da2-6bc73a7422fc07eb\n", .{program_name});
    try fw.interface.flush();
}

test "parseArgs parses the id and logname flags" {
    const args = [_][:0]const u8{
        "--logname",
        "stderr",
        "000001a146cc5da2-6bc73a7422fc07eb",
    };
    const opts = try parseArgs(&args);
    try std.testing.expectEqualStrings("stderr", opts.logname.?.str());
    try std.testing.expect(opts.id != null);
    try std.testing.expectEqual(@as(u64, 0x000001a146cc5da2), opts.id.?.created_at);

    const eq = [_][:0]const u8{"--logname=stdout"};
    try std.testing.expectEqualStrings("stdout", (try parseArgs(&eq)).logname.?.str());

    // The on-disk 32-digit form (no dash) is accepted too.
    const bare = [_][:0]const u8{"000001a146cc5da26bc73a7422fc07eb"};
    try std.testing.expect((try parseArgs(&bare)).id != null);

    try std.testing.expectError(error.MissingLogname, parseArgs(&.{"--logname"}));
    try std.testing.expectError(error.InvalidJobID, parseArgs(&.{"not-an-id"}));
    try std.testing.expectError(error.UnknownFlag, parseArgs(&.{"--nope"}));
}
