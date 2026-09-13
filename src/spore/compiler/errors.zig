const std = @import("std");
const ParseError = @import("../parser.zig").ParseError;

/// Diagnostic is a single error or warning produced while parsing or
/// compiling a source file. `beg` and `end` are byte offsets into the source
/// (carried by the AST nodes they describe, or recorded at the point of
/// failure). `msg` is owned and freed by `deinit` using `allocator`.
pub const Diagnostic = struct {
    allocator: std.mem.Allocator,
    msg: []const u8,
    beg: u32,
    end: u32,

    pub fn deinit(self: *Diagnostic) void {
        self.allocator.free(self.msg);
    }
};

/// Diagnostics collects the errors produced by a single parse or compile.
/// The caller owns it and frees it with `deinit`, so there is no ambiguity
/// about how to free the messages it owns.
pub const Diagnostics = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Diagnostic) = .empty,

    pub fn init(allocator: std.mem.Allocator) Diagnostics {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Diagnostics) void {
        for (self.items.items) |*d| d.deinit();
        self.items.deinit(self.allocator);
    }

    pub fn count(self: *const Diagnostics) usize {
        return self.items.items.len;
    }

    /// render joins every diagnostic into a single newline-separated string of
    /// the form `msg [beg..end]`, owned by `allocator`. An empty slice result
    /// is never returned; a single diagnostic produces a one-line string.
    pub fn render(self: *const Diagnostics, allocator: std.mem.Allocator) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for (self.items.items) |d| {
            if (buf.items.len > 0) try buf.append(allocator, '\n');
            const line = try std.fmt.allocPrint(allocator, "{s} [{d}..{d}]", .{ d.msg, d.beg, d.end });
            defer allocator.free(line);
            try buf.appendSlice(allocator, line);
        }
        return buf.toOwnedSlice(allocator);
    }

    pub fn append(self: *Diagnostics, msg: []const u8, beg: u32, end: u32) !void {
        const owned = try self.allocator.dupe(u8, msg);
        errdefer self.allocator.free(owned);
        try self.items.append(self.allocator, .{
            .allocator = self.allocator,
            .msg = owned,
            .beg = beg,
            .end = end,
        });
    }
};

