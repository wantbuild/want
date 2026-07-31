const std = @import("std");

pub const AST = struct {
    beg: u32,
    end: u32,
    tag: ASTValue,

    pub const SExpr = []AST;
    pub const Product = []AST;
    pub const Array = []AST;
    pub const Symbol = []const u8;
    pub const String = []const u8;
    pub const Number = f64;

    pub const ASTValue = union(enum) {
        SExpr: SExpr,
        Newline,
        Comment: Comment,
        Product: AST.Product,
        Array: Array,
        Map: Map,
        Ref: Ref,
        Prim: Prim,
        Symbol: Symbol,
        String: String,
        Number: Number,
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
        interact,
        post,
        load,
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
pub const List = @import("vm.zig").List;
pub const StringValue = @import("vm.zig").String;
pub const SporeType = @import("vm.zig").SporeType;
pub const Proc = @import("vm.zig").Proc;
pub const Scope = @import("vm.zig").Scope;
pub const CID = @import("vm.zig").CID;
pub const VMRef = @import("vm.zig").Ref;
pub const Port = @import("vm.zig").Port;
pub const Sum = @import("vm.zig").Sum;

pub const Parser = @import("parser.zig").Parser;
pub const printAst = @import("print.zig").printAst;
