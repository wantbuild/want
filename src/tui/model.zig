//! The tty renderer's view of a build: a flattened snapshot of the root jobs
//! `want` spawned for one invocation and their descendant jobs. Building the
//! snapshot is the only part of the tty path that touches the job system; the
//! data it produces is plain and cheap to render.

const std = @import("std");
const sys = @import("sys");
const want = @import("want");
const exec = @import("exec");

/// State is a job's outcome, reduced to what the tree displays.
pub const State = enum { spawned, queued, running, ok, failed };

/// Transfer is a download job's live progress: bytes received and kept so
/// far, the expected total (0 when the server did not report one), and when
/// the transfer started. The renderer derives the rate from done and
/// started_ms.
pub const Transfer = struct {
    total: u64,
    done: u64,
    started_ms: i128,
};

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
    /// label is the planning file the job's work is defined in, published by
    /// the parent build ("" when the parent publishes none, e.g. for
    /// descendants of a target).
    label: []const u8 = "",
    /// transfer is the job's live download progress, when the job hooks a
    /// transfer state (the transfer-capable download.* ops). Null for every
    /// other job and until the task hooks its state.
    transfer: ?Transfer = null,
    /// budget is the resource ceiling the job was spawned with: memory in
    /// bytes, CPU in microseconds per second, timeout in seconds. The
    /// renderer packs it into the job line.
    budget: sys.Cost = .{},
    /// is_target marks a job that runs a planned target; only then do the
    /// target_* fields below describe it.
    is_target: bool = false,
    /// target_root is the target's plan root ("" at the module root); valid
    /// only when the job is a target root.
    target_root: []const u8 = "",
    /// target_unit marks a unit-wantfile target (vs a multi target).
    target_unit: bool = false,
    /// target_n is the target's 0-based position in its `.wants` `.targets`
    /// list (0 for a unit target); used to label the row `#N`.
    target_n: u32 = 0,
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
    /// budget is the build root's resource ceiling, shown on the build bar:
    /// memory in bytes, CPU in microseconds per second, timeout in seconds.
    budget: sys.Cost = .{},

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
        nodes[i] = try nodeFromJob(alloc, system, job, job.fqid, .{}, 0);
    }
    return .{
        .started_ms = started_ms,
        .now_ms = now_ms,
        .roots = nodes,
        .budget = if (roots.len > 0) roots[0].budget else .{},
    };
}

/// max_depth bounds recursion so a pathological job tree cannot overflow the
/// stack; real build trees are only a few levels deep.
const max_depth = 64;

/// ChildMeta is the display metadata a parent build publishes for one of its
/// direct children (see want.Build.jobMetadata). It is copied into the
/// snapshot arena while the build's task-state read lock is held, so no
/// slice borrows the build's memory afterwards.
const ChildMeta = struct {
    label: []const u8 = "",
    is_target: bool = false,
    target_root: []const u8 = "",
    target_unit: bool = false,
    target_n: u32 = 0,
    target_in: []const u8 = "",
    target_out: []const u8 = "",
};

fn nodeFromJob(
    alloc: std.mem.Allocator,
    system: *sys.System,
    job: *sys.Job,
    id: sys.FQJobID,
    meta: ChildMeta,
    depth: usize,
) !Node {
    const info = job.info();
    const op = info.opName();

    var node: Node = .{
        .created_at = id.created_at,
        .random = id.random,
        .op = try alloc.dupe(u8, op),
        .state = stateOf(info.state),
        .created_ms = switch (info.state) {
            .spawned => |s| s.spawned_at.toMilliseconds(),
            .running => |s| s.spawned_at.toMilliseconds(),
            .done => |d| d.spawned_at.toMilliseconds(),
        },
        .done_ms = switch (info.state) {
            .spawned, .running => null,
            .done => |d| d.done_at.toMilliseconds(),
        },
        .input_cid = info.task.input.ref.cid,
        .result_cid = resultCid(info),
        .computed_by = computedBy(info.state),
        .label = meta.label,
        .transfer = try transferOf(job, op),
        .budget = job.budget,
        .is_target = meta.is_target,
        .target_root = meta.target_root,
        .target_unit = meta.target_unit,
        .target_n = meta.target_n,
        .target_in = meta.target_in,
        .target_out = meta.target_out,
    };

    if (depth < max_depth) {
        const kids = try childrenOf(alloc, system, job);
        if (kids.len > 0) {
            const child_meta = try childMetaOf(alloc, job, op, kids.len);
            const child_nodes = try alloc.alloc(Node, kids.len);
            for (kids, 0..) |kid, i| {
                child_nodes[i] = try nodeFromJob(alloc, system, kid, kid.fqid, child_meta[i], depth + 1);
            }
            node.children = child_nodes;
        }
    }
    return node;
}

