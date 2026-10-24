//! jsonout is `want build --json`/`want build-git --json`'s output: one JSON
//! object per line (JSON Lines) on stdout describing the build's job
//! lifecycle. The tty job tree is not rendered in this mode; the importer and
//! std.log diagnostics keep going to stderr, and a failed build's log dump
//! goes to stderr too, so stdout stays pure JSONL.
//!
//! The event stream is a replay derived from recorded state, not from when
//! observations happen. The reporter polls the live job tree and emits each
//! transition from the timestamps the job system records; a final sweep at the
//! end of the build emits anything the polls missed. A build that finished
//! before the first poll is therefore still replayed in full, and a job whose
//! result came from the task cache links its producer (`cached_from`) and
//! replays the producer's recorded subtree from the state dir.
//!
//! Wire format rules:
//!  - Tagged unions are a JSON object with exactly one field named for the
//!    active variant (`{"job_spawned":{...}}`); the client rejects objects
//!    with zero, two, or unknown variant fields. The nested `outcome` union
//!    (and any union field) follows the same rule.
//!  - Timestamps are ISO-8601 UTC strings with millisecond precision
//!    (`2026-10-19T18:45:12.345Z`).
//!  - `fqid`/`parent.fqid`/`cached_from.fqid` are the job's 32-hex-digit id
//!    (`sys.FQJobID.toString`).
//!  - `task`, the task `input`, and a result value are the raw packed bytes
//!    of the underlying `sys.Task`/`myc.AnyValue`, base64 (standard, padded):
//!    mycelium values are embedded in their canonical form, never decomposed
//!    into JSON objects.
//!
//! `readEvent` is the reference client: it parses one line back into an Event
//! and errors on any malformed union.
const std = @import("std");
const sys = @import("sys");
const myc = @import("mycelium");

/// Event is one line in the JSON output: a job lifecycle transition. Queuing
/// is not a state of its own: a running job reports it through queued_ms and
/// queuing_since.
pub const Event = union(enum) {
    job_spawned: JobSpawned,
    job_running: JobRunning,
    job_done: JobDone,

    /// ParentRel names this job's place in its parent: the parent's id and
    /// the job's handle (its index in the parent's children list, the value
    /// `ctx.spawn` returns). Both are set for a child; a root job has no
    /// ParentRel at all.
    pub const ParentRel = struct {
        fqid: JobID,
        handle: sys.Ctx.JobHandle,
    };

    pub const JobSpawned = struct {
        fqid: JobID,
        spawned_at: Timestamp,
        /// payload containing serialized Task bytes (which also have the op as SmallString).
        task: Bytes,
        /// just the op as a string, not the literal small string bytes.
        /// This is make it easier on the client
        op: []const u8,
        /// just the input to the task, this is an AnyValue, serialized.
        input: Bytes,
        /// parent relation, null for a root job.
        parent: ?ParentRel,
        /// limits is the limits spawned for the job.
        limits: sys.Cost,
    };

    pub const JobRunning = struct {
        fqid: JobID,
        running_at: Timestamp,
        /// queued_ms is the total time the job has spent queuing (parked in
        /// claims) before now, in milliseconds.
        queued_ms: u64,
        /// queuing_since is when the current wait in a claim began, or null
        /// while the job executes. Total time spent queuing = queued_ms plus
        /// the current wait, when one is in progress.
        queuing_since: ?Timestamp,
    };

    pub const JobDone = struct {
        fqid: JobID,
        done_at: Timestamp,
        /// queued_ms is the job's total time spent queuing over its life, in
        /// milliseconds.
        queued_ms: u64,
        outcome: Outcome,

        /// Outcome is the job's result. ok/err carry the result as its
        /// canonical mycelium bytes (see Bytes); sys_error names a system
        /// error (cancelled, timeout, &c).
        pub const Outcome = union(enum) {
            ok: Ok,
            err: Bytes,
            sys_error: []const u8,

            pub const Ok = struct {
                value: Bytes,
                /// cached_from links the job that computed this value when the
                /// result was served from the task cache. It carries the
                /// producer's id and transition times, but no task: a cache
                /// hit means the producer's task is byte-identical to this
                /// job's, so the client already has it.
                cached_from: ?CachedFrom,
                do_not_cache: bool,
            };
        };

        pub const CachedFrom = struct {
            fqid: JobID,
            spawned_at: Timestamp,
            /// The producer's run/finish times and total queue wait, from its
            /// persisted done record. Null when the record is absent (a state
            /// dir written before records existed); spawned_at always comes
            /// from the id itself.
            running_at: ?Timestamp,
            queued_ms: ?u64,
            done_at: ?Timestamp,
        };
    };
};

/// Timestamp is a job transition time, serialized as an ISO-8601 UTC string
/// with millisecond precision.
pub const Timestamp = struct {
    ts: std.Io.Timestamp,

    pub fn jsonStringify(self: *const @This(), jw: anytype) !void {
        var buf: [32]u8 = undefined;
        try jw.write(formatIso8601(&buf, self.ts));
    }

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
        const s = try std.json.innerParse([]const u8, alloc, source, options);
        return .{ .ts = parseIso8601(s) catch return error.UnexpectedToken };
    }
};

/// JobID is a job's FQJobID, serialized as its canonical 32-hex-digit name
/// (the same name the state dir uses).
pub const JobID = struct {
    id: sys.FQJobID,

    pub fn jsonStringify(self: *const @This(), jw: anytype) !void {
        const hex = self.id.toString();
        try jw.write(hex[0..]);
    }

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
        const s = try std.json.innerParse([]const u8, alloc, source, options);
        if (s.len != 32) return error.UnexpectedToken;
        const created_at = std.fmt.parseInt(u64, s[0..16], 16) catch return error.UnexpectedToken;
        const random = std.fmt.parseInt(u64, s[16..32], 16) catch return error.UnexpectedToken;
        return .{ .id = .{ .created_at = created_at, .random = random } };
    }
};

