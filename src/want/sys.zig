const std = @import("std");
const spore = @import("../spore/root.zig");

pub const System = struct {
    pub fn build(self: *System, dir: std.Io.Dir, io: std.Io, arena: std.mem.Allocator) !void {
        return self.buildModule(dir, io, arena);
    }

    pub fn buildModule(self: *System, dir: std.Io.Dir, io: std.Io, arena: std.mem.Allocator) !void {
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