/// childMetaOf copies the display metadata a build publishes for its direct
/// children: a `want.build` job hooks a Build task state whose jobMetadata
/// names each child's planning file and, for target jobs, the parsed target.
/// The render only asks for the Build state on jobs whose task it recognizes
/// (`want.build`); a wrong-type cast would be the caller's mistake, and the
/// callback holds the job's task-state read lock, so every string is copied
/// into `alloc` before the Build can finish and free.
fn childMetaOf(alloc: std.mem.Allocator, job: *sys.Job, op: []const u8, count: usize) ![]ChildMeta {
    const metas = try alloc.alloc(ChildMeta, count);
    for (metas) |*meta| meta.* = .{};
    if (!std.mem.eql(u8, op, exec.want_exec.OP_BUILD)) return metas;
    _ = try job.viewTaskState(want.Build, &BuildView{ .alloc = alloc, .metas = metas }, BuildView.read);
    return metas;
}

/// BuildView is the childMetaOf callback's context: it fills `metas` from the
/// Build while the job's task-state read lock is held.
const BuildView = struct {
    alloc: std.mem.Allocator,
    metas: []ChildMeta,

    fn read(self: *const BuildView, build: *const want.Build) anyerror!void {
        for (self.metas, 0..) |*meta, i| {
            const child = build.jobMetadata(@intCast(i)) orelse continue;
            if (child.wantfile.len > 0) meta.label = try self.alloc.dupe(u8, child.wantfile);
            if (child.target) |t| {
                meta.is_target = true;
                const frame = fileDir(t.defined_at.path);
                if (frame.len > 0) meta.target_root = try self.alloc.dupe(u8, frame);
                meta.target_unit = t.unit == 1;
                meta.target_n = t.defined_at.n;
                meta.target_in = try specsText(self.alloc, t.input);
                meta.target_out = try specsText(self.alloc, t.output);
            }
        }
    }
};

/// transferOf reads a job's download progress, when its op hooks one. The
/// state is copied under the job's task-state read lock; a job that has not
/// hooked (not yet started, not a download op, finished) reports none.
fn transferOf(job: *sys.Job, op: []const u8) !?Transfer {
    if (!isTransferOp(op)) return null;
    var out: Transfer = undefined;
    const got = try job.viewTaskState(exec.io_exec.download.TransferState, &TransferView{ .out = &out }, TransferView.read);
    return if (got) out else null;
}

/// TransferView is the transferOf callback's context: it copies the atomic
/// counters and the immutable start time out of the hooked state.
const TransferView = struct {
    out: *Transfer,

    fn read(self: *const TransferView, state: *const exec.io_exec.download.TransferState) anyerror!void {
        self.out.* = .{
            .total = state.total.load(.monotonic),
            .done = state.done.load(.monotonic),
            .started_ms = state.started_ms,
        };
    }
};

/// isTransferOp reports whether `op` is a download op whose executor hooks a
/// transfer state.
fn isTransferOp(op: []const u8) bool {
    return std.mem.eql(u8, op, exec.io_exec.download.OP_FILE) or
        std.mem.eql(u8, op, exec.io_exec.download.OP_TREE);
}

/// childrenOf copies a job's child pointers under the children lock (the list
/// grows concurrently while descendants run), so the walk never races an
/// append.
fn childrenOf(alloc: std.mem.Allocator, system: *sys.System, job: *sys.Job) ![]*sys.Job {
    const io = system.io;
    job.children_lock.lockUncancelable(io);
    defer job.children_lock.unlock(io);

    const ch = job.children orelse return &.{};
    const n = ch.jobs.items.len;
    if (n == 0) return &.{};
    const kids = try alloc.alloc(*sys.Job, n);
    @memcpy(kids, ch.jobs.items);
    return kids;
}

/// JobState is the state union of a sys.JobInfo (spawned, running, or done
/// with a result). Naming it lets the state classifier and its tests avoid
/// constructing a whole JobInfo.
const JobState = @TypeOf(@as(sys.JobInfo, undefined).state);