/// Bytes is raw bytes, serialized as a standard padded base64 string.
/// Mycelium values (a task's AnyValue input, a result value) are embedded in
/// this canonical form: their packed bytes, never a JSON decomposition.
pub const Bytes = struct {
    data: []const u8,

    pub fn jsonStringify(self: *const @This(), jw: anytype) !void {
        try jw.beginWriteRaw();
        errdefer jw.endWriteRaw();
        try jw.writer.writeByte('"');
        try std.base64.standard.Encoder.encodeWriter(jw.writer, self.data);
        try jw.writer.writeByte('"');
        jw.endWriteRaw();
    }

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
        const s = try std.json.innerParse([]const u8, alloc, source, options);
        const size = std.base64.standard.Decoder.calcSizeForSlice(s) catch return error.UnexpectedToken;
        const out = try alloc.alloc(u8, size);
        std.base64.standard.Decoder.decode(out, s) catch return error.UnexpectedToken;
        return .{ .data = out };
    }
};

/// writeEvent writes one event as a JSON line (a minified JSON object
/// followed by a newline). The caller is responsible for flushing.
pub fn writeEvent(writer: *std.Io.Writer, event: Event) !void {
    try std.json.Stringify.value(event, .{}, writer);
    try writer.writeByte('\n');
}

/// readEvent is the reference client for the JSONL stream: it parses one line
/// back into an Event, and errors on a malformed object. A tagged union is
/// only valid when exactly one of its variant fields is set; the std parser
/// enforces that for both `Event` and the nested `outcome`, so `{}`, a
/// two-variant object, an unknown variant, or a bad payload is an error.
pub fn readEvent(alloc: std.mem.Allocator, line: []const u8) !std.json.Parsed(Event) {
    return std.json.parseFromSlice(Event, alloc, line, .{});
}

// -- reporter ------------------------------------------------------------

/// Status is a job's position in the lifecycle, in order.
const Status = enum(u2) {
    spawned = 0,
    running = 1,
    done = 2,
};

