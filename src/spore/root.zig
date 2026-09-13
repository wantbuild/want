pub const AST = @import("ast.zig").AST;
pub const Parser = @import("parser.zig").Parser;
pub const ParseError = @import("parser.zig").ParseError;
pub const VM = @import("mvm").VM;
pub const Expr = @import("mvm").Expr;
pub const printAst = @import("print.zig").printAst;
const compiler = @import("compiler/compiler.zig");
pub const Compiler = compiler.Compiler;
pub const File = compiler.File;
pub const FileSlice = compiler.FileSlice;
pub const Module = compiler.Module;
pub const NS = compiler.NS;
pub const NSEntry = compiler.NSEntry;
pub const test_runner = @import("test.zig");
pub const Source = @import("build.zig").Source;
pub const WantFSSource = @import("build.zig").WantFSSource;
pub const JSONSource = @import("build.zig").JSONSource;
pub const Builder = @import("build.zig").Builder;
pub const ModuleImporter = compiler.ModuleImporter;
pub const Diagnostic = compiler.Diagnostic;
pub const Diagnostics = compiler.Diagnostics;
pub const CompileError = compiler.CompileError;
pub const Symbol = compiler.Symbol;
pub const preamble = compiler.preamble;

// StdLib is the standard library source, embedded at compile time as a
// JSONSource whose keys are package paths relative to the stdlib root. The
// Builder appends it as the last source automatically, so callers do not need
// to pass it to Builder.init.
pub const StdLib = JSONSource.init(@import("spore_stdlib").json);

test {
    _ = @import("compiler/compiler_test.zig");
    _ = @import("parser_test.zig");
    _ = @import("print_test.zig");
    _ = @import("spore_test.zig");
}
