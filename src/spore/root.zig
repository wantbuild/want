pub const ast = @import("ast.zig");
pub const parse = @import("parser.zig").parse;
pub const ParseError = @import("parser.zig").ParseError;

pub const printAST = @import("print.zig").printAST;
pub const format = @import("format.zig");

const compiler = @import("compiler/compiler.zig");
pub const Diagnostic = compiler.Diagnostic;
pub const Diagnostics = compiler.Diagnostics;
pub const File = compiler.File;
pub const FileSlice = compiler.FileSlice;
/// Binding is one compile-time name a compile is seeded with.
pub const Binding = compiler.Binding;
/// Expected maps an exported symbol name to the type its value must have.
pub const Expected = compiler.Expected;
/// EmbedTable supplies the bytes for a compile's `#embedFile` paths.
pub const EmbedTable = compiler.EmbedTable;
/// MVM is the compiler's VM interface, implemented by LocalEval (in-process)
/// and the executor's RemoteEval (mvm.eval jobs).
pub const MVM = compiler.MVM;

const session = @import("session.zig");
pub const Session = session.Session;
pub const Source = session.Source;
pub const WantFSSource = session.WantFSSource;
pub const JSONSource = session.JSONSource;
pub const DirSource = session.DirSource;
pub const Compilation = session.Session.Compilation;
/// moduleAsStruct assembles a config-shaped struct from a compiled module's
/// exported fields; moduleMain evaluates its main entry. Session.buildScript
/// compiles a one-file script into the Module they take.
pub const moduleAsStruct = session.moduleAsStruct;
pub const moduleMain = session.moduleMain;

pub const LocalCompilation = @import("compilation.zig").LocalCompilation;
pub const LocalEval = @import("eval.zig").LocalEval;

pub const Module = @import("module.zig");

test {
    _ = @import("compilation.zig");
    _ = @import("eval.zig");
    _ = @import("compiler/compiler_test.zig");
    _ = @import("compiler/codegen.zig");
    _ = @import("parser_test.zig");
    _ = @import("print.zig");
    _ = @import("format.zig");
    _ = @import("spore_test.zig");
}