/// Reporter writes the build's JSONL event stream to one file (stdout in
/// production). It subscribes to a Monitor over the build's root job: each job
/// transition Monitor observes is emitted once, backfilled from the recorded
/// timestamps, so a build that finishes before the first observation still
/// produces the complete replay. Cached results link their producer and replay
/// the producer's recorded subtree. The final sweep after Monitor is stopped
/// emits anything the observations missed. All writes happen on Monitor's poll
/// fiber or on the caller of finish (after Monitor is stopped), so there is
/// only ever one writer at a time; the output file is flushed after every
/// event.
pub const Reporter = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    system: *sys.System,
    /// root is the build's root job; the reporter walks its descendants.
    root: *sys.Job,
    out: std.Io.File.Writer,
    /// seen records the last lifecycle status whose events were emitted for
    /// each job (live or replayed), so a transition is written exactly once.
    seen: std.AutoHashMapUnmanaged(sys.FQJobID, Status) = .empty,
    /// producers maps a cache producer to the cached_from link already
    /// resolved for it; its presence means the producer's subtree was already
    /// replayed (or its record was already determined to be absent).
    producers: std.AutoHashMapUnmanaged(sys.FQJobID, ?Event.JobDone.CachedFrom) = .empty,
    /// monitor is the shared job-tree observer. It replaces the reporter's own
    /// poll loop: every job transition it observes becomes one onMonitorChange
    /// call.
    monitor: ?*sys.Monitor = null,
    /// pending is the producer tree resolveProducer loaded (from the emit
    /// arena) and replayProducer has not consumed yet; only used between the
    /// two calls in one emit, so the arena reclaims it at emit end.
    pending: ?*sys.Job = null,
    finished: std.atomic.Value(bool) = .init(false),

    /// start allocates a reporter, subscribes it to a Monitor over `root`, and
    /// starts observing. The caller must stop it with finish (deinit also
    /// finishes).
    pub fn start(
        alloc: std.mem.Allocator,
        io: std.Io,
        system: *sys.System,
        root: *sys.Job,
        file: std.Io.File,
    ) !*Reporter {
        const self = try alloc.create(Reporter);
        errdefer alloc.destroy(self);
        const buf = try alloc.alloc(u8, 4096);
        errdefer alloc.free(buf);
        self.* = .{
            .io = io,
            .alloc = alloc,
            .system = system,
            .root = root,
            .out = std.Io.File.Writer.init(file, io, buf),
        };

        const monitor = try alloc.create(sys.Monitor);
        errdefer alloc.destroy(monitor);
        monitor.* = sys.Monitor.init(io, std.heap.ArenaAllocator.init(alloc));
        errdefer monitor.deinit();
        try monitor.onChange(self, onMonitorChange);
        try monitor.addJob(root);
        self.monitor = monitor;
        return self;
    }

    /// finish stops Monitor (so no callback can fire again), runs one final
    /// replay sweep (emitting every transition not yet written, including the
    /// trailing job_done events), and flushes. Idempotent.
    pub fn finish(self: *Reporter) void {
        if (self.finished.swap(true, .acq_rel)) return;
        if (self.monitor) |monitor| monitor.deinit();
        self.sweep();
        self.out.interface.flush() catch {};
    }

    /// deinit finishes (if the caller did not) and frees the reporter.
    pub fn deinit(self: *Reporter) void {
        if (!self.finished.load(.acquire)) self.finish();
        if (self.monitor) |monitor| self.alloc.destroy(monitor);
        self.seen.deinit(self.alloc);
        self.producers.deinit(self.alloc);
        self.alloc.free(self.out.interface.buffer);
        self.alloc.destroy(self);
    }

    /// onMonitorChange is Monitor's change callback: it emits the lifecycle
    /// transitions the changed job has reached. It runs on Monitor's poll
    /// fiber, so it shields itself (a cancellation mid-line would corrupt the
    /// stream) and relies on Monitor having been stopped before the final
    /// sweep runs.
    fn onMonitorChange(userdata: *anyopaque, change: sys.Monitor.Change) void {
        const self: *Reporter = @ptrCast(@alignCast(userdata));
        sys.beginShield();
        defer sys.endShield();

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const parent: ?sys.FQJobID = if (change.job.parent) |p| p.fqid else null;
        self.emitLive(arena.allocator(), change.job, change.info, parent);
        self.out.interface.flush() catch {};
    }

    /// sweep writes every transition not yet emitted by walking the live tree
    /// directly. It runs once, after Monitor has stopped, to catch a
    /// transition that happened after the last observation. A sweep is shielded
    /// from cancellation so finish cannot tear an event mid-line.
    fn sweep(self: *Reporter) void {
        sys.beginShield();
        defer sys.endShield();

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        self.walkLive(arena.allocator(), self.root, null);
        self.out.interface.flush() catch {};
    }

    /// walkLive emits the live subtree of `job` and recurses into children.
    fn walkLive(self: *Reporter, arena: std.mem.Allocator, job: *sys.Job, parent: ?sys.FQJobID) void {
        const info = job.info();
        self.emitLive(arena, job, info, parent);
        const kids = childrenOf(arena, job, self.io) catch return;
        for (kids) |child| self.walkLive(arena, child, info.fqid);
    }

    /// emitLive writes the transitions of one live job that have not been
    /// written yet: on the first sighting every status reached so far (so a
    /// job already finished replays spawned -> running -> done), later
    /// sightings only the transitions crossed since. A running job that is
    /// parked in a claim is still running; its wait is carried by the running
    /// event's queuing_since.
    fn emitLive(self: *Reporter, arena: std.mem.Allocator, job: *sys.Job, info: sys.JobInfo, parent: ?sys.FQJobID) void {
        const current = statusOf(info.state);
        const last: ?Status = self.seen.get(info.fqid);
        if (last == null) {
            self.emitSpawned(job, info, parent);
            // A first sighting reveals only the current state. For a done job,
            // running_at says whether it ran; its total queue wait comes from
            // the recorded outcome.
            switch (info.state) {
                .spawned => {},
                .running => |r| self.emitRunning(info, r),
                .done => |d| {
                    if (d.running_at.nanoseconds != 0) {
                        self.write(.{ .job_running = .{
                            .fqid = .{ .id = info.fqid },
                            .running_at = .{ .ts = d.running_at },
                            .queued_ms = msOf(d.queued_acc),
                            .queuing_since = null,
                        } });
                    }
                    self.emitLiveDone(arena, info);
                },
            }
        } else if (last.? != current) {
            switch (info.state) {
                .spawned => {},
                .running => |r| self.emitRunning(info, r),
                .done => self.emitLiveDone(arena, info),
            }
        }
        self.seen.put(self.alloc, info.fqid, current) catch {};
    }

    /// emitRunning writes a live job's job_running event. queuing_since is
    /// set while the job is parked in a claim, so a client can follow the
    /// current wait; queued_ms is everything queued before it.
    fn emitRunning(self: *Reporter, info: sys.JobInfo, r: sys.JobInfo.Running) void {
        self.write(.{ .job_running = .{
            .fqid = .{ .id = info.fqid },
            .running_at = .{ .ts = r.running_at },
            .queued_ms = msOf(r.queued_acc),
            .queuing_since = if (r.queuing_since) |ts| Timestamp{ .ts = ts } else null,
        } });
    }

    /// emitSpawned writes a live job's job_spawned event from its task, its
    /// spawn limit, and the walker's parent relation. task/input are stack
    /// references into the local copies below; both live until write() is
    /// done with them.
    fn emitSpawned(self: *Reporter, job: *sys.Job, info: sys.JobInfo, parent: ?sys.FQJobID) void {
        var task = info.task;
        var input = task.input;
        self.write(.{ .job_spawned = .{
            .fqid = .{ .id = info.fqid },
            .spawned_at = .{ .ts = spawnedAt(info.state) },
            .task = .{ .data = taskBytes(&task) },
            .op = opName(&task),
            .input = .{ .data = myc.asBytes(myc.AnyValue, &input) },
            .parent = if (parent) |p| .{ .fqid = .{ .id = p }, .handle = job.parent_handle } else null,
            .limits = job.limit,
        } });
    }

    /// emitLiveDone writes a live job's job_done. A cached result links its
    /// producer, and the producer's recorded subtree is replayed right after
    /// the line that links it.
    fn emitLiveDone(self: *Reporter, arena: std.mem.Allocator, info: sys.JobInfo) void {
        const done = switch (info.state) {
            .done => |d| d,
            else => return,
        };
        var producer: ?sys.FQJobID = null;
        // The result bytes alias this copy until write() consumed them.
        var value: myc.AnyValue = undefined;
        const outcome: Event.JobDone.Outcome = if (done.result) |res| switch (res) {
            .ok => |ok| blk: {
                value = ok.value;
                const link: ?Event.JobDone.CachedFrom = if (ok.computed_by) |p| link: {
                    producer = p;
                    break :link self.resolveProducer(arena, p);
                } else null;
                break :blk .{ .ok = .{
                    .value = .{ .data = myc.asBytes(myc.AnyValue, &value) },
                    .cached_from = link,
                    .do_not_cache = ok.do_not_cache,
                } };
            },
            .err => |av| blk: {
                value = av;
                break :blk .{ .err = .{ .data = myc.asBytes(myc.AnyValue, &value) } };
            },
        } else |err| .{ .sys_error = @errorName(err) };

        self.write(.{ .job_done = .{
            .fqid = .{ .id = info.fqid },
            .done_at = .{ .ts = done.done_at },
            .queued_ms = msOf(done.queued_acc),
            .outcome = outcome,
        } });
        if (producer) |p| self.replayProducer(arena, p);
    }

    /// resolveProducer returns the cached_from link for a cache producer,
    /// loading the producer's recorded tree if it has not been loaded yet.
    /// A producer whose record is absent or unreadable still links by id and
    /// spawn time (the id encodes it).
    fn resolveProducer(self: *Reporter, arena: std.mem.Allocator, producer: sys.FQJobID) ?Event.JobDone.CachedFrom {
        if (self.producers.get(producer)) |cached| return cached;
        const tree = self.system.loadJob(producer, arena) catch return fallbackLink(producer);
        const rec = tree.done_record orelse {
            tree.deinit();
            return fallbackLink(producer);
        };
        // The tree stays loaded until replayProducer runs, so its events can
        // be emitted after the done line that links it.
        self.pending = tree;
        return linkFromRecord(producer, rec);
    }

    /// replayProducer walks a producer's recorded subtree (loaded by
    /// resolveProducer) and emits the events the producer's jobs would have
    /// emitted; its scratch dirs are closed here and the sweep arena reclaims
    /// the tree once the sweep's events have gone out stdout. The producer
    /// itself is represented by its cached_from link; its children and their
    /// descendants are emitted in full (a task is only redundant for the
    /// producer, whose task equals the hitting job's).
    fn replayProducer(self: *Reporter, arena: std.mem.Allocator, producer: sys.FQJobID) void {
        const tree = self.pending orelse return;
        self.pending = null;
        // The tree was loaded into the sweep arena: deinit closes its scratch
        // dirs, and the arena reclaims every loaded job in one batch once the
        // sweep's events have gone out to stdout.
        defer tree.deinit();
        // Mark before walking: a producer referenced twice replays once.
        self.producers.put(self.alloc, producer, linkFromTree(tree, producer)) catch {};

        const kids = childrenOf(arena, tree, self.io) catch return;
        for (kids) |child| self.emitRecorded(arena, child, producer);
    }

    /// emitRecorded emits a restored job's full lifecycle from its persisted
    /// done record, then recurses into its recorded children. A restored job
    /// whose record is absent (or that was already emitted) is skipped.
    fn emitRecorded(self: *Reporter, arena: std.mem.Allocator, job: *sys.Job, parent: sys.FQJobID) void {
        if (self.seen.contains(job.fqid)) return;
        const rec = job.done_record orelse return;

        var task = job.task;
        var input = task.input;
        self.write(.{ .job_spawned = .{
            .fqid = .{ .id = job.fqid },
            .spawned_at = .{ .ts = rec.spawned_at },
            .task = .{ .data = taskBytes(&task) },
            .op = opName(&task),
            .input = .{ .data = myc.asBytes(myc.AnyValue, &input) },
            .parent = .{ .fqid = .{ .id = parent }, .handle = job.parent_handle },
            .limits = job.limit,
        } });
        if (rec.running_at.nanoseconds != 0) {
            self.write(.{ .job_running = .{
                .fqid = .{ .id = job.fqid },
                .running_at = .{ .ts = rec.running_at },
                .queued_ms = msOf(rec.queued_acc),
                .queuing_since = null,
            } });
        }

        // Resolve the outcome's cached_from link before writing the line that
        // carries it; the linked subtree replays right after the line.
        var producer: ?sys.FQJobID = null;
        // The result bytes alias this copy until write() consumed them.
        var value: myc.AnyValue = undefined;
        const outcome: Event.JobDone.Outcome = switch (rec.outcome) {
            .ok => |ok| blk: {
                value = ok.value;
                const link: ?Event.JobDone.CachedFrom = if (ok.computed_by) |p| link: {
                    producer = p;
                    break :link self.resolveProducer(arena, p);
                } else null;
                break :blk .{ .ok = .{
                    .value = .{ .data = myc.asBytes(myc.AnyValue, &value) },
                    .cached_from = link,
                    .do_not_cache = ok.do_not_cache,
                } };
            },
            .err => |av| blk: {
                value = av;
                break :blk .{ .err = .{ .data = myc.asBytes(myc.AnyValue, &value) } };
            },
            .sys_error => |s| .{ .sys_error = s.name() },
        };
        self.write(.{ .job_done = .{
            .fqid = .{ .id = job.fqid },
            .done_at = .{ .ts = rec.done_at },
            .queued_ms = msOf(rec.queued_acc),
            .outcome = outcome,
        } });
        self.seen.put(self.alloc, job.fqid, .done) catch {};

        if (producer) |p| self.replayProducer(arena, p);
        const kids = childrenOf(arena, job, self.io) catch return;
        for (kids) |kid| self.emitRecorded(arena, kid, job.fqid);
    }

    /// write emits one event, best-effort: a closed stdout or a full disk
    /// must not fail the build (and the seen map still advances).
    fn write(self: *Reporter, event: Event) void {
        writeEvent(&self.out.interface, event) catch {};
    }
};

