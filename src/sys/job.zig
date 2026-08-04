const std = @import("std");
const System = @import("sys.zig").System;
const myc = @import("../mycelium.zig");
const stores = @import("../stores.zig");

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
        self.future = std.Io.async(self.system.io, runAsync, .{self});
    }

    pub fn await(self: *Job) !myc.AnyValue {
        if (self.future) |*future| {
            const result = try future.await(self.system.io);
            self.future = null;
            return result;
        }

        return error.NotStarted;
    }

    // cancel cancels the running Job
    pub fn cancel(self: *Job) void {
        if (self.future) |*future| {
            _ = future.cancel(self.system.io) catch {};
            self.future = null;
        }
    }

    // info return info about the job
    pub fn info(self: *Job) JobInfo {
        _ = self;
        return .{};
    }

    fn run(self: *Job) !myc.AnyValue {
        std.log.info("job run: created_at={d} op={any} input={any}", .{ self.created_at, self.task.op_name, self.task.input });
        sleepMs(3000);
        return self.task.input;
    }

    // spawn creates a child Job, with this Job as the parent.
    pub fn spawn(self: *Job, task: Task) !JobID {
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
};