/// stateOf reduces a job's state to the tree's state. A job that is running
/// but currently parked in a claim (queuing_since set) is shown as queued:
/// queuing is a subset of running in the job system. A done job is failed
/// when its future errored or its Result is an application error.
fn stateOf(job_state: JobState) State {
    switch (job_state) {
        .spawned => return .spawned,
        .running => |r| return if (r.queuing_since != null) .queued else .running,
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
        .spawned, .running => return null,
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
/// when it came from the task cache; null while spawned or running, on
/// failure, or when the job's own op produced the value.
fn computedBy(state: JobState) ?sys.FQJobID {
    switch (state) {
        .spawned, .running => return null,
        .done => |d| {
            const res = d.result catch return null;
            return switch (res) {
                .ok => |v| v.computed_by,
                .err => null,
            };
        },
    }
}

/// writeSpec renders one PathSet expression the same way the build's plan
/// logging does.
fn writeSpec(w: *std.Io.Writer, spec: want.PathSet) !void {
    switch (spec) {
        .empty => try w.writeAll("empty"),
        .all => try w.writeAll("all"),
        .unit => |p| try w.print("unit \"{s}\"", .{p}),
        .prefix => |p| try w.print("prefix \"{s}\"", .{p}),
        .suffix => |p| try w.print("suffix \"{s}\"", .{p}),
        .NOT => |child| {
            try w.writeAll("not ");
            try writeSpec(w, child.*);
        },
        .AND => |children| {
            try w.writeAll("and [");
            for (children, 0..) |child, i| {
                if (i > 0) try w.writeAll(", ");
                try writeSpec(w, child);
            }
            try w.writeAll("]");
        },
    }
}

/// specsText renders a spec list the same way the build's plan logging does,
/// joined by commas.
fn specsText(alloc: std.mem.Allocator, specs: []const want.PathSet) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(alloc);
    errdefer buf.deinit();
    for (specs, 0..) |spec, i| {
        if (i > 0) try buf.writer.writeAll(", ");
        try writeSpec(&buf.writer, spec);
    }
    return buf.toOwnedSlice();
}

// -- sections ------------------------------------------------------------

/// TargetView is one target row of a wantfile section.
pub const TargetView = struct {
    node: *const Node,
    /// output is the row label: the derived output name for a unit target, or
    /// `#N <outputs>` for a multi target.
    output: []const u8,
    n: u32,
};

/// WantfileView is one planning file's section: its path and its target rows,
/// with the section's own built/cached/failed aggregate.
pub const WantfileView = struct {
    path: []const u8,
    targets: []const TargetView,
    built: usize = 0,
    cached: usize = 0,
    failed: usize = 0,

    /// active reports whether any job in this file's target subtrees is still
    /// in flight.
    pub fn active(self: WantfileView) bool {
        for (self.targets) |t| if (nodeActive(t.node)) return true;
        return false;
    }
};

/// SectionView is one entry of a module: a wantfile or a nested submodule.
pub const SectionView = union(enum) {
    wantfile: WantfileView,
    submodule: ModuleView,

    pub fn path(self: SectionView) []const u8 {
        return switch (self) {
            .wantfile => |w| w.path,
            .submodule => |m| m.path,
        };
    }

    pub fn active(self: SectionView) bool {
        return switch (self) {
            .wantfile => |w| w.active(),
            .submodule => |m| m.active(),
        };
    }
};

/// ModuleView is a module build: its wantfile and submodule sections (sorted
/// by path) and the module's own non-target jobs (the planning pass), which
/// show only while the module is active.
pub const ModuleView = struct {
    /// path is the module's WANT path ("" for the root module).
    path: []const u8,
    /// node is the want.build job this module view describes.
    node: *const Node,
    sections: []const SectionView = &.{},
    jobs: []const *const Node = &.{},

    /// active reports whether the module or anything under it is in flight.
    pub fn active(self: ModuleView) bool {
        if (isActiveState(self.node.state)) return true;
        for (self.jobs) |j| if (nodeActive(j)) return true;
        for (self.sections) |s| if (s.active()) return true;
        return false;
    }
};

/// Totals is the build-wide aggregate the status bar shows: target-level
/// built/cached counts plus job-level failed/running counts.
pub const Totals = struct {
    built: usize = 0,
    cached: usize = 0,
    failed: usize = 0,
    running: usize = 0,

    pub fn add(self: *Totals, other: Totals) void {
        self.built += other.built;
        self.cached += other.cached;
        self.failed += other.failed;
        self.running += other.running;
    }
};

/// buildView derives the section tree the renderer paints from a snapshot's
/// job tree: the root module's wantfiles and submodules, recursively, with
/// targets grouped by their planning file and sorted alphabetically.
pub fn buildView(alloc: std.mem.Allocator, snap: *const Snapshot) !ModuleView {
    if (snap.roots.len == 0) {
        return .{ .path = "", .node = &empty_node };
    }
    return moduleFromNode(alloc, &snap.roots[0], "", "");
}

/// empty_node backs an empty snapshot's root module; no job is ever trapped
/// from it.
const empty_node = Node{
    .created_at = 0,
    .random = 0,
    .op = "",
    .state = .ok,
    .created_ms = 0,
    .done_ms = null,
    .input_cid = 0,
    .result_cid = null,
};

/// totals sums the whole view: target-level built/cached from each wantfile,
/// and job-level failed/running everywhere.
pub fn totals(view: *const ModuleView) Totals {
    var t = Totals{};
    walkModule(view, &t);
    return t;
}

fn walkModule(m: *const ModuleView, t: *Totals) void {
    if (isActiveState(m.node.state)) t.running += 1;
    for (m.jobs) |j| walkJobs(j, t);
    for (m.sections) |*s| switch (s.*) {
        .wantfile => |w| {
            t.built += w.built;
            t.cached += w.cached;
            for (w.targets) |tv| walkJobs(tv.node, t);
        },
        .submodule => |*sub| walkModule(sub, t),
    };
}

fn walkJobs(node: *const Node, t: *Totals) void {
    switch (node.state) {
        .spawned, .queued, .running => t.running += 1,
        .failed => t.failed += 1,
        .ok => {},
    }
    for (node.children) |*c| walkJobs(c, t);
}

pub fn isActiveState(state: State) bool {
    return state == .spawned or state == .queued or state == .running;
}

/// Agg is a section's built/cached/failed aggregate, as shown next to a
/// wantfile or submodule header.
pub const Agg = struct {
    built: usize = 0,
    cached: usize = 0,
    failed: usize = 0,

    pub fn add(self: *Agg, other: Agg) void {
        self.built += other.built;
        self.cached += other.cached;
        self.failed += other.failed;
    }
};

/// aggregateSection sums a section's own aggregates: target-level
/// built/cached/failed for a wantfile, recursively for a submodule.
pub fn aggregateSection(s: SectionView) Agg {
    return switch (s) {
        .wantfile => |w| .{ .built = w.built, .cached = w.cached, .failed = w.failed },
        .submodule => |m| blk: {
            var a = Agg{};
            for (m.sections) |sub| a.add(aggregateSection(sub));
            break :blk a;
        },
    };
}

/// nodeActive reports whether the job or any descendant is still in flight.
pub fn nodeActive(node: *const Node) bool {
    if (isActiveState(node.state)) return true;
    for (node.children) |*c| if (nodeActive(c)) return true;
    return false;
}

const NodeGroup = struct {
    path: []const u8,
    nodes: std.ArrayListUnmanaged(*const Node) = .empty,
};

fn moduleFromNode(
    alloc: std.mem.Allocator,
    node: *const Node,
    prefix: []const u8,
    own_path: []const u8,
) !ModuleView {
    var groups = std.ArrayListUnmanaged(NodeGroup).empty;
    defer groups.deinit(alloc);
    var index = std.StringHashMapUnmanaged(usize).empty;
    defer index.deinit(alloc);
    var submodules = std.ArrayListUnmanaged(SectionView).empty;
    defer submodules.deinit(alloc);
    var jobs = std.ArrayListUnmanaged(*const Node).empty;
    defer jobs.deinit(alloc);

    for (node.children) |*child| {
        if (std.mem.eql(u8, child.op, exec.want_exec.OP_BUILD)) {
            const full = try joinPath(alloc, prefix, child.label);
            const sub = try moduleFromNode(alloc, child, fileDir(full), full);
            try submodules.append(alloc, .{ .submodule = sub });
        } else if (child.label.len > 0) {
            const full = try joinPath(alloc, prefix, child.label);
            const gop = try index.getOrPut(alloc, full);
            if (!gop.found_existing) {
                gop.value_ptr.* = groups.items.len;
                try groups.append(alloc, .{ .path = full });
            }
            try groups.items[gop.value_ptr.*].nodes.append(alloc, child);
        } else {
            try jobs.append(alloc, child);
        }
    }

    var sections = std.ArrayListUnmanaged(SectionView).empty;
    defer sections.deinit(alloc);
    for (groups.items) |*g| {
        try sections.append(alloc, .{ .wantfile = try wantfileView(alloc, g.path, g.nodes.items) });
    }
    try sections.appendSlice(alloc, submodules.items);
    std.mem.sort(SectionView, sections.items, {}, sectionLess);

    return .{
        .path = own_path,
        .node = node,
        .sections = try sections.toOwnedSlice(alloc),
        .jobs = try jobs.toOwnedSlice(alloc),
    };
}

fn sectionLess(_: void, a: SectionView, b: SectionView) bool {
    return std.mem.lessThan(u8, a.path(), b.path());
}

fn targetLess(_: void, a: *const Node, b: *const Node) bool {
    if (a.target_n != b.target_n) return a.target_n < b.target_n;
    return std.mem.lessThan(u8, a.op, b.op);
}

fn wantfileView(alloc: std.mem.Allocator, path: []const u8, nodes: []const *const Node) !WantfileView {
    const sorted = try alloc.dupe(*const Node, nodes);
    std.mem.sort(*const Node, sorted, {}, targetLess);
    const targets = try alloc.alloc(TargetView, sorted.len);
    var built: usize = 0;
    var cached: usize = 0;
    var failed: usize = 0;
    for (sorted, 0..) |n, i| {
        targets[i] = .{ .node = n, .output = try targetLabel(alloc, path, n), .n = n.target_n };
        switch (n.state) {
            .ok => if (n.computed_by != null) {
                cached += 1;
            } else {
                built += 1;
            },
            .failed => failed += 1,
            else => {},
        }
    }
    return .{ .path = path, .targets = targets, .built = built, .cached = cached, .failed = failed };
}

/// targetLabel is the row label for a labelled job: a unit target's derived
/// output name, a multi target's `#N <outputs>`, a sink's `sink`, or the op.
fn targetLabel(alloc: std.mem.Allocator, wantfile: []const u8, node: *const Node) ![]const u8 {
    if (std.mem.eql(u8, node.op, exec.want_exec.OP_SINK)) {
        return alloc.dupe(u8, "sink");
    }
    if (node.is_target) {
        if (node.target_unit) {
            const base = std.fs.path.basename(wantfile);
            const name = if (std.mem.endsWith(u8, base, ".want")) base[0 .. base.len - ".want".len] else base;
            return alloc.dupe(u8, name);
        }
        if (node.target_out.len > 0) {
            return std.fmt.allocPrint(alloc, "#{d} {s}", .{ node.target_n, node.target_out });
        }
        return std.fmt.allocPrint(alloc, "#{d}", .{node.target_n});
    }
    return alloc.dupe(u8, node.op);
}

fn joinPath(alloc: std.mem.Allocator, prefix: []const u8, path: []const u8) ![]const u8 {
    if (prefix.len == 0) return alloc.dupe(u8, path);
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix, path });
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
        testNode(.failed, "vm.amd64", &.{}),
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

