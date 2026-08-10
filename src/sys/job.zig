const std = @import("std");
const System = @import("sys.zig").System;
const myc = @import("mycelium");
const stores = @import("stores");

// Task is a well-defined unit of work.
pub const Task = struct {
    op_name: myc.List,
    input: myc.AnyValue,
};

pub const JobLimits = struct {
    // max_mem_bytes is the maximum number of bytes the Job can use.
    max_mem_bytes: u32,
};

// JobInfo is a sumary of all the Job information
pub const JobInfo = struct {
    task: Task,
    op_name: [128]u8,
    op_name_len: u8,
    state: union(enum) {
        running,
        done: Done,
    },
    created_at: std.Io.Timestamp,
    // result is only set when the job is done.

    // Done is information only available when the job is done.
    pub const Done = struct {
        result: anyerror!myc.AnyValue,
        done_at: std.Io.Timestamp,
    };

    pub fn opName(self: *const JobInfo) []const u8 {
        return self.op_name[0..self.op_name_len];
    }
};

pub const JobID = u32;

const Future = std.Io.Future(anyerror!myc.AnyValue);

pub const Job = struct {
    system: *System,
    task: Task,
    input_store: stores.RO,
    created_at: u64,

    children: std.ArrayList(Job) = .empty,
    future: ?Future = null,
    done: ?JobInfo.Done = null,
    limits: JobLimits,

    pub fn init(system: *System, ro: stores.RO, task: Task, created_at: u64, limit: JobLimits) Job {
        return .{
            .created_at = created_at,
            .input_store = ro,
            .limits = limit,
            .system = system,
            .task = task,
            .children = .empty,
            .future = null,
            .done = null,
        };
    }

    // do not call this method, the System will call it on the root.
    pub fn deinit(self: *Job) void {
        self.cancel();
        for (self.children.items) |*child| {
            child.deinit();
        }
        self.children.deinit(self.system.alloc);
    }

    pub fn start(self: *Job) !void {
        if (self.future != null) return error.AlreadyStarted;
        self.done = null;
        self.future = std.Io.async(self.system.io, runAsync, .{self});
    }

    pub fn await(self: *Job) !myc.AnyValue {
        if (self.future) |*future| {
            const done_at = std.Io.Timestamp.now(self.system.io, .real);
            const result = future.await(self.system.io);
            self.future = null;
            self.done = .{ .result = result, .done_at = done_at };
            return try result;
        }

        return error.NotStarted;
    }

    // cancel cancels the running Job
    pub fn cancel(self: *Job) void {
        if (self.future) |*future| {
            _ = future.cancel(self.system.io) catch {};
            self.future = null;
            self.done = .{
                .result = error.Canceled,
                .done_at = std.Io.Timestamp.now(self.system.io, .real),
            };
        }
    }

    // info return info about the job
    pub fn info(self: *Job) !JobInfo {
        const created_at = std.Io.Timestamp.fromNanoseconds(@as(i96, @intCast(self.created_at)) * std.time.ns_per_ms);
        const op_name_storage = self.system.op_names.get(self.task.op_name) orelse return error.OpNameNotInterned;
        if (op_name_storage.len > 128) return error.OpNameTooLong;
        const op_name_len = op_name_storage.len;
        var op_name: [128]u8 = [_]u8{0} ** 128;
        @memcpy(op_name[0..op_name_len], op_name_storage[0..op_name_len]);

        if (self.future != null) {
            return .{
                .task = self.task,
                .op_name = op_name,
                .op_name_len = @intCast(op_name_len),
                .state = .running,
                .created_at = created_at,
            };
        }

        return .{
            .task = self.task,
            .op_name = op_name,
            .op_name_len = @intCast(op_name_len),
            .state = .{ .done = self.done orelse .{
                .result = error.NotStarted,
                .done_at = created_at,
            } },
            .created_at = created_at,
        };
    }

    fn run(self: *Job) !myc.AnyValue {
        std.log.info("job run: created_at={d} op={any} input={any}", .{ self.created_at, self.task.op_name, self.task.input });
        sleepMs(3000);
        return self.task.input;
    }

    // spawn creates a child Job, with this Job as the parent.
    pub fn spawn(self: *Job, task: Task) !JobID {
        try self.system.intern_opname(self.input_store, task);
        const child = Job.init(self.system, self.input_store, task, self.created_at, self.limits);
        try self.children.append(self.system.alloc, child);
        return @as(JobID, @intCast(self.children.items.len - 1));
    }

    // getChild lookups a child job by id
    pub fn getChild(self: *Job, id: JobID) !*Job {
        const index: usize = @intCast(id);
        if (index >= self.children.items.len) return error.InvalidJobID;
        return &self.children.items[index];
    }

    fn runAsync(self: *Job) anyerror!myc.AnyValue {
        return try self.run();
    }
};

fn sleepMs(ms: u64) void {
    const ns_total = ms * std.time.ns_per_ms;
    const sec: isize = @intCast(ns_total / std.time.ns_per_s);
    const nsec: isize = @intCast(ns_total % std.time.ns_per_s);
    var ts = std.os.linux.timespec{ .sec = sec, .nsec = nsec };
    _ = std.os.linux.nanosleep(&ts, null);
}

pub const JobCtx = struct {
    job: *Job,
    io: std.Io,
    allocator: std.mem.Allocator,
    store: stores.RW,

    pub fn spawn(self: *JobCtx, task: Task) !JobID {
        return try self.job.spawn(task);
    }

    pub fn inspect(self: *JobCtx, id: JobID) !JobInfo {
        const child = try self.job.getChild(id);
        return try child.info();
    }

    pub fn cancel(self: *JobCtx, id: JobID) !void {
        const child = try self.job.getChild(id);
        child.cancel();
    }

    pub fn yield_jobs(self: *JobCtx, watching: []const JobID, changed: []u1) !void {
        if (watching.len != changed.len) return error.InvalidArgs;
        
        while (true) {
            var any_changed = false;
            for (watching, 0..) |id, i| {
                const child = self.job.getChild(id) catch continue;
                const info_state = try child.info();
                switch (info_state.state) {
                    .done => {
                        changed[i] = 1;
                        any_changed = true;
                    },
                    .running => {
                        changed[i] = 0;
                    },
                }
            }
            if (any_changed) break;
            
            // Wait for a short while before polling again if nothing has changed.
            // Ideally we'd yield the thread or use an evented system, but a simple 
            // sleep is okay for the abstraction as long as we wait for the job system.
            sleepMs(10);
        }
    }

    pub fn post(self: *JobCtx, data: []const u8) !stores.CID {
        return try self.store.post(data);
    }

    pub fn get(self: *JobCtx, cid: stores.CID, buf: []u8) !u32 {
        return try self.store.get(cid, buf);
    }
};
