pub const AST = @import("ast.zig").AST;
pub const Parser = @import("parser.zig").Parser;
pub const VM = @import("vm/vm.zig").VM;
pub const Expr = @import("vm/vm.zig").Expr;
pub const printAst = @import("print.zig").printAst;
pub const Compiler = @import("compiler.zig").Compiler;
pub const File = @import("compiler.zig").File;
pub const Package = @import("compiler.zig").Package;
pub const ImportSource = @import("compiler.zig").ImportSource;
pub const preamble = @import("compiler.zig").preamble;

test {
    _ = @import("compiler_test.zig");
    _ = @import("parser_test.zig");
    _ = @import("print_test.zig");
}
