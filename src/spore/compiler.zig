const std = @import("std");
const ast_mod = @import("ast.zig");
const Parser = @import("parser.zig").Parser;
const vm = @import("mvm");
const myc = @import("mycelium");

pub const preamble = @embedFile("preamble.sp");

pub const File = struct {
    name: []const u8,
    contents: []const u8,
};

pub const Package = []const File;

pub const Symbol = []const u8;

pub const ImportFn = *const fn (data: *anyopaque, io: std.Io, pkgpath: []const u8) anyerror!Package;

pub const ImportSource = struct {
    data: *anyopaque,
    func: ImportFn,
    io: std.Io,
};

pub fn dirImportSource(io: std.Io, dir: *std.Io.Dir) ImportSource {
    return .{ .data = @ptrCast(dir), .func = dirImportFn, .io = io };
}

fn dirImportFn(data: *anyopaque, io: std.Io, pkgpath: []const u8) anyerror!Package {
    const dir: *std.Io.Dir = @ptrCast(@alignCast(data));
    var sub = try dir.openDir(io, pkgpath, .{ .iterate = true });
    defer sub.close();

    var files = std.ArrayList(File).init(std.heap.page_allocator);

    var iter = sub.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.name.len > 0 and entry.name[0] == '.') continue;
        if (entry.kind != .file) continue;

        const contents = try sub.readFileAlloc(io, std.heap.page_allocator, entry.name, .unlimited);
        const name = try std.heap.page_allocator.dupe(u8, entry.name);
        try files.append(.{ .name = name, .contents = contents });
    }

    return try files.toOwnedSlice();
}

pub const Output = struct {
    ast_index: std.HashMapUnmanaged(
        Symbol,
        ast_mod.AST,
        std.hash_map.StringContext,
        std.hash_map.default_max_load_percentage,
    ),

    values_index: std.HashMapUnmanaged(
        Symbol,
        myc.AnyValue,
        std.hash_map.StringContext,
        std.hash_map.default_max_load_percentage,
    ),

    pub fn deinit(self: *Output, allocator: std.mem.Allocator) void {
        self.values_index.deinit(allocator);
        self.ast_index.deinit(allocator);
    }
};

const CompileCtx = struct {
    _asts: std.ArrayListUnmanaged(ast_mod.AST) = .empty,
    _slices: std.ArrayListUnmanaged([]ast_mod.AST) = .empty,

    fn deinit(self: *CompileCtx, allocator: std.mem.Allocator) void {
        for (self._asts.items) |*ast| {
            ast.deinit(allocator);
        }
        self._asts.deinit(allocator);
        for (self._slices.items) |slice| {
            allocator.free(slice);
        }
        self._slices.deinit(allocator);
    }
};

pub const Compiler = struct {
    const Self = @This();
    allocator: std.mem.Allocator,
    parser: Parser,
    preamble: []const u8,
    import_source: ImportSource,

    pub fn init(allocator: std.mem.Allocator, preamble_text: []const u8, import_source: ImportSource) Self {
        return .{
            .allocator = allocator,
            .parser = Parser.init(allocator),
            .preamble = preamble_text,
            .import_source = import_source,
        };
    }

    pub fn deinit(self: *Self) void {
        self.parser.deinit();
    }

    // Compile parses the package files and produces an Output containing
    // the symbol-to-AST index. outAlloc is where all Output data is stored.
    pub fn compile(self: *Self, outAlloc: std.mem.Allocator, package: Package) !Output {
        var output: Output = .{ .ast_index = .{}, .values_index = .{} };
        errdefer output.deinit(outAlloc);
        var ctx: CompileCtx = .{};
        defer ctx.deinit(self.allocator);

        for (package) |file| {
            const ast = try self.parser.parseStr(file.contents);
            try ctx._asts.append(self.allocator, ast);
            const nodes = ctx._asts.items[ctx._asts.items.len - 1].parsed.SExpr;

            for (nodes) |node| {
                switch (node.parsed) {
                    .Newline, .Comment => continue,
                    .SExpr => |children| {
                        if (isImport(children)) continue;
                        if (children.len < 2) return error.InvalidDirective;
                        if (isDef(children)) {
                            try self.addDef(outAlloc, &output, children);
                        } else if (isDefn(children)) {
                            try self.addDefn(&ctx, outAlloc, &output, children);
                        } else {
                            return error.UnknownDirective;
                        }
                    },
                    else => return error.ExpectedDirective,
                }
            }
        }

        return output;
    }

    pub fn compileSnippet(self: *Self, outAlloc: std.mem.Allocator, source: []const u8) !Output {
        const pkg = [_]File{.{ .name = "", .contents = source }};
        return self.compile(outAlloc, pkg[0..]);
    }

    fn addDef(self: *Self, outAlloc: std.mem.Allocator, output: *Output, nodes: []const ast_mod.AST) !void {
        const name = switch (nodes[1].parsed) {
            .Symbol => |s| s,
            else => return error.ExpectedSymbol,
        };
        if (nodes.len < 3) return error.InvalidDirective;
        const value = nodes[2];
        if (output.ast_index.contains(name)) {
            return error.DuplicateSymbol;
        }
        try output.ast_index.put(outAlloc, name, value);

        const any_val = try self.toAnyValue(value);
        try output.values_index.put(outAlloc, name, any_val);
    }

    fn addDefn(self: *Self, ctx: *CompileCtx, outAlloc: std.mem.Allocator, output: *Output, nodes: []const ast_mod.AST) !void {
        const name_node = nodes[1];
        const name = switch (name_node.parsed) {
            .Symbol => |s| s,
            else => return error.ExpectedSymbol,
        };
        if (nodes.len < 3) return error.InvalidDirective;
        if (output.ast_index.contains(name)) {
            return error.DuplicateSymbol;
        }

        const args = nodes[2..];
        const proc_args = try self.allocator.alloc(ast_mod.AST, 1 + args.len);
        proc_args[0] = .{ .beg = 0, .end = 0, .parsed = .{ .Prim = ._proc } };
        for (args, 0..) |arg, i| {
            proc_args[1 + i] = arg;
        }

        const proc_sexpr: ast_mod.AST = .{
            .beg = 0,
            .end = 0,
            .parsed = .{ .SExpr = proc_args },
        };

        try ctx._asts.append(self.allocator, proc_sexpr);

        const def_nodes = try self.allocator.alloc(ast_mod.AST, 3);
        try ctx._slices.append(self.allocator, def_nodes);
        def_nodes[0] = .{ .beg = 0, .end = 0, .parsed = .{ .Prim = ._const } };
        def_nodes[1] = name_node;
        def_nodes[2] = proc_sexpr;

        try self.addDef(outAlloc, output, def_nodes);
    }

    fn toAnyValue(self: *Self, node: ast_mod.AST) !myc.AnyValue {
        _ = self;
        _ = node;
        return error.UnsupportedExpr;
    }
};

fn isDef(nodes: []const ast_mod.AST) bool {
    const first = nodes[0];
    if (first.parsed == .Prim and first.parsed.Prim == ._const) return true;
    if (first.parsed == .Symbol and std.mem.eql(u8, first.parsed.Symbol, "def")) return true;
    return false;
}

fn isDefn(nodes: []const ast_mod.AST) bool {
    return nodes.len >= 1 and nodes[0].parsed == .Symbol and std.mem.eql(u8, nodes[0].parsed.Symbol, "defn");
}

fn isImport(nodes: []const ast_mod.AST) bool {
    return nodes.len >= 1 and nodes[0].parsed == .Symbol and std.mem.eql(u8, nodes[0].parsed.Symbol, "import");
}