/// childrenOf copies a job's child pointers under the children lock, so the
/// walk never races an append. The slice is owned by `alloc`.
fn childrenOf(alloc: std.mem.Allocator, job: *sys.Job, io: std.Io) ![]*sys.Job {
    job.children_lock.lockUncancelable(io);
    defer job.children_lock.unlock(io);
    const ch = job.children orelse return &.{};
    if (ch.jobs.items.len == 0) return &.{};
    const kids = try alloc.alloc(*sys.Job, ch.jobs.items.len);
    @memcpy(kids, ch.jobs.items);
    return kids;
}

/// taskBytes exposes a Task's canonical bytes: the op name followed by the
/// AnyValue input, with no struct padding (see myc.asBytes). This is the
/// serialized task the events embed.
fn taskBytes(task: *sys.Task) []const u8 {
    return myc.asBytes(sys.Task, task);
}

/// opName returns a task's op as a plain string, sliced from the task itself
/// (the slice aliases the caller's task bytes and must not outlive them).
fn opName(task: *const sys.Task) []const u8 {
    return std.mem.asBytes(task)[0..task.op_name.len];
}

const JobState = @TypeOf(@as(sys.JobInfo, undefined).state);

fn statusOf(state: JobState) Status {
    return switch (state) {
        .spawned => .spawned,
        .running => .running,
        .done => .done,
    };
}

