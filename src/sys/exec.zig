//! exec.zig owns the task cache and single-flight coordination for the job
//! system. It wraps a concrete executor (the `exec` package) behind the
//! `Backend` interface and drives the cache loop around it, so the concrete
//! executor never touches LMDB or the task cache.
//!
//! `System` drives `Executor`; `Job.runAsync` calls `System.execs.exec`. A
//! cache hit returns the stored result with `computed_by` naming the job that
//! produced it; `producerFor` is the reverse lookup (task -> producing job)
//! the job-log reader uses to find a cached task's logs.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const jobs = @import("job.zig");
const Ctx = @import("ctx.zig");
const stores = @import("stores");
const wantfs = @import("wantfs");
const lmdb = @import("lmdb");

const Cache = @import("cache.zig").Cache;
const SingleFlight = @import("singleflight.zig").SingleFlight;
pub const Outcome = @import("singleflight.zig").Outcome;

const System = sys.System;
const Task = jobs.Task;
const Result = jobs.Result;
const FQJobID = sys.FQJobID;

/// Backend is the interface a concrete executor implements. It is the old
/// sys.Executor vtable plus a usesCache probe, so this file never imports the
/// concrete executor.
pub const Backend = struct {
    userdata: *anyopaque,
    io: std.Io,
    /// init opens the backend's state under `dir`. `git` is the git import
    /// cache the wrapper opened in the shared LMDB environment; the backend
    /// borrows it (its deinit is a no-op) so the io executor needs no LMDB.
    init: *const fn (userdata: *anyopaque, dir: std.Io.Dir, git: wantfs.GitImporter.Cache) anyerror!void,
    deinit: *const fn (userdata: *anyopaque) void,
    exec: *const fn (userdata: *anyopaque, system: *System, ctx: *Ctx, task: Task) anyerror!Result,
    /// usesCache reports whether `task` is non-hermetic (a cache mount or a
    /// network interface) and so must not be cached.
    usesCache: *const fn (userdata: *anyopaque, ctx: *Ctx, op: []const u8, task: Task) bool,
};

