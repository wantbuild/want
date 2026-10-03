//! The tty renderer's view of a build: a flattened snapshot of the root jobs
//! `want` spawned for one invocation and their descendant jobs. Building the
//! snapshot is the only part of the tty path that touches the job system; the
//! data it produces is plain and cheap to render.

const std = @import("std");
const sys = @import("sys");
const want = @import("want");

/// State is a job's outcome, reduced to what the tree displays.
pub const State = enum { spawned, queued, running, ok, failed };

/// Node is one job, flattened to plain data so rendering is independent of the
/// job system. All slices are owned by the allocator `buildSnapshot` was given
/// (the renderer uses a per-frame arena).
pub const Node = struct {
    /// created_at/random identify the job (the two halves of sys.FQJobID).
    created_at: u64,
    random: u64,
    /// op is the job's operation name.
    op: []const u8,
    state: State,
    /// created_ms/done_ms are wall-clock milliseconds; done_ms is null while
    /// the job is in flight (spawned, queued, or running).
    created_ms: i128,
    done_ms: ?i128,
    /// input_cid is the task input's content ID.
    input_cid: u256,
    /// result_cid is the result value's content ID when the job finished
    /// (present for both ok and failed results).
    result_cid: ?u256,
    /// computed_by is the FQJobID of the job that produced the result when it
    /// was served from the task cache; null when this job computed it. The
    /// renderer uses it to tell a cache hit from real work.
    computed_by: ?sys.FQJobID = null,
    /// label is the planning file a root job came from ("" for descendants and
    /// non-target roots); it is what makes a target's mvm.apply job readable.
    label: []const u8 = "",
    /// target_root is the target's plan root ("" at the module root); valid
    /// only when the job is a target root.
    target_root: []const u8 = "",
    /// target_unit marks a unit-wantfile target (vs a multi target).
    target_unit: bool = false,
    /// target_in/target_out render the target's declared input/output specs.
    target_in: []const u8 = "",
    target_out: []const u8 = "",
    children: []const Node = &.{},

    /// elapsedMs returns the job's wall-clock duration: to done_ms when it is
    /// finished, otherwise to now_ms.
    pub fn elapsedMs(self: Node, now_ms: i128) u64 {
        const end = self.done_ms orelse now_ms;
        if (end <= self.created_ms) return 0;
        return @intCast(end - self.created_ms);
    }

    /// isActive reports whether the job is still in flight: spawned, queued,
    /// or running.
    pub fn isActive(self: Node) bool {
        return self.state == .spawned or self.state == .queued or self.state == .running;
    }

    fn isFailure(self: Node) bool {
        return self.state == .failed;
    }
};

/// Snapshot is one frame's worth of job tree: the build's start time, the time
/// the snapshot was taken, and the root jobs with their descendants. All
/// memory comes from the allocator handed to `buildSnapshot`; the caller owns
/// it (the reporter uses a per-frame arena).
pub const Snapshot = struct {
    started_ms: i128,
    now_ms: i128,
    roots: []const Node = &.{},

    pub const Counts = struct {
        ok: usize = 0,
        spawned: usize = 0,
        queued: usize = 0,
        running: usize = 0,
        failed: usize = 0,
        total: usize = 0,
    };

    /// counts walks the whole tree, including nodes a capped render may hide.
    pub fn counts(self: Snapshot) Counts {
        var c = Counts{};
        for (self.roots) |*root| countNode(root, &c);
        return c;
    }
};

fn countNode(node: *const Node, c: *Snapshot.Counts) void {
    c.total += 1;
    switch (node.state) {
        .spawned => c.spawned += 1,
        .queued => c.queued += 1,
        .running => c.running += 1,
        .ok => c.ok += 1,
        .failed => c.failed += 1,
    }
    for (node.children) |*child| countNode(child, c);
}

/// buildSnapshot captures the build's root jobs and their descendants as plain
/// data. A build now runs as one root `want.build` job whose tree holds the
/// plan, sub-build, and target jobs, so `roots` is that job (root jobs without
/// a plan label render by operation name). Wall-clock times come from the
/// system clock; `started_ms` is the build's start time, captured by the
/// caller.
pub fn buildSnapshot(
    alloc: std.mem.Allocator,
    system: *sys.System,
    roots: []const *sys.Job,
    started_ms: i128,
) !Snapshot {
    const now_ms: i128 = std.Io.Timestamp.now(system.io, .real).toMilliseconds();

    const nodes = try alloc.alloc(Node, roots.len);
    for (roots, 0..) |job, i| {
        nodes[i] = try nodeFromJob(alloc, system, job, job.fqid, "", null, 0);
    }
    return .{ .started_ms = started_ms, .now_ms = now_ms, .roots = nodes };
}

/// max_depth bounds recursion so a pathological job tree cannot overflow the
/// stack; real build trees are only a few levels deep.
const max_depth = 64;

