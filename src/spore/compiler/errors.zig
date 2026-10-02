const std = @import("std");
const ParseError = @import("../parser.zig").ParseError;
pub const Diagnostics = @import("../diag.zig").Diagnostics;
pub const Diagnostic = @import("../diag.zig").Diagnostic;

/// CompileError is the error set returned by Compiler.compile. It extends the
/// parser's error set (compilation parses the package files) and the
/// allocator's own error.
pub const CompileError = ParseError || error{
    UndefinedSymbol,
    DuplicateSymbol,
    UnknownDirective,
    ExpectedDirective,
    InvalidDirective,
    /// ImportArity is raised when an import expression does not name exactly
    /// one module path (`sym = (#import "path")`).
    ImportArity,
    /// ImportPath is raised when an import's argument is not a String path.
    ImportPath,
    /// AmbiguousMain is raised when a module has more than one unassigned
    /// expression, so the compiler cannot tell which one is the module's main.
    AmbiguousMain,
    /// RemovedMain is raised when a `#main` directive is used: the directive
    /// no longer exists, and a module's main is its single unassigned
    /// expression.
    RemovedMain,
    NestedFileName,
    UnsortedFileSlice,
    UnsupportedBody,
    UnsupportedExpr,
    /// LUTUnsupported is raised when a lookup table is used where a value is
    /// required: only a `#match` case list consumes one.
    LUTUnsupported,
    /// UnknownPrim is raised when an AST `#name` token (at the head of an
    /// SExpr or in a value position) names something that is not one of the
    /// compiler's primitives. It is a semantic error, unlike a syntax error:
    /// the parse accepts any `#name` and the compiler rejects unknown ones.
    UnknownPrim,
    ExpectedSymbol,
    TooManyParameters,
    /// ExpectedMatchCases is raised when a `#match`'s case list is not a
    /// `{key => value, ...}` LUT.
    ExpectedMatchCases,
    /// MatchTableRemoved is raised when a `#match` case list uses the removed
    /// `key: value` table form; the replacement is `key => value`.
    MatchTableRemoved,
    EmptyMatch,
    MatchValueNotConstant,
    MatchTypeMismatch,
    MatchTypeUnknown,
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
    /// XorTypeMismatch is raised by `#xor` when its arguments do not match:
    /// it requires two leaf Bits, or two Array[Bit, n] values of the same
    /// width. The operation broadcasts over the elements of a bit string.
    XorTypeMismatch,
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
    /// DuplicateCaseKey is raised when a lookup table names the same key more
    /// than once.
    DuplicateCaseKey,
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
    /// UnknownEnumValue is raised when a symbol in an Enum-typed position does
    /// not name one of the enum's allowed values.
    UnknownEnumValue,
    /// NotAnEnum is raised when a value is compiled as an enum but the expected
    /// type is not an Enum.
    NotAnEnum,
    /// ListSetUnsupported is raised when call-syntax assignment `(l i v)` is
    /// used on a List: lists are immutable refs with no set lowering, so
    /// only arrays support slot assignment.
    ListSetUnsupported,
    /// NoFieldNames is raised when field-access call syntax is used on a
    /// Distinct whose mark is not a name-index list (a StructDesc or
    /// SumInfo), so its fields cannot be named.
    NoFieldNames,
    /// StaticIndexRequired is raised when a Product or Sum is called with a
    /// non-literal index: the result type is the indexed field's declared
    /// type, so the index must be statically known.
    StaticIndexRequired,
    /// NotAProc is raised when a call site's head resolves to a value that is
    /// not a Proc (its descriptor is not a `.proc`), so it cannot be applied.
    NotAProc,
    /// ApplyArgTypeMismatch is raised when a call argument's static type
    /// disagrees with the callee's declared parameter type (the `.in` field of
    /// the callee's Proc descriptor).
    ApplyArgTypeMismatch,
    /// ExpectedProcType is raised when an expression that must evaluate to a
    /// Proc (a `#loop`/`#map` operand) has no statically-known Proc type.
    ExpectedProcType,
    /// AnyValueRequired is raised when a concrete value is used where the
    /// AnyValue type is expected. There is no implicit conversion: wrap the
    /// value with `#anyValue`.
    AnyValueRequired,
    /// CaptureTypeUnknown is raised when a lambda closes over an enclosing
    /// variable whose type is not statically known. Spore is statically
    /// typed, so every captured value must have a known type.
    CaptureTypeUnknown,
    /// LoopArity is raised when `#loop` does not take exactly three arguments:
    /// an initial state, a should-run Proc and a transition Proc.
    LoopArity,
    /// LoopProcMismatch is raised when a `#loop`'s shouldRun Proc is not
    /// Proc[T, Bit] or its transition Proc is not Proc[T, T].
    LoopProcMismatch,
    /// MapArity is raised when `#map` does not take exactly two arguments: a
    /// container and a mapping Proc.
    MapArity,
    /// MapUnsupportedContainer is raised when `#map` is applied to something
    /// other than an Array of known size or a List.
    MapUnsupportedContainer,
    /// MapElemMismatch is raised when a `#map` Proc's declared input type does
    /// not match the container's element type.
    MapElemMismatch,
    /// FilterArity is raised when `#filter` does not take exactly two
    /// arguments: a list and a predicate Proc.
    FilterArity,
    /// FilterUnsupportedContainer is raised when `#filter` is applied to
    /// something other than a List.
    FilterUnsupportedContainer,
    /// FilterElemMismatch is raised when a `#filter` Proc's declared input type
    /// does not match the list's element type.
    FilterElemMismatch,
    /// FilterPredicateMismatch is raised when a `#filter` Proc does not return
    /// Bit.
    FilterPredicateMismatch,
    /// FlattenArity is raised when `#flatten` does not take exactly one
    /// argument: the nested container.
    FlattenArity,
    /// FlattenUnsupported is raised when `#flatten` is applied to something
    /// other than an Array of Arrays or a List of Lists.
    FlattenUnsupported,
    /// ExportQualifier is raised when an assignment label writes to a
    /// qualified namespace (`q.a = v`): only a body's own exports
    /// (`.a = v`) are writable; imports bind read-only aliases.
    ExportQualifier,
    /// ReadUnderscore is raised when the discard symbol `_` is read: it can
    /// only be assigned, never used as a value.
    ReadUnderscore,
    /// UnusedLocal is raised when a body's local variable is never read.
    /// The diagnostic's message names the variable.
    UnusedLocal,
    /// ProductTupleOnly is raised when a product value is constructed with a
    /// table: products are made with tuples `{a, b, c}`.
    ProductTupleOnly,
    /// StructExpectedBody is raised when a Struct value is not a body whose
    /// exports name the fields.
    StructExpectedBody,
    /// UnionExpectedBody is raised when a TaggedUnion value is not a body
    /// whose single export names the active case.
    UnionExpectedBody,
    /// StructBodyStatement is raised when a Struct or TaggedUnion value
    /// body contains a bare expression: only assignments are valid there.
    StructBodyStatement,
    /// StructMissingField is raised when a Struct value body does not
    /// export one of the struct's declared fields.
    StructMissingField,
    /// SumKeyNumeral is raised when a Sum literal's key is not a plain
    /// numeral (`{0: v}`, `{1: v}`): the key is the active case's index.
    SumKeyNumeral,
    /// ImportNotExportable is raised when an import binding's label writes
    /// to an export (`.sym = (#import "path")`): imports bind a local
    /// qualifier symbol only.
    ImportNotExportable,
    /// SmallStringTooLong is raised when a string literal is packed into a
    /// SmallString but exceeds its 31-byte capacity.
    SmallStringTooLong,
};

