pub const AST = @import("ast.zig").AST;
pub const Parser = @import("parser.zig").Parser;
pub const ParseError = @import("parser.zig").ParseError;

pub const printAST = @import("print.zig").printAST;
pub const printASTSrc = @import("print.zig").printASTSrc;
pub const format = @import("format.zig");

const compiler = @import("compiler/compiler.zig");
pub const Compiler = compiler.Compiler;
pub const File = compiler.File;
pub const FileSlice = compiler.FileSlice;
pub const ImportMap = compiler.ImportMap;
pub const Diagnostic = compiler.Diagnostic;
pub const Diagnostics = compiler.Diagnostics;
pub const CompileError = compiler.CompileError;
pub const Symbol = compiler.Symbol;
pub const NSEntry = compiler.NSEntry;
pub const preamble = compiler.preamble;

pub const test_runner = @import("test.zig");

const build = @import("build.zig");
pub const Source = build.Source;
pub const WantFSSource = build.WantFSSource;
pub const JSONSource = build.JSONSource;
pub const Builder = build.Builder;
pub const EvalSession = build.EvalSession;
pub const Compilation = build.Builder.Compilation;
pub const LocalCompilation = @import("compilation.zig").LocalCompilation;

pub const Module = @import("module.zig");

// StdLib is the standard library source, embedded at compile time as a
// JSONSource whose keys are package paths relative to the stdlib root. The
// Builder appends it automatically, namespaced under "core:", so imports of
// standard library packages are written "core:<path>". Callers that list
// sources explicitly use stdLibSource() (below) rather than StdLib.source().
pub const StdLib = JSONSource.init(@import("spore_stdlib").json);

// stdLibSource returns the embedded spore standard library as a Source
// namespaced under "core:".
pub const stdLibSource = build.stdLibSource;

test {
    _ = @import("compilation.zig");
    _ = @import("compiler/compiler_test.zig");
    _ = @import("parser_test.zig");
    _ = @import("print.zig");
    _ = @import("format.zig");
    _ = @import("spore_test.zig");
}
