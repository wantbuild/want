const std = @import("std");
const System = @import("sys.zig").System;
const Task = @import("sys.zig").Task;
const myc = @import("../mycelium.zig");

pub const JobLimits = struct {
    // max_mem_bytes is the maximum number of bytes the Job can use.
    max_mem_bytes: u32,
};

pub const Job = struct {
    pub const Future = std.Io.Future(anyerror!myc.AnyValue);
    pub const JobID = u32;

    system: *System,
    task: Task,
    children: std.ArrayList(Job) = .empty,
    future: ?Future = null,
    limits: JobLimits,

    pub fn init(system: *System, task: Task, limit: JobLimits) Job {
        return .{
            .limits = limit,
            .system = system,
            .task = task,
            .children = .empty,
            .future = null,
        };
    }

    pub fn deinit(self: *Job) void {
        self.cancel();
        for (self.children.items) |*child| {
            child.deinit();
        }
        self.children.deinit(self.system.allocator);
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

    pub fn run(self: *Job) !myc.AnyValue {
        const ctx: JobCtx = .{
            .job = self,
            .io = self.system.io,
            .allocator = self.system.allocator,
        };

        var result: myc.AnyValue = undefined;
        try self.system.execs.exec(ctx, @ptrCast(&result));
        return result;
    }

    pub fn cancel(self: *Job) void {
        if (self.future) |*future| {
            _ = future.cancel(self.system.io) catch {};
            self.future = null;
        }
    }

    pub fn spawn(self: *Job, task: Task) !JobID {
        const child = Job.init(self.system, task);
        try self.children.append(self.system.allocator, child);
        return @as(JobID, @intCast(self.children.items.len - 1));
    }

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