fn nodeFromJob(
    alloc: std.mem.Allocator,
    system: *sys.System,
    job: *sys.Job,
    id: sys.FQJobID,
    label: []const u8,
    target: ?*const want.Target,
    depth: usize,
) !Node {
    const info = job.info();

    var node: Node = .{
        .created_at = id.created_at,
        .random = id.random,
        .op = try alloc.dupe(u8, info.opName()),
        .state = stateOf(info.state),
        .created_ms = switch (info.state) {
            .spawned => |s| s.spawned_at.toMilliseconds(),
            .queued => |s| s.spawned_at.toMilliseconds(),
            .running => |s| s.spawned_at.toMilliseconds(),
            .done => |d| d.spawned_at.toMilliseconds(),
        },
        .done_ms = switch (info.state) {
            .spawned, .queued, .running => null,
            .done => |d| d.done_at.toMilliseconds(),
        },
        .input_cid = info.task.input.ref.cid,
        .result_cid = resultCid(info),
        .computed_by = computedBy(info.state),
        .label = if (label.len > 0) try alloc.dupe(u8, label) else "",
    };
    if (target) |t| {
        // A target's frame — the directory its output specs live in — is the
        // directory of its planning file.
        const frame = fileDir(t.defined_at.path);
        node.target_root = if (frame.len > 0) try alloc.dupe(u8, frame) else "";
        node.target_unit = t.unit == 1;
        node.target_in = try specsText(alloc, t.input);
        node.target_out = try specsText(alloc, t.output);
    }

    if (depth < max_depth) {
        const kids = try childrenOf(alloc, system, job);
        if (kids.len > 0) {
            const child_nodes = try alloc.alloc(Node, kids.len);
            for (kids, 0..) |kid, i| {
                child_nodes[i] = try nodeFromJob(alloc, system, kid, kid.fqid, "", null, depth + 1);
            }
            node.children = child_nodes;
        }
    }
    return node;
}

/// childrenOf copies a job's child pointers under the children lock (the list
/// grows concurrently while descendants run), so the walk never races an
/// append.
fn childrenOf(alloc: std.mem.Allocator, system: *sys.System, job: *sys.Job) ![]*sys.Job {
    const io = system.io;
    job.children_lock.lockUncancelable(io);
    defer job.children_lock.unlock(io);

    const n = job.children.items.len;
    if (n == 0) return &.{};
    const kids = try alloc.alloc(*sys.Job, n);
    @memcpy(kids, job.children.items);
    return kids;
}

/// JobState is the state union of a sys.JobInfo (spawned, queued, running, or
/// done with a result). Naming it lets the state classifier and its tests avoid
/// constructing a whole JobInfo.
const JobState = @TypeOf(@as(sys.JobInfo, undefined).state);

/// stateOf reduces a job's state to the tree's state. A done job is failed
/// when its future errored or its Result is an application error.
fn stateOf(job_state: JobState) State {
    switch (job_state) {
        .spawned => return .spawned,
        .queued => return .queued,
        .running => return .running,
        .done => |d| {
            const res = d.result catch return .failed;
            return switch (res) {
                .ok => .ok,
                .err => .failed,
            };
        },
    }
}

fn resultCid(info: sys.JobInfo) ?u256 {
    switch (info.state) {
        .spawned, .queued, .running => return null,
        .done => |d| {
            const res = d.result catch return null;
            return switch (res) {
                .ok => |v| v.value.ref.cid,
                .err => |v| v.ref.cid,
            };
        },
    }
}

/// fileDir returns the directory component of `path` (everything up to the
/// last slash), or "" when the path has none.
fn fileDir(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[0..i] else "";
}

/// computedBy reports the job that computed a finished job's successful result
/// when it came from the task cache; null while spawned, queued, or running, on
/// failure, or when the job's own op produced the value.
fn computedBy(state: JobState) ?sys.FQJobID {
    switch (state) {
        .spawned, .queued, .running => return null,
        .done => |d| {
            const res = d.result catch return null;
            return switch (res) {
                .ok => |v| v.computed_by,
                .err => null,
            };
        },
    }
}

/// specsText renders a spec list the same way the build's plan logging does:
/// `unit "x"`, `prefix "x"`, `suffix "x"`, joined by commas.
fn specsText(alloc: std.mem.Allocator, specs: []const want.PathSet) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(alloc);
    errdefer buf.deinit();
    for (specs, 0..) |spec, i| {
        if (i > 0) try buf.writer.writeAll(", ");
        switch (spec) {
            .empty => try buf.writer.writeAll("empty"),
            .all => try buf.writer.writeAll("all"),
            .unit => |p| try buf.writer.print("unit \"{s}\"", .{p}),
            .prefix => |p| try buf.writer.print("prefix \"{s}\"", .{p}),
            .suffix => |p| try buf.writer.print("suffix \"{s}\"", .{p}),
        }
    }
    return buf.toOwnedSlice();
}

