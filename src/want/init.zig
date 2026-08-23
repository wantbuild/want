const std = @import("std");
const harness = @import("harness");
const Harness = harness.Harness;
pub const Job = harness.Job;
pub const Task = harness.Task;
pub const JobState = harness.JobState;
pub const JobID = harness.JobID;
pub const Result = harness.Result;
pub const CID = harness.CID;
pub const wantfs = harness.wantfs;
pub const zigcelium = harness.zigcelium;
pub const myc = harness.myc;

/// _start is the WASI command entrypoint. `want-init` links no libc, so the
/// wasi-libc crt1 is not pulled in and this `export fn _start` is the WASI
/// entry symbol (matching src/exec/wasm/payload_test_main.zig).
export fn _start() void {
    const alloc: std.mem.Allocator = std.heap.page_allocator;

    var h = Harness.init();

    run(&h, alloc) catch |err| {
        h.log("want-init", "fatal: ") catch {};
        h.log("want-init", @errorName(err)) catch {};
        h.log("want-init", "\n") catch {};
    };
}

/// run is called to execute the main logic.
pub fn run(h: *Harness, alloc: std.mem.Allocator) !void {
    const io = h.io();
    const ro = h.store().ro();

    try h.log("want-init", "want-init started\n");

    const t = h.task();
    const root = try zigcelium.unwrapAnyValue(wantfs.Root, io, alloc, ro, t.input);

    const mentries = try zigcelium.unmarshal([]wantfs.MEntry, alloc, io, ro, root.idx.entries);
    defer alloc.free(mentries);

    var prev_path: []const u8 = "";
    var prev_end_at: u64 = 0;
    var top_dirs: std.ArrayList([]const u8) = .empty;
    defer {
        for (top_dirs.items) |d| alloc.free(d);
        top_dirs.deinit(alloc);
    }

    for (mentries) |m| {
        const append = try zigcelium.unmarshal([]u8, alloc, io, ro, m.key.append);
        defer alloc.free(append);

        const keep = prev_path.len - @as(usize, @intCast(m.key.backup));
        const full_path = try alloc.alloc(u8, keep + append.len);
        if (keep > 0) @memcpy(full_path[0..keep], prev_path[0..keep]);
        if (append.len > 0) @memcpy(full_path[keep..], append);
        if (prev_path.len > 0) alloc.free(prev_path);
        prev_path = full_path;

        const end_at: u64 = if (m.key.end_at_delta == wantfs.END_AT_RESET)
            0
        else
            prev_end_at + @as(u64, m.key.end_at_delta);
        prev_end_at = end_at;

        var top_dir: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, full_path, '/')) |slash_idx| {
            if (slash_idx > 0) {
                top_dir = full_path[0..slash_idx];
            }
        } else {
            switch (m.value) {
                .info => |info| {
                    if ((info.mode & 0o170000) == 0o040000 and full_path.len > 0) {
                        top_dir = full_path;
                    }
                },
                .extent => {},
            }
        }

        if (top_dir) |dir_name| {
            var already_present = false;
            for (top_dirs.items) |existing| {
                if (std.mem.eql(u8, existing, dir_name)) {
                    already_present = true;
                    break;
                }
            }
            if (!already_present) {
                const owned_dir = try alloc.dupe(u8, dir_name);
                try top_dirs.append(alloc, owned_dir);
            }
        }
    }
    if (prev_path.len > 0) alloc.free(prev_path);

    for (top_dirs.items) |dir_name| {
        try h.log("stderr", dir_name);
        try h.log("stderr", "\n");
    }

    try h.output(.{ .ok = t.input });
}

/// spawnSubJob spawns a sub-task job and returns the Job handle.
pub fn spawnSubJob(h: *Harness, task_: Task) !Job {
    return try h.spawn(task_);
}

/// isJobDone inspects whether a sub job has completed.
pub fn isJobDone(job: Job) !bool {
    return try job.isDone();
}

/// awaitJob yields until the sub job completes.
pub fn awaitJob(job: Job) !void {
    try job.wait();
}