/// CompileError is the error set returned by Compiler.compile. It extends the
/// parser's error set (compilation parses the package files) and the
/// allocator's own error.
pub const CompileError = ParseError || error{
    UndefinedSymbol,
    DuplicateSymbol,
    UnknownDirective,
    ExpectedDirective,
    InvalidDirective,
    DuplicateMain,
    UndefinedMain,
    NestedFileName,
    UnsortedFileSlice,
    UnsupportedBody,
    UnsupportedExpr,
    /// UnknownPrim is raised when an AST `#name` token (at the head of an
    /// SExpr or in a value position) names something that is not one of the
    /// compiler's primitives. It is a semantic error, unlike a syntax error:
    /// the parse accepts any `#name` and the compiler rejects unknown ones.
    UnknownPrim,
    ExpectedSymbol,
    TooManyParameters,
    ExpectedMatchTable,
    EmptyMatch,
    MatchValueNotConstant,
    MatchTypeMismatch,
    MatchTypeUnknown,
    WrongMainType,
    ExpectedInit,
    /// TestArity is raised when a `(test ...)` directive does not take exactly
    /// two arguments: a description String and a test Proc.
    TestArity,
    /// TestDescNotConst is raised when a `(test ...)` directive's description
    /// is not a compile-time String.
    TestDescNotConst,
    /// TestProcMismatch is raised when a `(test ...)` directive's body does not
    /// evaluate to a Proc.
    TestProcMismatch,
    /// DuplicateTest is raised when two `(test ...)` directives resolve to the
    /// same prefixed name (`test/<description>`).
    DuplicateTest,
    /// AddTypeMismatch is raised by `#add` when its arguments are not two
    /// equally-sized Array[Bit, n] values.
    AddTypeMismatch,
    /// AddWidthUnsupported is raised by `#add` when its (equally-sized)
    /// arguments are not a supported width. Only Array[Bit, 32] is supported
    /// for now.
    AddWidthUnsupported,
    /// CannotInfer is raised by compileAST when an expected mycelium type is
    /// supplied but the compiler cannot figure out how to compile an AST node
    /// into that type.
    CannotInfer,
    /// Ambiguous is raised by compileAST when no expected type is supplied and
    /// the node's type cannot be determined by the normal rules.
    Ambiguous,
    /// MacroArity is raised when a macro is called with a number of arguments
    /// that does not match the number of parameters it declares.
    MacroArity,
    /// ExpectedMacroParams is raised when a `#macro` definition's first
    /// argument is not a tuple of symbols.
    ExpectedMacroParams,
    /// CannotCloseOver is raised when a `#proc` lambda references a variable
    /// from the enclosing scope that would have to be captured at runtime:
    /// a proc has no closure-context parameter, so the variable cannot be
    /// closed over at compile time.
    CannotCloseOver,
    /// ExpectedLambdaValue is raised when a `#proc`/`#closure` directive is
    /// applied to something other than a lambda expression.
    ExpectedLambdaValue,
    /// StructExpectedTable is raised when a Struct typed literal's value is
    /// not a name-keyed Table.
    StructExpectedTable,
    /// NamedTableOnlyStruct is raised when a symbol-keyed table literal is
    /// compiled against a type that has no field names to match the keys
    /// against: a plain Product or Sum. Symbol keys name fields of a Struct
    /// or cases of a TaggedUnion only.
    NamedTableOnlyStruct,
    /// TableIndexInvalid is raised when a numeric-keyed table literal's keys
    /// are not the ascending indices 0..n-1 the positional form requires.
    TableIndexInvalid,
    /// StructArityMismatch is raised when a Struct literal names a different
    /// number of fields than the struct declares.
    StructArityMismatch,
    /// StructUnknownField is raised when a Struct literal names a field the
    /// struct does not declare.
    StructUnknownField,
    /// StructDuplicateField is raised when a Struct literal names a declared
    /// field more than once.
    StructDuplicateField,
    /// StructTooManyFields is raised when a Struct declares more than 255
    /// fields (the StructDesc index is a single byte).
    StructTooManyFields,
    /// UnionExpectedTable is raised when a TaggedUnion typed literal's value
    /// is not a name-keyed Table.
    UnionExpectedTable,
    /// UnionNotSingleCase is raised when a TaggedUnion literal does not name
    /// exactly one case.
    UnionNotSingleCase,
    /// UnionUnknownCase is raised when a TaggedUnion literal names a case the
    /// union does not declare.
    UnionUnknownCase,
    /// UnionWidthUnknown is raised when a TaggedUnion case type has no
    /// statically-known width, so its literal cannot be lowered.
    UnionWidthUnknown,
    /// UnionTooManyCases is raised when a TaggedUnion declares more than 255
    /// cases (the SumInfo index is a single byte).
    UnionTooManyCases,
    /// ListSetUnsupported is raised when call-syntax assignment `(l i v)` is
    /// used on a List: lists are immutable refs with no set lowering, so
    /// only arrays support slot assignment.
    ListSetUnsupported,
    /// NoFieldNames is raised when field-access call syntax is used on a
    /// Distinct whose mark is not a name-index list (a StructDesc or
    /// SumInfo), so its fields cannot be named.
    NoFieldNames,
    /// MainArity is raised when the `(main ...)` directive's argument is a
    /// lambda-valued def declaring more than one parameter: main is a function
    /// of exactly one argument (or zero, for a constant entrypoint).
    MainArity,
    /// NotAProc is raised when a call site's head resolves to a value that is
    /// not a Proc (its descriptor is not a `.proc`), so it cannot be applied.
    NotAProc,
    /// ApplyArgTypeMismatch is raised when a call argument's static type
    /// disagrees with the callee's declared parameter type (the `.in` field of
    /// the callee's Proc descriptor).
    ApplyArgTypeMismatch,
};
/// recordErr appends a Diagnostic describing a CompileError to `diags`,
/// using a friendly message for the common errors and a fallback of the
/// error name otherwise.
pub fn recordErr(diags: *Diagnostics, e: anyerror, beg: u32, end: u32) CompileError!void {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    var buf: [80]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "{s}", .{friendlyMsg(e)}) catch @errorName(e);
    try diags.append(msg, beg, end);
}
/// friendlyMsg maps a CompileError to a human-readable message for
/// diagnostics. Unknown errors fall back to their sender name.
fn friendlyMsg(e: anyerror) []const u8 {
    return switch (e) {
        error.CannotInfer => "could not figure out how to compile into the desired type",
        error.UnsupportedExpr => "unsupported expression",
        error.UnsupportedBody => "unsupported expression form",
        error.UndefinedSymbol => "undefined symbol",
        error.UnknownPrim => "no such primitive",
        error.UnknownDirective => "unknown directive",
        error.ExpectedDirective => "expected a directive",
        error.InvalidDirective => "invalid directive",
        error.DuplicateMain => "duplicate main directive",
        error.UndefinedMain => "main refers to an undefined symbol",
        error.TestArity => "test takes a description and a proc",
        error.TestDescNotConst => "test description must be a compile-time String",
        error.TestProcMismatch => "test body must be a Proc",
        error.DuplicateTest => "duplicate test name",
        error.DuplicateSymbol => "duplicate symbol",
        error.NestedFileName => "file names must be single path elements",
        error.UnsortedFileSlice => "package files must be sorted by name",
        error.MatchTypeMismatch => "match arm types differ",
        error.EmptyMatch => "match requires at least one arm",
        error.AddTypeMismatch => "add requires two equally-sized Array[Bit, n] arguments",
        error.AddWidthUnsupported => "add currently supports only Array[Bit, 32]",
        error.MacroArity => "macro called with the wrong number of arguments",
        error.ExpectedMacroParams => "macro parameters must be a tuple of symbols",
        error.CannotCloseOver => "variable cannot be closed over at compile time",
        error.ExpectedLambdaValue => "expected a lambda",
        error.StructExpectedTable => "a struct value must be a name-keyed table",
        error.NamedTableOnlyStruct => "named table literals are only valid for struct and tagged union values",
        error.TableIndexInvalid => "numeric table keys must be the ascending indices 0..n-1",
        error.StructArityMismatch => "struct literal must name every field exactly once",
        error.StructUnknownField => "struct literal names an undeclared field",
        error.StructDuplicateField => "struct literal names a field more than once",
        error.StructTooManyFields => "a struct can have at most 255 fields",
        error.UnionExpectedTable => "a tagged union value must be a name-keyed table",
        error.UnionNotSingleCase => "a tagged union literal must name exactly one case",
        error.UnionUnknownCase => "a tagged union literal names an undeclared case",
        error.UnionWidthUnknown => "tagged union cases must have statically-known widths",
        error.UnionTooManyCases => "a tagged union can have at most 255 cases",
        error.ListSetUnsupported => "lists support only access; slot assignment is array-only",
        error.ListExpectedArray => "list expects an array literal",
        error.NoFieldNames => "type has no field names",
        error.MainArity => "main accepts at most one parameter",
        error.NotAProc => "not a proc",
        error.ApplyArgTypeMismatch => "argument type does not match the proc's declared parameter type",
        else => @errorName(e),
    };
}