fn spawnedAt(state: JobState) std.Io.Timestamp {
    return switch (state) {
        .spawned => |s| s.spawned_at,
        .running => |r| r.spawned_at,
        .done => |d| d.spawned_at,
    };
}

/// msOf converts an accumulated queuing duration to whole milliseconds (the
/// wire's timestamp precision). A negative delta (a clock going backwards) is
/// clamped to zero.
fn msOf(d: std.Io.Duration) u64 {
    if (d.nanoseconds <= 0) return 0;
    return @intCast(@divTrunc(d.nanoseconds, std.time.ns_per_ms));
}

/// optTimestamp drops the zero timestamps a never-reached transition carries,
/// so the stream never claims a time-zero run or finish.
fn optTimestamp(ts: std.Io.Timestamp) ?Timestamp {
    return if (ts.nanoseconds == 0) null else .{ .ts = ts };
}

/// fallbackLink links a cache producer whose record is not loadable: the id
/// is the producer's identity, and it encodes the spawn time; the later
/// transitions and the queue wait are unknown and stay null.
fn fallbackLink(producer: sys.FQJobID) Event.JobDone.CachedFrom {
    return .{
        .fqid = .{ .id = producer },
        .spawned_at = .{ .ts = std.Io.Timestamp.fromNanoseconds(@as(i96, @intCast(producer.created_at)) * std.time.ns_per_ms) },
        .running_at = null,
        .queued_ms = null,
        .done_at = null,
    };
}

fn linkFromRecord(producer: sys.FQJobID, rec: sys.DoneRecord) Event.JobDone.CachedFrom {
    return .{
        .fqid = .{ .id = producer },
        .spawned_at = .{ .ts = rec.spawned_at },
        .running_at = optTimestamp(rec.running_at),
        .queued_ms = msOf(rec.queued_acc),
        .done_at = optTimestamp(rec.done_at),
    };
}

fn linkFromTree(tree: *sys.Job, producer: sys.FQJobID) ?Event.JobDone.CachedFrom {
    const rec = tree.done_record orelse return null;
    return linkFromRecord(producer, rec);
}

// -- formatting ----------------------------------------------------------

/// formatIso8601 renders a real-clock timestamp as
/// `YYYY-MM-DDTHH:MM:SS.mmmZ`. Sub-millisecond precision is dropped.
fn formatIso8601(buf: []u8, ts: std.Io.Timestamp) []const u8 {
    const total_ms = ts.toMilliseconds();
    if (total_ms < 0) return "1970-01-01T00:00:00.000Z";
    const secs: u64 = @intCast(@divFloor(total_ms, 1000));
    const ms: u64 = @intCast(@mod(total_ms, 1000));
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = secs };
    const epoch_day = epoch_seconds.getEpochDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        ms,
    }) catch "1970-01-01T00:00:00.000Z";
}

/// parseIso8601 parses formatIso8601's exact shape back to a Timestamp.
fn parseIso8601(s: []const u8) !std.Io.Timestamp {
    if (s.len != 24) return error.InvalidTimestamp;
    if (s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':' or s[19] != '.' or s[23] != 'Z') {
        return error.InvalidTimestamp;
    }
    const year = try std.fmt.parseInt(u16, s[0..4], 10);
    const month = try std.fmt.parseInt(u8, s[5..7], 10);
    const day = try std.fmt.parseInt(u8, s[8..10], 10);
    const hour = try std.fmt.parseInt(u8, s[11..13], 10);
    const minute = try std.fmt.parseInt(u8, s[14..16], 10);
    const second = try std.fmt.parseInt(u8, s[17..19], 10);
    const ms = try std.fmt.parseInt(u16, s[20..23], 10);
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) {
        return error.InvalidTimestamp;
    }
    const days = daysFromCivil(year, month, day);
    const secs: i64 = days * 86400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
    return .fromNanoseconds(@as(i96, secs) * std.time.ns_per_s + @as(i96, ms) * std.time.ns_per_ms);
}