test "isTransferOp recognizes only the hooked download ops" {
    const download = exec.io_exec.download;
    try testing.expect(isTransferOp(download.OP_FILE));
    try testing.expect(isTransferOp(download.OP_TREE));
    // The other downloads do not hook a transfer state (yet), and no other
    // op does.
    try testing.expect(!isTransferOp(download.OP_OCI_IMAGE));
    try testing.expect(!isTransferOp(download.OP_GIT_COMMIT_TREE));
    try testing.expect(!isTransferOp(download.OP_CHECKED));
    try testing.expect(!isTransferOp("mvm.apply"));
    try testing.expect(!isTransferOp("want.build"));
}

test "stateOf classifies spawned, queued, running, ok, application errors, and faults" {
    const AnyValue = @TypeOf(@as(sys.JobInfo, undefined).task.input);
    const done_at = std.Io.Timestamp.fromNanoseconds(0);

    try testing.expectEqual(State.spawned, stateOf(.{ .spawned = .{ .spawned_at = done_at } }));
    // A running job that is not parked in a claim is running...
    try testing.expectEqual(State.running, stateOf(.{ .running = .{
        .spawned_at = done_at,
        .running_at = done_at,
        .queued_acc = std.Io.Duration.zero,
        .queuing_since = null,
    } }));
    // ...and one parked in a claim reads as queued.
    try testing.expectEqual(State.queued, stateOf(.{ .running = .{
        .spawned_at = done_at,
        .running_at = done_at,
        .queued_acc = std.Io.Duration.zero,
        .queuing_since = done_at,
    } }));

    try testing.expectEqual(State.ok, stateOf(.{ .done = .{
        .spawned_at = done_at,
        .running_at = done_at,
        .queued_acc = std.Io.Duration.zero,
        .result = .{ .ok = .{ .value = std.mem.zeroes(AnyValue) } },
        .done_at = done_at,
    } }));
    try testing.expectEqual(State.failed, stateOf(.{ .done = .{
        .spawned_at = done_at,
        .running_at = done_at,
        .queued_acc = std.Io.Duration.zero,
        .result = .{ .err = std.mem.zeroes(AnyValue) },
        .done_at = done_at,
    } }));
    try testing.expectEqual(State.failed, stateOf(.{ .done = .{
        .spawned_at = done_at,
        .running_at = done_at,
        .queued_acc = std.Io.Duration.zero,
        .result = error.Canceled,
        .done_at = done_at,
    } }));
}

