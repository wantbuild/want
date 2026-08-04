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

pub const JobInfo = struct {};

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
        switch (self.future) {}
    }

    fn run(self: *Job) !myc.AnyValue {
        const ctx: JobCtx = .{
            .job = self,
            .io = self.system.io,
            .allocator = self.system.alloc,
        };

        var result: myc.AnyValue = undefined;
        try self.system.execs.exec(ctx, @ptrCast(&result));
        return result;
    }

    // spawn creates a child Job, with this Job as the parent.
    pub fn spawn(self: *Job, task: Task) !JobID {
        const child = Job.init(self.system, task);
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

pub const JobCtx = struct {
    job: *Job,
    io: std.Io,
    allocator: std.mem.Allocator,
};
