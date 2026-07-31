const std = @import("std");

pub const AST = struct {
    beg: u32,
    end: u32,
    tag: ASTValue,

    pub const ASTValue = union(enum) {
        SExpr: []AST,
        Newline,
        Comment: Comment,
        Product: []AST,
        Array: []AST,
        Map: Map,
        Ref: Ref,
        Prim: Prim,
        Symbol: []const u8,
        String: []const u8,
        Number: f64,
    };

    pub const Ref = struct {
        cid: [32]u8,
    };

    pub const Pair = struct {
        left: AST,
        right: AST,
    };

    pub const Comment = []const u8;

    pub const Map = []Pair;

    pub const Prim = enum {
        eval,
        apply,
        let,
    };

    pub fn deinit(self: *AST, allocator: std.mem.Allocator) void {
        switch (self.tag) {
            .SExpr => |nodes| {
                for (nodes) |*node| {
                    node.deinit(allocator);
                }
                allocator.free(nodes);
            },
            .Product => |nodes| {
                for (nodes) |*node| {
                    node.deinit(allocator);
                }
                allocator.free(nodes);
            },
            .Array => |nodes| {
                for (nodes) |*node| {
                    node.deinit(allocator);
                }
                allocator.free(nodes);
            },
            .Map => |pairs| {
                for (pairs) |*pair| {
                    pair.left.deinit(allocator);
                    pair.right.deinit(allocator);
                }
                allocator.free(pairs);
            },
            .Newline, .Comment, .Ref, .Prim, .Symbol, .String, .Number => {},
        }
    }
};

pub const VM = @import("vm.zig").VM;
pub const Value = @import("vm.zig").Value;
pub const Product = @import("vm.zig").Product;
pub const SporeType = @import("vm.zig").SporeType;
pub const Proc = @import("vm.zig").Proc;
pub const Symbol = @import("vm.zig").Symbol;
pub const Scope = @import("vm.zig").Scope;
pub const CID = @import("vm.zig").CID;
pub const VMRef = @import("vm.zig").Ref;
pub const ToB = @import("vm.zig").ToB;
pub const Entry = @import("vm.zig").Entry;
pub const Tree = @import("vm.zig").Tree;
pub const Task = @import("vm.zig").Task;
pub const Sum = @import("vm.zig").Sum;

pub const Parser = @import("parser.zig").Parser;
pub const printAst = @import("print.zig").printAst;