test "computedBy reports the cached producer and nothing otherwise" {
    const AnyValue = @TypeOf(@as(sys.JobInfo, undefined).task.input);
    const done_at = std.Io.Timestamp.fromNanoseconds(0);
    const producer = sys.FQJobID{ .created_at = 3, .random = 4 };

    try testing.expectEqual(@as(?sys.FQJobID, null), computedBy(.{ .spawned = .{ .spawned_at = done_at } }));
    try testing.expectEqual(@as(?sys.FQJobID, null), computedBy(.{ .running = .{
        .spawned_at = done_at,
        .running_at = done_at,
        .queued_acc = std.Io.Duration.zero,
        .queuing_since = null,
    } }));

    // A value served from the cache names the job that computed it.
    try testing.expectEqual(producer, computedBy(.{ .done = .{
        .spawned_at = done_at,
        .running_at = done_at,
        .queued_acc = std.Io.Duration.zero,
        .result = .{ .ok = .{
            .value = std.mem.zeroes(AnyValue),
            .computed_by = producer,
        } },
        .done_at = done_at,
    } }).?);

    // A value this job computed, and any failure, name nobody.
    try testing.expectEqual(@as(?sys.FQJobID, null), computedBy(.{ .done = .{
        .spawned_at = done_at,
        .running_at = done_at,
        .queued_acc = std.Io.Duration.zero,
        .result = .{ .ok = .{ .value = std.mem.zeroes(AnyValue) } },
        .done_at = done_at,
    } }));
    try testing.expectEqual(@as(?sys.FQJobID, null), computedBy(.{ .done = .{
        .spawned_at = done_at,
        .running_at = done_at,
        .queued_acc = std.Io.Duration.zero,
        .result = .{ .err = std.mem.zeroes(AnyValue) },
        .done_at = done_at,
    } }));
}

