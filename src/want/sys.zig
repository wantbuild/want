const std = @import("std");
const spore = @import("../spore/root.zig");
const exec = @import("../exec/root.zig");

pub const ToB = union(enum) {
    Tree: Tree,
    Ref: spore.VMRef,
};

pub const Entry = struct {
    mode: u32,
    key: []const u8,
    value: ToB,
};

pub const Tree = struct {
    nodes: []const Entry,
};

pub const Op = enum {
    nop,
};

pub const Job = struct {
    pub const Future = std.Io.Future(anyerror!void);
    pub const JobID = u32;

    vm: spore.VM,
    io: std.Io,
    allocator: std.mem.Allocator,
    task: Task,
    children: std.ArrayList(Job) = .empty,
    future: ?Future = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, task: Task) Job {
        return .{
            .vm = spore.VM.init(allocator),
            .io = io,
            .allocator = allocator,
            .task = task,
            .children = .empty,
            .future = null,
        };
    }

    pub fn deinit(self: *Job, allocator: std.mem.Allocator) void {
        self.cancel();
        for (self.children.items) |*child| {
            child.deinit(allocator);
        }
        self.children.deinit(allocator);
        self.vm.deinit();
    }

    pub fn start(self: *Job) !void {
        if (self.future != null) return error.AlreadyStarted;

        self.future = std.Io.async(self.io, runAsync, .{self});
    }

    pub fn run(self: *Job, ctx: JobCtx) !void {
        switch (self.task.op) {
            .nop => {},
        }

        _ = ctx;

    }

    pub fn cancel(self: *Job) void {
        if (self.future) |*future| {
            _ = future.cancel(self.io);
            self.future = null;
        }
    }

    pub fn spawn(self: *Job, allocator: std.mem.Allocator, task: Task) !JobID {
        const child = Job.init(allocator, self.io, task);
        try self.children.append(allocator, child);
        return @as(JobID, @intCast(self.children.items.len - 1));
    }

    pub fn getChild(self: *Job, id: JobID) !*Job {
        const index: usize = @intCast(id);
        if (index >= self.children.items.len) return error.InvalidJobID;
        return &self.children.items[index];
    }

    fn addChild(self: *Job, allocator: std.mem.Allocator, child: Job) !void {
        try self.children.append(allocator, child);
    }

    fn runAsync(self: *Job) anyerror!void {
        const ctx: JobCtx = .{
            .job = self,
            .io = self.io,
            .allocator = self.allocator,
        };

        try self.run(ctx);
    }
};

pub const System = struct {
    execs: exec.Executors = .{},

    pub fn build(self: *System, dir: std.Io.Dir, io: std.Io, arena: std.mem.Allocator) !void {
        return self.buildModule(dir, io, arena);
    }

    pub fn buildModule(self: *System, io: std.Io, dir: std.Io.Dir, arena: std.mem.Allocator) !void {
        _ = self;

        const source = try dir.readFileAlloc(io, "WANT", arena, .unlimited);

        var parser = spore.Parser.init(arena);
        defer parser.deinit();

        var ast = try parser.compileStr(source);
        defer ast.deinit(arena);

        var stdout_buffer: [4096]u8 = undefined;
        var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
        const stdout_writer = &stdout_file_writer.interface;

        try spore.printAst(stdout_writer, ast);
        try stdout_writer.writeByte('\n');
        try stdout_writer.flush();
    }
};

pub const JobCtx = struct {
    job: *Job,
    io: std.Io,
    allocator: std.mem.Allocator,
};

pub const Task = struct {
    op: Op,
    input: *spore.Value,
};
