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
    /// one package path (`sym = (#import "path")`).
    ImportArity,
    /// ImportPath is raised when an import's argument is not a String path.
    ImportPath,
    /// EmbedArity is raised when an `#embedFile` expression does not name
    /// exactly one file path (`(#embedFile "path")`).
    EmbedArity,
    /// EmbedPath is raised when an `#embedFile`'s argument is not a String
    /// path.
    EmbedPath,
    /// EmbedFileNotFound is raised when the Session did not supply bytes for
    /// an `#embedFile` path (the file is absent or unreadable). The error site
    /// attaches the path as a detail.
    EmbedFileNotFound,
    /// AmbiguousMain is raised when a package has more than one unassigned
    /// expression, so the compiler cannot tell which one is the package's main.
    AmbiguousMain,
    /// RemovedMain is raised when a `#main` directive is used: the directive
    /// no longer exists, and a package's main is its single unassigned
    /// expression.
    RemovedMain,
    NestedFileName,
    UnsortedFileSlice,
    UnsupportedBody,
    UnsupportedExpr,
    /// EmptyLut is raised when a lookup table has no cases (or only layout),
    /// so there is no entry to match and no value to return.
    EmptyLut,
    /// LutCatchAllNotLast is raised when a lookup table's `_` catch-all key is
    /// not the last case: the cases after it could never match.
    LutCatchAllNotLast,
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
    EmptyMatch,
    MatchValueNotConstant,
    MatchTypeMismatch,
    MatchTypeUnknown,
    /// MatchPatternNeedsType is raised when a #match brace/bracket pattern
    /// needs the input's statically-known type to resolve its fields.
    MatchPatternNeedsType,
    /// MatchPatternUnsupported is raised when a #match pattern is not one of
    /// the supported forms (a binding, a constant, or a brace/bracket
    /// destructuring pattern).
    MatchPatternUnsupported,
    /// MatchPatternArity is raised when a positional product or array
    /// pattern's element count differs from the input's field/element count.
    MatchPatternArity,
    /// MatchPatternNonContainer is raised when a pattern's form does not fit
    /// the input's type (e.g. a brace pattern on a list).
    MatchPatternNonContainer,
    /// MatchPatternShape is raised when a pattern extracts through a distinct
    /// shape that has no field names or case names (a non-Struct/TaggedUnion
    /// Distinct).
    MatchPatternShape,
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
    /// CompareTypeMismatch is raised by `#eq` (and therefore the
    /// two-expression `#check` form) when the operands' statically-known
    /// types differ.
    CompareTypeMismatch,
    /// CheckArity is raised when `#check` does not take one expression, or
    /// two expressions of the same type.
    CheckArity,
    /// CheckNotBit is raised when the single-expression `#check` form's
    /// expression is not a statically-known Bit.
    CheckNotBit,
    /// PipeArity is raised when `#=>` does not take a value followed by at
    /// least one proc.
    PipeArity,
    /// ModifyArity is raised when `#modify` does not take an initial value
    /// and a namespace of field overrides.
    ModifyArity,
    /// ModifyNonStruct is raised when `#modify`'s initial value is not a
    /// statically-known #Struct.
    ModifyNonStruct,
    /// ModifyExpectedBody is raised when `#modify`'s second argument is not a
    /// namespace body.
    ModifyExpectedBody,
    /// ModifyUnknownField is raised when a `#modify` namespace names a field
    /// the struct does not declare.
    ModifyUnknownField,
    /// ModifyDuplicateField is raised when a `#modify` namespace names a
    /// field more than once.
    ModifyDuplicateField,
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
    /// FnrArity is raised when a `#fnr` definition does not take a parameter
    /// list and a template body.
    FnrArity,
    /// ExpectedMacroParams is raised when a `#fnr` definition's first
    /// argument is not a list of symbols.
    ExpectedMacroParams,
    /// MacroFnArity is raised when a `#macro` definition does not take
    /// exactly one function expression.
    MacroFnArity,
    /// ExpectedMacroFn is raised when `#macro`'s argument is neither a lambda
    /// nor a symbol naming one.
    ExpectedMacroFn,
    /// MacroParamNotAST is raised when a function macro's parameter is not
    /// annotated #AST.
    MacroParamNotAST,
    /// MacroReturnNotAST is raised when a function macro does not return
    /// #AST.
    MacroReturnNotAST,
    /// MacroResultNotAST is raised when a function macro's evaluation does
    /// not produce an #AST value.
    MacroResultNotAST,
    /// MacroNotSupportedHere is raised when a function macro is used where
    /// only a syntactic expansion is possible (a return-type annotation).
    MacroNotSupportedHere,
    /// CannotCloseOver is raised when a `#proc` lambda references a variable
    /// from the enclosing scope that would have to be captured at runtime:
    /// a proc has no closure-context parameter, so the variable cannot be
    /// closed over at compile time.
    CannotCloseOver,
    /// ExpectedLambdaValue is raised when a `#proc`/`#closure` directive is
    /// applied to something other than a lambda expression.
    ExpectedLambdaValue,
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
    /// ExpectedDistinct is raised by `#base` when its operand's type is not
    /// statically known to be a Distinct, so there is no base to return.
    ExpectedDistinct,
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
    /// ZipArity is raised when `#zip` does not take exactly three arguments:
    /// two arrays and a proc.
    ZipArity,
    /// ZipUnsupportedContainer is raised when `#zip` is applied to something
    /// other than two known-size Arrays.
    ZipUnsupportedContainer,
    /// ZipLengthMismatch is raised when `#zip`'s two arrays have different
    /// lengths.
    ZipLengthMismatch,
    /// ZipElemMismatch is raised when a `#zip` proc's declared input type is
    /// not the product of the two arrays' element types.
    ZipElemMismatch,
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
    /// SumKeyNumeral is raised when a Sum value's key is not a plain numeral
    /// (`0: v`, `1: v`): the key is the active case's index.
    SumKeyNumeral,
    /// ImportNotExportable is raised when an import binding's label writes
    /// to an export (`.sym = (#import "path")`): imports bind a local
    /// qualifier symbol only.
    ImportNotExportable,
    /// SmallStringTooLong is raised when a string literal is packed into a
    /// SmallString but exceeds its 31-byte capacity.
    SmallStringTooLong,
    /// CompileTimeASTRequired is raised when an operand that must be a
    /// compile-time #AST (the argument of #compileAST or #TypeOfEval) is not
    /// one: it is not a quote and does not resolve to an AST constant.
    CompileTimeASTRequired,
    /// InvalidASTValue is raised when a value claiming to be #AST is
    /// malformed: a child is not #AST, a case has the wrong number of
    /// children, or a bind appears outside a Spore.
    InvalidASTValue,
    /// TypeUnknown is raised when an expression's static type is not known,
    /// so #TypeOf/#TypeOfEval has nothing to report.
    TypeUnknown,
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
        error.EmptyLut => "a lookup table must have at least one case",
        error.LutCatchAllNotLast => "a `_` catch-all must be the last case",
        error.UnsupportedBody => "unsupported expression form",
        error.EmptyBody => "a body must contain a final expression",
        error.UndefinedSymbol => "undefined symbol",
        error.UnknownPrim => "no such primitive",
        error.UnknownDirective => "unknown directive",
        error.ExpectedDirective => "expected a directive",
        error.InvalidDirective => "invalid directive",
        error.ImportArity => "an import must name exactly one package path",
        error.ImportPath => "an import path must be a String",
        error.EmbedArity => "#embedFile takes exactly one file path",
        error.EmbedPath => "an #embedFile path must be a String",
        error.EmbedFileNotFound => "could not find a file to embed",
        error.AmbiguousMain => "more than one expression could be the package's main; the compiler doesn't know which one to use",
        error.RemovedMain => "the #main directive was removed; a package's main is its single unassigned expression",
        error.TestArity => "test takes a description and a proc",
        error.TestDescNotConst => "test description must be a compile-time String",
        error.TestProcMismatch => "test body must be a #Proc",
        error.DuplicateTest => "duplicate test name",
        error.DuplicateSymbol => "duplicate symbol",
        error.NestedFileName => "file names must be single path elements",
        error.UnsortedFileSlice => "package files must be sorted by name",
        error.MatchTypeMismatch => "match arm types differ",
        error.ExpectedMatchCases => "match requires a `{key => value, ...}` case list",
        error.EmptyMatch => "match requires at least one arm",
        error.MatchPatternNeedsType => "a #match pattern needs the input's statically-known type",
        error.MatchPatternUnsupported => "unsupported #match pattern",
        error.MatchPatternArity => "#match pattern must name every field or element",
        error.MatchPatternNonContainer => "#match pattern does not fit the input's type",
        error.MatchPatternShape => "#match pattern requires a #Struct or #TaggedUnion input",
        error.MatchValueNotConstant => "match case must be a constant, a binding, or a destructuring pattern",
        error.MatchTypeUnknown => "match arm type is not statically known",
        error.AddTypeMismatch => "add requires two equally-sized #Array[#Bit, n] arguments",
        error.AddWidthUnsupported => "add currently supports only #Array[#Bit, 32]",
        error.XorTypeMismatch => "xor requires two matching operands: two Bits, or two #Array[#Bit, n] values of the same width",
        error.CompareTypeMismatch => "compared values must have the same type",
        error.CheckArity => "#check takes a value, or two values of the same type",
        error.CheckNotBit => "#check's value must be a Bit",
        error.PipeArity => "#=> takes a value and at least one proc",
        error.ModifyArity => "#modify takes an initial value and a namespace of fields to override",
        error.ModifyNonStruct => "#modify requires a #Struct value",
        error.ModifyExpectedBody => "#modify requires a namespace of field overrides: {.field = value}",
        error.ModifyUnknownField => "#modify names an undeclared field",
        error.ModifyDuplicateField => "#modify names a field more than once",
        error.MacroArity => "macro called with the wrong number of arguments",
        error.FnrArity => "#fnr takes a parameter list and a template body",
        error.ExpectedMacroParams => "fnr parameters must be a list of symbols",
        error.MacroFnArity => "#macro takes one function",
        error.ExpectedMacroFn => "#macro takes a function: a lambda or a symbol naming one",
        error.MacroParamNotAST => "a macro's parameters must be #AST",
        error.MacroReturnNotAST => "a macro function must return #AST",
        error.MacroResultNotAST => "a macro function did not produce an #AST value",
        error.MacroNotSupportedHere => "a #macro function cannot be used in a return-type annotation yet",
        error.CannotCloseOver => "variable cannot be closed over at compile time",
        error.ExpectedLambdaValue => "expected a lambda",
        error.StructArityMismatch => "struct literal must name every field exactly once",
        error.StructUnknownField => "struct literal names an undeclared field",
        error.StructDuplicateField => "struct literal names a field more than once",
        error.DuplicateCaseKey => "lookup table repeats a case key",
        error.StructTooManyFields => "a struct can have at most 255 fields",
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
        error.ExpectedDistinct => "base requires a statically-known Distinct value",
        error.LoopArity => "loop takes an initial state, a shouldRun proc and a transition proc",
        error.LoopProcMismatch => "loop expects shouldRun: Proc[T, Bit] and transition: Proc[T, T]",
        error.MapArity => "map takes a container and a proc",
        error.MapUnsupportedContainer => "map supports only known-size arrays and lists",
        error.ListLenNonList => "listlen requires a statically-known List",
        error.MapElemMismatch => "map proc's input type does not match the container's element type",
        error.FilterArity => "filter takes a list and a proc",
        error.FilterUnsupportedContainer => "filter supports only lists",
        error.FilterElemMismatch => "filter proc's input type does not match the list's element type",
        error.FilterPredicateMismatch => "filter proc must return Bit",
        error.FlattenArity => "flatten takes a nested container",
        error.FlattenUnsupported => "flatten supports only arrays of arrays and lists of lists",
        error.ZipArity => "zip takes two arrays and a proc",
        error.ZipUnsupportedContainer => "zip supports only known-size arrays",
        error.ZipLengthMismatch => "zip arrays must have the same length",
        error.ZipElemMismatch => "zip proc's input type must be the product of the element types",
        error.WhichNonSum => "which requires a statically-known Sum or tagged union; unwrap an erased value first",
        error.ExportQualifier => "cannot write to a qualified namespace; assign to plain names or to the exports with .name = value",
        error.ReadUnderscore => "_ discards a value and cannot be read",
        error.UnusedLocal => "local variable is never used",
        error.StructExpectedBody => "a struct value is a body whose exports name the fields: {.field = value}",
        error.UnionExpectedBody => "a tagged union value is a body whose single export names the active case: {.case = value}",
        error.StructBodyStatement => "a struct or tagged union value body holds assignments only; a bare expression has no field to fill",
        error.StructMissingField => "struct value body does not export a declared field",
        error.SumKeyNumeral => "a sum literal's key is the active case's index: 0: value",
        error.ImportNotExportable => "an import binds a local qualifier symbol; it cannot write to the exports",
        error.SmallStringTooLong => "a SmallString literal must be at most 31 bytes",
        error.CompileTimeASTRequired => "#compileAST and #TypeOfEval need a compile-time AST: a quoted expression or a reference to one",
        error.InvalidASTValue => "invalid AST value",
        error.TypeUnknown => "the expression's type is not statically known",
        error.InvalidStringEscape => "invalid escape sequence in a string; use \\n, \\t, \\r, \\0, \\\\, \\\", \\xHH, or a backtick string for literal bytes",
        // A panic (e.g. a failed #check) that ran during compile-time
        // constant folding has no location detail left to report; the
        // runtime fault value carries it.
        error.Faulted => "the program faulted",
        else => @errorName(e),
    };
}