// -- tests ---------------------------------------------------------------

const testing = std.testing;

fn testNode(state: State, op: []const u8, children: []const Node) Node {
    return .{
        .created_at = 1,
        .random = 2,
        .op = op,
        .state = state,
        .created_ms = 1000,
        .done_ms = if (state == .spawned or state == .queued or state == .running) null else 1500,
        .input_cid = 0,
        .result_cid = null,
        .children = children,
    };
}

test "snapshot counts every node at every depth" {
    var kids = [_]Node{
        testNode(.ok, "want.pick", &.{}),
        testNode(.failed, "linux.cspawn", &.{}),
    };
    var roots = [_]Node{
        testNode(.spawned, "want.init", &.{}),
        testNode(.queued, "want.plan", &.{}),
        testNode(.running, "mvm.apply", &kids),
    };
    const snap = Snapshot{ .started_ms = 0, .now_ms = 5000, .roots = &roots };
    const c = snap.counts();
    try testing.expectEqual(@as(usize, 5), c.total);
    try testing.expectEqual(@as(usize, 1), c.spawned);
    try testing.expectEqual(@as(usize, 1), c.queued);
    try testing.expectEqual(@as(usize, 1), c.ok);
    try testing.expectEqual(@as(usize, 1), c.running);
    try testing.expectEqual(@as(usize, 1), c.failed);
}

test "elapsedMs stops at done_ms and tracks now while running" {
    const done = testNode(.ok, "want.pick", &.{});
    try testing.expectEqual(@as(u64, 500), done.elapsedMs(99_999));

    const running = testNode(.running, "mvm.apply", &.{});
    try testing.expectEqual(@as(u64, 4000), running.elapsedMs(5000));
}

test "stateOf classifies spawned, queued, running, ok, application errors, and faults" {
    const AnyValue = @TypeOf(@as(sys.JobInfo, undefined).task.input);
    const done_at = std.Io.Timestamp.fromNanoseconds(0);

    try testing.expectEqual(State.spawned, stateOf(.{ .spawned = .{ .spawned_at = done_at } }));
    try testing.expectEqual(State.queued, stateOf(.{ .queued = .{ .spawned_at = done_at, .queued_at = done_at } }));
    try testing.expectEqual(State.running, stateOf(.{ .running = .{ .spawned_at = done_at, .queued_at = done_at, .running_at = done_at } }));

    try testing.expectEqual(State.ok, stateOf(.{ .done = .{
        .spawned_at = done_at,
        .queued_at = done_at,
        .running_at = done_at,
        .result = .{ .ok = .{ .value = std.mem.zeroes(AnyValue) } },
        .done_at = done_at,
    } }));
    try testing.expectEqual(State.failed, stateOf(.{ .done = .{
        .spawned_at = done_at,
        .queued_at = done_at,
        .running_at = done_at,
        .result = .{ .err = std.mem.zeroes(AnyValue) },
        .done_at = done_at,
    } }));
    try testing.expectEqual(State.failed, stateOf(.{ .done = .{
        .spawned_at = done_at,
        .queued_at = done_at,
        .running_at = done_at,
        .result = error.Canceled,
        .done_at = done_at,
    } }));
}

test "computedBy reports the cached producer and nothing otherwise" {
    const AnyValue = @TypeOf(@as(sys.JobInfo, undefined).task.input);
    const done_at = std.Io.Timestamp.fromNanoseconds(0);
    const producer = sys.FQJobID{ .created_at = 3, .random = 4 };

    try testing.expectEqual(@as(?sys.FQJobID, null), computedBy(.{ .spawned = .{ .spawned_at = done_at } }));
    try testing.expectEqual(@as(?sys.FQJobID, null), computedBy(.{ .running = .{ .spawned_at = done_at, .queued_at = done_at, .running_at = done_at } }));

    // A value served from the cache names the job that computed it.
    try testing.expectEqual(producer, computedBy(.{ .done = .{
        .spawned_at = done_at,
        .queued_at = done_at,
        .running_at = done_at,
        .result = .{ .ok = .{
            .value = std.mem.zeroes(AnyValue),
            .computed_by = producer,
        } },
        .done_at = done_at,
    } }).?);

    // A value this job computed, and any failure, name nobody.
    try testing.expectEqual(@as(?sys.FQJobID, null), computedBy(.{ .done = .{
        .spawned_at = done_at,
        .queued_at = done_at,
        .running_at = done_at,
        .result = .{ .ok = .{ .value = std.mem.zeroes(AnyValue) } },
        .done_at = done_at,
    } }));
    try testing.expectEqual(@as(?sys.FQJobID, null), computedBy(.{ .done = .{
        .spawned_at = done_at,
        .queued_at = done_at,
        .running_at = done_at,
        .result = .{ .err = std.mem.zeroes(AnyValue) },
        .done_at = done_at,
    } }));
}