/// daysFromCivil converts a civil date to days since 1970-01-01 (Howard
/// Hinnant's algorithm), the inverse of std.time.epoch's civil fields.
fn daysFromCivil(y: i64, m: u32, d: u32) i64 {
    const yy: i64 = if (m <= 2) y - 1 else y;
    const era: i64 = @divFloor(yy, 400);
    const yoe: i64 = yy - era * 400;
    const doy: i64 = @intCast((153 * (if (m > 2) m - 3 else m + 9) + 2) / 5 + d - 1);
    const doe: i64 = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

// -- tests ---------------------------------------------------------------

const testing = std.testing;
const exec = @import("exec");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");

test "timestamps format and parse as ISO-8601 milliseconds" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("1970-01-01T00:00:01.000Z", formatIso8601(&buf, .fromNanoseconds(1000 * std.time.ns_per_ms)));
    try testing.expectEqualStrings("2026-10-19T18:45:12.345Z", formatIso8601(&buf, .fromNanoseconds(1_792_435_512_345 * std.time.ns_per_ms)));
    try testing.expectEqualStrings("1970-01-01T00:00:01.000Z", formatIso8601(&buf, .fromNanoseconds(1_000_999_999)));

    // Parse is the inverse at millisecond precision.
    const parsed = try parseIso8601("2026-10-19T18:45:12.345Z");
    try testing.expectEqual(@as(i64, 1_792_435_512_345), parsed.toMilliseconds());
    try testing.expectError(error.InvalidTimestamp, parseIso8601("2026-10-19 18:45:12.345Z"));
    try testing.expectError(error.InvalidTimestamp, parseIso8601(""));
}

test "a running event serializes to one single-field JSON line" {
    const alloc = testing.allocator;
    const event = Event{ .job_running = .{
        .fqid = .{ .id = .{ .created_at = 0x12, .random = 0x34 } },
        .running_at = .{ .ts = std.Io.Timestamp.fromNanoseconds(1000 * std.time.ns_per_ms) },
        .queued_ms = 5,
        .queuing_since = .{ .ts = std.Io.Timestamp.fromNanoseconds(2000 * std.time.ns_per_ms) },
    } };
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    try writeEvent(&out.writer, event);
    try testing.expectEqualStrings(
        "{\"job_running\":{\"fqid\":\"00000000000000120000000000000034\"," ++
            "\"running_at\":\"1970-01-01T00:00:01.000Z\",\"queued_ms\":5," ++
            "\"queuing_since\":\"1970-01-01T00:00:02.000Z\"}}\n",
        out.written(),
    );
}

test "events round-trip through the reference client" {
    const alloc = testing.allocator;

    const op_name = try myccanon.SmallString.init("mvm.apply");
    var task = sys.Task{
        .op_name = op_name,
        .input = .{ .ref = .{ .cid = 0xaa }, ._type = .{ .ref = .{ .cid = 0xe1 }, .type2 = .{ .code = .ANY, .data = 0 } } },
    };
    var task_input = task.input;
    const fqid = sys.FQJobID{ .created_at = 0x1234, .random = 0x5678 };
    const parent = sys.FQJobID{ .created_at = 1, .random = 2 };
    var result_value = myc.AnyValue{ .ref = .{ .cid = 0xbb }, ._type = .{ .ref = .{ .cid = 0xe1 }, .type2 = .{ .code = .ANY, .data = 0 } } };

    const events = [_]Event{
        .{ .job_spawned = .{
            .fqid = .{ .id = fqid },
            .spawned_at = .{ .ts = .fromNanoseconds(1000 * std.time.ns_per_ms) },
            .task = .{ .data = myc.asBytes(sys.Task, &task) },
            .op = op_name.str(),
            .input = .{ .data = myc.asBytes(myc.AnyValue, &task_input) },
            .parent = .{ .fqid = .{ .id = parent }, .handle = 3 },
            .limits = .{ .memory = 1 << 30, .cpu = 2_000_000, .timeout = 60 },
        } },
        .{ .job_running = .{
            .fqid = .{ .id = fqid },
            .running_at = .{ .ts = .fromNanoseconds(3000 * std.time.ns_per_ms) },
            .queued_ms = 250,
            .queuing_since = .{ .ts = .fromNanoseconds(3200 * std.time.ns_per_ms) },
        } },
        .{ .job_done = .{
            .fqid = .{ .id = fqid },
            .done_at = .{ .ts = .fromNanoseconds(4000 * std.time.ns_per_ms) },
            .queued_ms = 300,
            .outcome = .{ .ok = .{
                .value = .{ .data = myc.asBytes(myc.AnyValue, &result_value) },
                .cached_from = .{
                    .fqid = .{ .id = parent },
                    .spawned_at = .{ .ts = .fromNanoseconds(500 * std.time.ns_per_ms) },
                    .running_at = .{ .ts = .fromNanoseconds(700 * std.time.ns_per_ms) },
                    .queued_ms = 120,
                    .done_at = .{ .ts = .fromNanoseconds(900 * std.time.ns_per_ms) },
                },
                .do_not_cache = true,
            } },
        } },
        .{ .job_done = .{
            .fqid = .{ .id = fqid },
            .done_at = .{ .ts = .fromNanoseconds(5000 * std.time.ns_per_ms) },
            .queued_ms = 0,
            .outcome = .{ .sys_error = "Canceled" },
        } },
    };

    for (events) |event| {
        var out = std.Io.Writer.Allocating.init(alloc);
        defer out.deinit();
        try writeEvent(&out.writer, event);
        // Exactly one line per event.
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\n"));

        var parsed = try readEvent(alloc, out.written());
        defer parsed.deinit();
        switch (parsed.value) {
            .job_spawned => |got| {
                try testing.expectEqual(fqid, got.fqid.id);
                try testing.expectEqual(@as(usize, @divTrunc(@bitSizeOf(sys.Task), 8)), got.task.data.len);
                try testing.expectEqualStrings("mvm.apply", got.op);
                try testing.expectEqual(@as(usize, myc.ANY_VALUE_BYTES), got.input.data.len);
                try testing.expectEqual(parent, got.parent.?.fqid.id);
                try testing.expectEqual(@as(sys.Ctx.JobHandle, 3), got.parent.?.handle);
                try testing.expectEqual(@as(u64, 1 << 30), got.limits.memory);
                try testing.expectEqual(@as(u64, 2_000_000), got.limits.cpu);
                try testing.expectEqual(@as(u64, 60), got.limits.timeout);
                try testing.expectEqual(@as(i64, 1000), got.spawned_at.ts.toMilliseconds());
            },
            .job_running => |got| {
                try testing.expectEqual(@as(i64, 3000), got.running_at.ts.toMilliseconds());
                try testing.expectEqual(@as(u64, 250), got.queued_ms);
                try testing.expectEqual(@as(i64, 3200), got.queuing_since.?.ts.toMilliseconds());
            },
            .job_done => |got| switch (got.outcome) {
                .ok => |ok| {
                    try testing.expectEqual(@as(usize, myc.ANY_VALUE_BYTES), ok.value.data.len);
                    var av: myc.AnyValue = undefined;
                    @memcpy(std.mem.asBytes(&av)[0..myc.ANY_VALUE_BYTES], ok.value.data);
                    try testing.expectEqual(@as(u256, 0xbb), av.ref.cid);
                    try testing.expectEqual(@as(u256, 0xe1), av._type.ref.cid);
                    try testing.expectEqual(myc.TypeCode.ANY, av._type.type2.code);
                    try testing.expect(ok.do_not_cache);
                    try testing.expectEqual(@as(u64, 300), got.queued_ms);
                    const link = ok.cached_from.?;
                    try testing.expectEqual(parent, link.fqid.id);
                    try testing.expectEqual(@as(i64, 500), link.spawned_at.ts.toMilliseconds());
                    try testing.expectEqual(@as(i64, 700), link.running_at.?.ts.toMilliseconds());
                    try testing.expectEqual(@as(u64, 120), link.queued_ms.?);
                    try testing.expectEqual(@as(i64, 900), link.done_at.?.ts.toMilliseconds());
                },
                .sys_error => |name| try testing.expectEqualStrings("Canceled", name),
                .err => return error.UnexpectedOutcome,
            },
        }
    }
}

