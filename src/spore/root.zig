pub const ast = @import("ast.zig");
pub const parse = @import("parser.zig").parse;
pub const ParseError = @import("parser.zig").ParseError;

pub const printAST = @import("print.zig").printAST;
pub const format = @import("format.zig");

const diag = @import("diag.zig");
const compiler = @import("compiler/compiler.zig");
pub const Diagnostic = compiler.Diagnostic;
pub const Diagnostics = compiler.Diagnostics;
pub const Position = diag.Position;
pub const WireDiagnostic = diag.WireDiagnostic;
pub const CompileFailure = diag.CompileFailure;
pub const RenderOptions = diag.RenderOptions;
pub const renderTaskFailure = diag.renderTaskFailure;
pub const renderParseDiagnostics = diag.renderParseDiagnostics;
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
/// packageAsStruct assembles a config-shaped struct from a compiled package's
/// exported fields; packageMain evaluates its main entry. Session.buildScript
/// compiles a one-file script into the Package they take.
pub const packageAsStruct = session.packageAsStruct;
pub const packageMain = session.packageMain;

pub const LocalCompilation = @import("compilation.zig").LocalCompilation;
pub const LocalEval = @import("eval.zig").LocalEval;

pub const Package = @import("package.zig");

test {
    _ = @import("test.zig");
    _ = @import("compilation.zig");
    _ = @import("eval.zig");
    _ = @import("compiler/compiler_test.zig");
    _ = @import("compiler/codegen.zig");
    _ = @import("parser_test.zig");
    _ = @import("print.zig");
    _ = @import("format.zig");
    _ = @import("spore_test.zig");
}
