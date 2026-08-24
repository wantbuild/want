pub const AST = @import("ast.zig").AST;
pub const Parser = @import("parser.zig").Parser;
pub const ParseError = @import("parser.zig").ParseError;
pub const Diagnostic = @import("diag.zig").Diagnostic;
pub const Diagnostics = @import("diag.zig").Diagnostics;
pub const VM = @import("mvm").VM;
pub const Expr = @import("mvm").Expr;
pub const printAst = @import("print.zig").printAst;
pub const Compiler = @import("compiler.zig").Compiler;
pub const File = @import("compiler.zig").File;
pub const FileSlice = @import("compiler.zig").FileSlice;
pub const Module = @import("compiler.zig").Module;
pub const NS = @import("compiler.zig").NS;
pub const NSEntry = @import("compiler.zig").NSEntry;
pub const Source = @import("build.zig").Source;
pub const WantFSSource = @import("build.zig").WantFSSource;
pub const JSONSource = @import("build.zig").JSONSource;
pub const Builder = @import("build.zig").Builder;
pub const ModuleImporter = @import("compiler.zig").ModuleImporter;
pub const preamble = @import("compiler.zig").preamble;

// StdLib is the standard library source, embedded at compile time as a
// JSONSource whose keys are package paths relative to the stdlib root. The
// Builder appends it as the last source automatically, so callers do not need
// to pass it to Builder.init.
pub const StdLib = JSONSource.init(@import("spore_stdlib").json);

test {
    _ = @import("compiler_test.zig");
    _ = @import("parser_test.zig");
    _ = @import("print_test.zig");
    _ = @import("spore_test.zig");
    _ = @import("mvm_run_test.zig");
}