/// Executor wraps a concrete executor with the persistent task cache and the
/// single-flight map. `System` drives this; the concrete executor never
/// touches LMDB or the cache.
pub const Executor = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    backend: Backend,
    cache: Cache = undefined,
    flight: SingleFlight = undefined,
    initialized: bool = false,

    /// wrap builds the erased-handle value System takes. The wrapper itself
    /// lives wherever the caller stores it (the System); the backend's state
    /// is caller-owned and released by the backend's deinit callback.
    pub fn wrap(alloc: std.mem.Allocator, io: std.Io, backend: Backend) Executor {
        return .{ .alloc = alloc, .io = io, .backend = backend };
    }

    /// init opens the task cache and single-flight map, then opens the
    /// backend's state. The io must be the System's io: jobs wait on the
    /// single-flight events with it (see the assert in System.init).
    pub fn init(self: *Executor, dir: std.Io.Dir, env: lmdb.Environment) !void {
        self.cache = try Cache.init(env);
        errdefer self.cache.deinit();
        self.flight = SingleFlight.init(self.alloc);
        errdefer self.flight.deinit();
        const git = try wantfs.GitImporter.Cache.init(env);
        try self.backend.init(self.backend.userdata, dir, git);
        errdefer self.backend.deinit(self.backend.userdata);
        self.initialized = true;
    }

    pub fn deinit(self: *Executor) void {
        if (!self.initialized) return;
        self.backend.deinit(self.backend.userdata);
        self.flight.deinit();
        self.cache.deinit();
    }

    /// exec runs one task through the cache and single-flight loop, then the
    /// backend. Only successful, hermetic results are stored. The backend
    /// marshals application errors into Result.err itself; a Zig error is a
    /// system error and is never cached.
    pub fn exec(self: *Executor, system: *System, jc: *Ctx, task: Task) anyerror!Result {
        // Copy the packed field out before slicing: a pointer into the packed
        // Task cannot coerce to a normal pointer in Zig 0.17.
        const task_op_name = task.op_name;
        const op = task_op_name.str();
        const uses_cache = self.backend.usesCache(self.backend.userdata, jc, op, task);
        const cacheable = !uses_cache;

        // First cache probe, deliberately outside the single-flight: a hit is
        // the common case and takes no synchronization.
        if (cacheable) {
            if (self.cacheLookup(op, jc.io, task)) |hit| {
                return .{ .ok = .{ .value = hit.result, .computed_by = hit.fqid } };
            }
        }

        // Collapse concurrent computations of the same Task. The flight's io
        // must be the System's io, never another handle: jobs wait on the
        // event with jc.io (see System.init's assert).
        const entry = try self.flight.begin(jc.io, task);
        defer entry.release(jc.io);

        if (!entry.leader) {
            // A follower blocks until the leader publishes, then returns the
            // leader's outcome verbatim. Its own cancellation unwinds without
            // disturbing the leader or other followers.
            const out = entry.wait(jc.io) catch |err| return err;
            return out.toResult();
        }

        // Leader: re-check the cache inside the synchronized context. A prior
        // leader may have completed and populated the cache between our first
        // probe and begin, so we must not recompute it.
        if (cacheable) {
            if (self.cacheLookup(op, jc.io, task)) |hit| {
                const cached: Result = .{ .ok = .{ .value = hit.result, .computed_by = hit.fqid } };
                entry.publish(jc.io, .{ .result = cached });
                return cached;
            }
        }

        const result = self.backend.exec(self.backend.userdata, system, jc, task);
        if (result) |raw| {
            var res = raw;
            // A task that read a cache mount depends on state outside the
            // store, so its result must never be cached. Mark the result so
            // executors that derive from it carry the mark forward.
            if (uses_cache and res == .ok) res.ok.do_not_cache = true;
            if (cacheable and res == .ok and !res.ok.do_not_cache) {
                self.cache.put(jc.io, task, jc.fqid(), res.ok.value) catch |err| {
                    logCacheError("put", err);
                };
            }
            // Followers did not run the task, so their own job has no logs
            // (and a do_not_cache result never reaches the persistent cache,
            // where producerFor could find the leader). The published copy
            // names this job as the result's producer, which is also how a
            // follower's log read finds the leader's job directory. The leader
            // keeps computed_by = null: it produced the value itself.
            if (res == .ok) {
                var shared = res;
                shared.ok.computed_by = jc.fqid();
                entry.publish(jc.io, .{ .result = shared });
            } else {
                entry.publish(jc.io, .{ .result = res });
            }
            return res;
        } else |err| {
            entry.publish(jc.io, .{ .failure = err });
            return err;
        }
    }

    /// producerFor returns the FQJobID the cache recorded for `task`, or null.
    /// This is the task -> JobID lookup that lets a cached job find the logs of
    /// the job that actually computed it.
    pub fn producerFor(self: *Executor, alloc: std.mem.Allocator, io: std.Io, task: Task) ?FQJobID {
        const hit = self.cache.get(alloc, io, task) catch return null;
        if (hit) |e| return e.fqid;
        return null;
    }

    /// cacheLookup probes the persistent cache for `task`, logging a hit. A
    /// failed read is treated as a miss (best-effort, matching Cache's
    /// contract): the op still executes.
    fn cacheLookup(self: *Executor, op: []const u8, io: std.Io, task: Task) ?Cache.Entry {
        const hit = self.cache.get(self.alloc, io, task) catch |err| {
            logCacheError("get", err);
            return null;
        };
        if (hit) |e| logCacheHit(op, e.fqid);
        return hit;
    }
};

// logCacheHit logs the use of a cached value at info level. Routine diagnostic;
// skipped in test builds like the per-job logs (see Job.logStart).
fn logCacheHit(op: []const u8, fqid: FQJobID) void {
    if (comptime builtin.is_test) return;
    const hex = fqid.toString();
    std.log.info("cache hit: op={s} produced_by={s}", .{ op, hex[0..] });
}

// logCacheError logs a cache failure at warn level. A recoverable diagnostic
// like logCacheHit, so it is skipped in test builds for the same reason.
fn logCacheError(kind: []const u8, err: anyerror) void {
    if (comptime builtin.is_test) return;
    std.log.warn("cache {s} failed: {s}", .{ kind, @errorName(err) });
}
