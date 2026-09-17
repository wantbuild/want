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
    const annotated: zigcelium.Marshaller = .{ .annotate_all = true };
    const root = try annotated.unwrapAnyValue(wantfs.Root, io, alloc, ro, t.input);

    var it = try wantfs.Iter.init(io, alloc, ro, root, .{});
    defer it.deinit();

    var top_dirs: std.ArrayList([]const u8) = .empty;
    defer {
        for (top_dirs.items) |d| alloc.free(d);
        top_dirs.deinit(alloc);
    }

    while (try it.next(io)) |entry| {
        const full_path = entry.key.path;

        var top_dir: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, full_path, '/')) |slash_idx| {
            if (slash_idx > 0) {
                top_dir = full_path[0..slash_idx];
            }
        } else {
            switch (entry.value) {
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