/// recordErr appends a Diagnostic describing a CompileError to `diags`,
/// using a friendly message for the common errors and a fallback of the
/// error name otherwise. An error site that knows more than the error's
/// name (e.g. which symbol was undefined) attaches a detail with
/// Diagnostics.setDetail before returning; the detail's message is reported
/// here instead.
pub fn recordErr(diags: *Diagnostics, e: anyerror, beg: u32, end: u32) CompileError!void {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    const msg = diags.takeDetail(e) orelse friendlyMsg(e);
    try diags.append(msg, beg, end);
}

/// friendlyMsg maps a CompileError to a human-readable message for
/// diagnostics. Unknown errors fall back to their sender name.
fn friendlyMsg(e: anyerror) []const u8 {
    return switch (e) {
        error.CannotInfer => "could not figure out how to compile into the desired type",
        error.UnsupportedExpr => "unsupported expression",
        error.LUTUnsupported => "a lookup table is only valid as a #match case list",
        error.UnsupportedBody => "unsupported expression form",
        error.EmptyBody => "a body must contain a final expression",
        error.UndefinedSymbol => "undefined symbol",
        error.UnknownPrim => "no such primitive",
        error.UnknownDirective => "unknown directive",
        error.ExpectedDirective => "expected a directive",
        error.InvalidDirective => "invalid directive",
        error.ImportArity => "an import must name exactly one module path",
        error.ImportPath => "an import path must be a String",
        error.AmbiguousMain => "more than one expression could be the module's main; the compiler doesn't know which one to use",
        error.RemovedMain => "the #main directive was removed; a module's main is its single unassigned expression",
        error.TestArity => "test takes a description and a proc",
        error.TestDescNotConst => "test description must be a compile-time String",
        error.TestProcMismatch => "test body must be a #Proc",
        error.DuplicateTest => "duplicate test name",
        error.DuplicateSymbol => "duplicate symbol",
        error.NestedFileName => "file names must be single path elements",
        error.UnsortedFileSlice => "package files must be sorted by name",
        error.MatchTypeMismatch => "match arm types differ",
        error.ExpectedMatchCases => "match requires a `{key => value, ...}` case list",
        error.MatchTableRemoved => "match cases use `key => value`; the `key: value` form was removed",
        error.EmptyMatch => "match requires at least one arm",
        error.AddTypeMismatch => "add requires two equally-sized #Array[#Bit, n] arguments",
        error.AddWidthUnsupported => "add currently supports only #Array[#Bit, 32]",
        error.XorTypeMismatch => "xor requires two matching operands: two Bits, or two #Array[#Bit, n] values of the same width",
        error.MacroArity => "macro called with the wrong number of arguments",
        error.ExpectedMacroParams => "macro parameters must be a list of symbols",
        error.CannotCloseOver => "variable cannot be closed over at compile time",
        error.ExpectedLambdaValue => "expected a lambda",
        error.StructExpectedTable => "a struct value must be a name-keyed table",
        error.NamedTableOnlyStruct => "named table literals are only valid for struct and tagged union values",
        error.TableIndexInvalid => "numeric table keys must be the ascending indices 0..n-1",
        error.StructArityMismatch => "struct literal must name every field exactly once",
        error.StructUnknownField => "struct literal names an undeclared field",
        error.StructDuplicateField => "struct literal names a field more than once",
        error.DuplicateCaseKey => "lookup table repeats a case key",
        error.StructTooManyFields => "a struct can have at most 255 fields",
        error.UnionExpectedTable => "a tagged union value must be a name-keyed table",
        error.UnionNotSingleCase => "a tagged union literal must name exactly one case",
        error.UnionUnknownCase => "a tagged union literal names an undeclared case",
        error.UnionWidthUnknown => "tagged union cases must have statically-known widths",
        error.UnionTooManyCases => "a tagged union can have at most 255 cases",
        error.UnknownEnumValue => "not an allowed enum value",
        error.NotAnEnum => "expected an enum",
        error.InvalidTypeExpr => "invalid type expression",
        error.ListSetUnsupported => "lists support only access; slot assignment is array-only",
        error.ListExpectedArray => "list expects an array literal",
        error.NoFieldNames => "type has no field names",
        error.StaticIndexRequired => "a product or sum field index must be statically known",
        error.NotAProc => "not a proc",
        error.ApplyArgTypeMismatch => "argument type does not match the proc's declared parameter type",
        error.ExpectedProcType => "expected a proc with a statically-known type",
        error.AnyValueRequired => "expected AnyValue; wrap the value with #anyValue",
        error.CaptureTypeUnknown => "cannot capture a variable whose type is not statically known",
        error.LoopArity => "loop takes an initial state, a shouldRun proc and a transition proc",
        error.LoopProcMismatch => "loop expects shouldRun: Proc[T, Bit] and transition: Proc[T, T]",
        error.MapArity => "map takes a container and a proc",
        error.MapUnsupportedContainer => "map supports only known-size arrays and lists",
        error.MapElemMismatch => "map proc's input type does not match the container's element type",
        error.FilterArity => "filter takes a list and a proc",
        error.FilterUnsupportedContainer => "filter supports only lists",
        error.FilterElemMismatch => "filter proc's input type does not match the list's element type",
        error.FilterPredicateMismatch => "filter proc must return Bit",
        error.FlattenArity => "flatten takes a nested container",
        error.FlattenUnsupported => "flatten supports only arrays of arrays and lists of lists",
        error.WhichNonSum => "which requires a statically-known Sum or tagged union; unwrap an erased value first",
        error.ExportQualifier => "cannot write to a qualified namespace; assign to plain names or to the exports with .name = value",
        error.ReadUnderscore => "_ discards a value and cannot be read",
        error.UnusedLocal => "local variable is never used",
        error.ProductTupleOnly => "products are made with tuples {a, b, c}; table literals are not product values",
        error.StructExpectedBody => "a struct value is a body whose exports name the fields: {.field = value}",
        error.UnionExpectedBody => "a tagged union value is a body whose single export names the active case: {.case = value}",
        error.StructBodyStatement => "a struct or tagged union value body holds assignments only; a bare expression has no field to fill",
        error.StructMissingField => "struct value body does not export a declared field",
        error.SumKeyNumeral => "a sum literal's key is the active case's index: {0: value}",
        error.ImportNotExportable => "an import binds a local qualifier symbol; it cannot write to the exports",
        error.SmallStringTooLong => "a SmallString literal must be at most 31 bytes",
        else => @errorName(e),
    };
}