test "buildView groups by wantfile and joins submodule paths" {
    var sub_target = testNode(.running, "mvm.apply", &.{});
    sub_target.label = "x.want";
    sub_target.is_target = true;
    sub_target.target_unit = true;
    var sub_kids = [_]Node{sub_target};
    var sub_build = testNode(.running, "want.build", &sub_kids);
    sub_build.label = "vendor/bar/WANT";

    var root_target = testNode(.ok, "mvm.apply", &.{});
    root_target.label = "build/a.want";
    root_target.is_target = true;
    root_target.target_unit = true;
    var kids = [_]Node{ root_target, sub_build };
    var roots = [_]Node{testNode(.running, "want.build", &kids)};
    const snap = Snapshot{ .started_ms = 0, .now_ms = 1000, .roots = &roots };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const view = try buildView(arena.allocator(), &snap);

    try testing.expectEqual(@as(usize, 2), view.sections.len);
    try testing.expectEqualStrings("build/a.want", view.sections[0].path());
    try testing.expectEqualStrings("vendor/bar/WANT", view.sections[1].path());
    const sub = view.sections[1].submodule;
    try testing.expectEqual(@as(usize, 1), sub.sections.len);
    try testing.expectEqualStrings("vendor/bar/x.want", sub.sections[0].path());
}