test "the reference client rejects invalid unions" {
    const alloc = testing.allocator;

    // No variant field.
    try testing.expectError(error.UnexpectedToken, readEvent(alloc, "{}"));

    // Two variant fields.
    try testing.expectError(error.UnexpectedToken, readEvent(
        alloc,
        "{\"job_running\":{\"fqid\":\"00000000000000000000000000000000\"," ++
            "\"running_at\":\"1970-01-01T00:00:00.000Z\",\"queued_ms\":0,\"queuing_since\":null}," ++
            "\"job_done\":{\"fqid\":\"00000000000000000000000000000000\"," ++
            "\"done_at\":\"1970-01-01T00:00:00.000Z\",\"queued_ms\":0,\"outcome\":{\"sys_error\":\"Canceled\"}}}",
    ));

    // Unknown variant.
    try testing.expectError(error.UnknownField, readEvent(alloc, "{\"nope\":{}}"));

    // A valid line with an invalid nested outcome union: no field, then two.
    try testing.expectError(error.UnexpectedToken, readEvent(
        alloc,
        "{\"job_done\":{\"fqid\":\"00000000000000000000000000000000\"," ++
            "\"done_at\":\"1970-01-01T00:00:00.000Z\",\"queued_ms\":0,\"outcome\":{}}}",
    ));
    try testing.expectError(error.UnexpectedToken, readEvent(
        alloc,
        "{\"job_done\":{\"fqid\":\"00000000000000000000000000000000\"," ++
            "\"done_at\":\"1970-01-01T00:00:00.000Z\",\"queued_ms\":0," ++
            "\"outcome\":{\"sys_error\":\"Canceled\",\"err\":\"AA==\"}}}",
    ));

    // A valid line parses.
    var parsed = try readEvent(alloc, "{\"job_running\":{\"fqid\":\"00000000000000000000000000000000\"," ++
        "\"running_at\":\"1970-01-01T00:00:00.000Z\",\"queued_ms\":0,\"queuing_since\":null}}");
    defer parsed.deinit();
    switch (parsed.value) {
        .job_running => |got| {
            try testing.expectEqual(@as(i64, 0), got.running_at.ts.toMilliseconds());
            try testing.expectEqual(@as(?Timestamp, null), got.queuing_since);
        },
        else => return error.UnexpectedEvent,
    }
}

/// reporterLines runs a reporter over `root` writing to `tmp`, then returns
/// the file's complete contents. The caller owns the returned slice.
fn reporterLines(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, system: *sys.System, root: *sys.Job) ![]u8 {
    const io = system.io;
    var file = try tmp.dir.createFile(io, "events.jsonl", .{ .read = true });
    const rep = try Reporter.start(alloc, io, system, root, file);
    rep.finish();
    rep.deinit();
    const size = (try file.stat(io)).size;
    const data = try alloc.alloc(u8, @intCast(size));
    errdefer alloc.free(data);
    const got = try file.readPositionalAll(io, data, 0);
    file.close(io);
    return data[0..got];
}

/// parseLines parses every non-empty line of `data` into the caller's list.
fn parseLines(alloc: std.mem.Allocator, list: *std.ArrayList(std.json.Parsed(Event)), data: []const u8) !void {
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try list.append(alloc, try readEvent(alloc, line));
    }
}

test "the reporter replays a job that finished before its first sweep" {
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.fsstore.rw();
    const op_name = try myccanon.SmallString.init("mvm.identity");
    const input = try zigcelium.makeAnyValue([]const u8, system.io, rw.wo(), @as([]const u8, "replay"));
    const result = try system.spawn(rw.ro(), sys.Task{ .op_name = op_name, .input = input });
    const job = result[1];
    _ = try job.await();

    // The job is already done: everything comes from the replay sweep.
    const data = try reporterLines(alloc, &tmp, &system, job);
    defer alloc.free(data);

    var parsed: std.ArrayList(std.json.Parsed(Event)) = .empty;
    defer {
        for (parsed.items) |p| p.deinit();
        parsed.deinit(alloc);
    }
    try parseLines(alloc, &parsed, data);

    // A done job seen for the first time replays spawned -> running -> done;
    // queuing history is only the total the done event carries.
    try testing.expectEqual(@as(usize, 3), parsed.items.len);
    try testing.expect(std.meta.activeTag(parsed.items[0].value) == .job_spawned);
    try testing.expect(std.meta.activeTag(parsed.items[1].value) == .job_running);
    try testing.expect(std.meta.activeTag(parsed.items[2].value) == .job_done);
    for (parsed.items) |p| {
        const got_fqid = switch (p.value) {
            .job_spawned => |e| e.fqid.id,
            .job_running => |e| e.fqid.id,
            .job_done => |e| e.fqid.id,
        };
        try testing.expectEqual(job.fqid, got_fqid);
    }
    switch (parsed.items[0].value) {
        .job_spawned => |e| {
            try testing.expectEqual(@as(?Event.ParentRel, null), e.parent);
            try testing.expectEqual(@as(usize, @divTrunc(@bitSizeOf(sys.Task), 8)), e.task.data.len);
            try testing.expectEqualStrings("mvm.identity", e.op);
            try testing.expectEqual(@as(i64, job.spawned_at.toMilliseconds()), e.spawned_at.ts.toMilliseconds());
        },
        else => unreachable,
    }
}

test "a cache hit links its producer and replays the producer's tree" {
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.fsstore.rw();
    const op_name = try myccanon.SmallString.init("mvm.identity");
    const input = try zigcelium.makeAnyValue([]const u8, system.io, rw.wo(), @as([]const u8, "cached"));
    const task = sys.Task{ .op_name = op_name, .input = input };
    // A distinct task for the child, so it does not populate the producer's
    // cache entry: the producer must be the one the hit links to.
    const child_input = try zigcelium.makeAnyValue([]const u8, system.io, rw.wo(), @as([]const u8, "child"));
    const child_task = sys.Task{ .op_name = op_name, .input = child_input };

    // The producer: a root job whose result the task cache stores. It is
    // created unstarted so its child can be spawned and finished first (a done
    // job accepts no children), then run so it records its own outcome too.
    const producer = try system.alloc.create(sys.Job);
    producer.* = try sys.Job.init(&system, null, .init(producer, sys.Job.setupDir), rw.ro(), task, sys.FQJobID.init(system.io), try sys.hostCost());
    defer {
        producer.deinit();
        system.alloc.destroy(producer);
    }

    // A child of the producer, so the replay has a tree to walk. It finishes
    // before the producer does, so the producer's finish does not cancel it.
    const child_id = try producer.spawn(child_task, try sys.hostCost());
    const child = try producer.getChild(child_id);
    try child.start();
    _ = try child.await();

    try producer.start();
    _ = try producer.await();

    // A second identical job is served from the cache: its computed_by names
    // the producer.
    const hit = (try system.spawn(rw.ro(), task))[1];
    const hit_result = try hit.await();
    switch (hit_result) {
        .ok => |ok| try testing.expectEqual(producer.fqid, ok.computed_by.?),
        .err => return error.Unexpected,
    }

    const data = try reporterLines(alloc, &tmp, &system, hit);
    defer alloc.free(data);

    var parsed: std.ArrayList(std.json.Parsed(Event)) = .empty;
    defer {
        for (parsed.items) |p| p.deinit();
        parsed.deinit(alloc);
    }
    try parseLines(alloc, &parsed, data);

    // The hit's own four events carry the cached_from link...
    var hit_done = false;
    var replayed_child_spawn = false;
    var producer_spawned = false;
    for (parsed.items) |p| {
        switch (p.value) {
            .job_spawned => |e| {
                if (e.fqid.id == producer.fqid) producer_spawned = true;
                if (e.fqid.id == child.fqid) {
                    replayed_child_spawn = true;
                    try testing.expectEqual(producer.fqid, e.parent.?.fqid.id);
                    try testing.expectEqual(@as(sys.Ctx.JobHandle, 0), e.parent.?.handle);
                    try testing.expectEqualStrings("mvm.identity", e.op);
                }
            },
            .job_done => |e| {
                if (e.fqid.id != hit.fqid) continue;
                hit_done = true;
                switch (e.outcome) {
                    .ok => |ok| {
                        const link = ok.cached_from.?;
                        try testing.expectEqual(producer.fqid, link.fqid.id);
                        try testing.expect(link.running_at != null);
                        try testing.expect(link.done_at != null);
                    },
                    else => return error.UnexpectedOutcome,
                }
            },
            else => {},
        }
    }
    try testing.expect(hit_done);
    try testing.expect(replayed_child_spawn);
    // The producer itself is represented by the link: no duplicate task.
    try testing.expect(!producer_spawned);

    // The replayed child has its recorded lifecycle: spawned, running, done.
    var child_statuses: [3]bool = @splat(false);
    for (parsed.items) |p| {
        const fqid = switch (p.value) {
            .job_spawned => |e| e.fqid.id,
            .job_running => |e| e.fqid.id,
            .job_done => |e| e.fqid.id,
        };
        if (fqid != child.fqid) continue;
        child_statuses[
            @backingInt(switch (p.value) {
                .job_spawned => Status.spawned,
                .job_running => Status.running,
                .job_done => Status.done,
            })
        ] = true;
    }
    try testing.expect(child_statuses[@backingInt(Status.spawned)]);
    try testing.expect(child_statuses[@backingInt(Status.running)]);
    try testing.expect(child_statuses[@backingInt(Status.done)]);
}
