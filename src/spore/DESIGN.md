# Spore
Spore is a programming language cosmetically resembling a LISP.

## Build Context
A spord build context is a mapping from arbitrary string paths to package source files.

## AST

### Intrinsics
Intrinsics are directives to the compiler to perform some basic action, like creating a definition, or importing another package, or defining constant data, or arranging for a computation to be performed at runtime.

All intrinsics start with `#`
Below are some examples
```spore
#import
#embedFile
#test
#check
#=>
#list
#match
#modify
#loop
#map
#filter
#flatten
#AST
#compileAST
#TypeOf
#TypeOfEval
#fnr
#macro
```

Whenever the user sees an intrinsic, they know they can't reason about the behavior using only their knowledge of the spore userspace, they have to look at the documentation for the intrinsic.

`(#embedFile "path")` evaluates to a `String` holding the referenced file's
bytes, like a string literal whose contents come from a file. The path is
resolved like an import (relative to the containing source, or explicitly
prefixed such as `"core:..."`), and the Session loads the bytes at build time;
an unknown or unreadable path is a compile error. It may appear in any value
position, not only at a package top level.

### Symbols
Symbols are used to refer to something else by name

Here are a few valid symbols
```spore
a
abc
abc123
```

A name with one or more `.`s is a DotPair: a sequence of symbols separated
by dots, e.g. `alpha.beta` or `alpha.beta.gamma`. Its first segments name an
imported package and the segment after the package names one of its exports:
`bits = (#import "core:bits")` makes `bits.b8Add` and `bits.NS` available. When
the whole dotted name does not resolve to an import, its first segment is a
value and each following segment names a field of a `#Struct` or the active
case of a `#TaggedUnion`, e.g. `point.x` or `shape.circle`. Empty segments
(`a..b`) are a parse error.

### SExpr
SExpr are used for computation
```
(bits.b32Add 1 2)
```

They are also used for compiler directives
```
(#list 1 2 3 4)
(#match x {0 => "a", 1 => "b"})
```

Types, products, sums, and arrays can be called.

A type expression in head position applied to one argument sets that
argument's expected type; a mismatch is an error:
```
(B8 1)                        // 1 as an 8-bit value
((#Struct {.a = B8, .b = B16}) {.b = 2, .a = 1})
(String "hello")
((#Product B8 B16) {1, 2})
```

A value whose type is a Product, Sum, Array, or List is a function from
`Size` to values: calling it reads the indexed field/case/slot.
```
(p 0)      // field 0 of the Product p
(s 1)      // case 1 of the Sum s
(xs i)     // element i of Array/List xs
```
A Product or Sum index must be statically known (the result carries the
field/case's static type); an Array or List index may be dynamic. Symbolic
`#Struct`/`#TaggedUnion` member access uses dots (`point.x`), not call
syntax.

### Comments
Comments start with `//` and extend to the next new line.
There are no multi-line comments in spore.

```
// this is a comment

/// As a convention, doc comments have ///, but the compiler doesn't care past the first //
```

### Strings
Strings are literal values of type `String` (`(#List Byte)`). A double-quoted
string (`"..."`) interprets escape sequences: `\n`, `\t`, `\r`, `\0`, `\\`,
`\"`, and `\xHH` (two hex digits); an unknown escape is a parse error. A
backtick string (`` `...` ``) takes every byte between its delimiters
literally, newlines and backslashes included; a backtick cannot appear in its
contents. Multi-line text (e.g. shell scripts) is written with backticks.

In the AST a String node holds the raw text between the delimiters and the
`backticks` flag records which form it was; consumers decode a double-quoted
literal with `ast.decodeStringEscapes` (or `astx.Tree.stringValue`).

### Array
Arrays are comma separated lists of nodes, enclosed in '[]'.
Arrays are used to construct Mycelium Arrays and Lists.
All of the nodes in an Array must evaluate to values of the same type.

Below are some examples of arrays
```
["a", "b", "c"]

[
  "a",
  "b", 
  "c",
]

[123, 456, 789]
```

### Tuples
Tuples are a comma separated list of nodes, enclosed in '{}'.
Unlike an Array, they do not need to be the same type.

```
{a, b, c}

{
  "a string",
  123,
  "note the trailing comma",
}
```

### Colon Pairs
A colon pair joins two values with `:`. Its natural type is the two-field
Product of the sides' types, so `a: b` is equivalent to the tuple `{a, b}`.
Pairs fold right: `a: b: c` is `a: (b: c)`; the `:` must follow its left
value on the same line. Against an expected Sum, a pair whose left side is a
plain numeral is that Sum's value: `0: payload` selects case 0.

```
1: "one"        // Product[Array[Bit,1], String]
0: "zero"       // case 0 of an expected Sum
```

On a type, `.` accesses members: `S.field` for a `#Struct` and `U.case` for
a `#TaggedUnion` evaluate to an AnyType of the member's type, usable in type
expressions; `E.VARIANT` for a `#Enum` is that variant's value (enum variant
names are capitalized by convention). This also works through imports
(`pkg.Type.member`).

### LUT
A LUT (look-up table) is a comma separated list of Cases, where a Case joins
a key and a value with `=>`. A LUT compiles to a Proc: the input is compared
against each case's key in order, and the matching case's value is the
result. A `_` key is a catch-all that matches anything and must be the last
case. The `#match` directive's case list is a LUT; a case matches when the
input equals the case's key.
```
{
  "a" => 123,
  "b" => 456,
  "c" => 789,
}
```
The natural type of a LUT is `(#Proc In Out)`, where `In` is the keys'
common natural type and `Out` is the values' common natural type (all keys
must share one type and all values one type). An expected Proc type instead
types the keys and values directly, so a table can be coerced to a wider
input/output. A lambda whose body is a LUT is a table-defined proc: its
declared parameter list is the input and its declared return type the
output, and the keys are matched against that input (for two or more
parameters, the input is the parameter product, so keys are tuples):
```
.AND = \(a: #Bit, b: #Bit) #Bit {
  {0, 0} => 0,
  {1, 0} => 0,
  {0, 1} => 0,
  {1, 1} => 1,
}

// A `_` catch-all is the default arm.
.sign = \(x: B8) B8 {
  0 => 0,
  _ => 1,
}
```
The compiler rejects a LUT that names the same key more than once, and a
`_` catch-all that is not the last case. Keys compare structurally:
composites compare child-wise, and literal contents are normalized (e.g. `1`
and `01` are the same key).

### Lambda
Lambdas are used to build procedures and closures.
```
// computes a + 2b
\(a: B32, b: B32) B32 {
  (#add a (#add b b))
}
```

Lambda inputs are written `(name: Type, ...)` — a comma-separated list,
surrounded by parens. An empty input list is `()`. The removed brace form
`\{name: Type}` is a parse error. The return type is mandatory; a lambda
whose body is a LUT is a table-defined proc (see LUT).

A lambda that references no enclosing-scope variable compiles to a plain
`Proc` (its input is `In`). A lambda that captures enclosing-scope variables
compiles to a closure: a value of the `(#Closure In Out Ctx)` type, which is
a Distinct over `Product[Ctx, Proc[Product[Ctx, In], Out]]`. The captured
environment is bound when the closure value is created; calling it supplies
`In` and passes the bound `Ctx` to the inner proc. Captured variables must
have statically-known types. `#map` and `#loop` accept closures and supply
their context on every application. A non-capturing lambda used where a
closure type is expected is wrapped automatically with an empty context.

AnyValue and AnyType conversions are explicit: `#anyValue` boxes a value in
the AnyValue format, `#anyType` boxes a type descriptor, and `#unwrap`
recovers the boxed value or descriptor.

A Distinct's base is the type it marks: `(#Base D)` resolves a Distinct type
`D` to that base (the Product of a `#Struct`, the Sum of a `#TaggedUnion`,
and so on), and `(#base x)` evaluates a Distinct value `x` to its base value.
`#Base` changes a type; `#base` strips the mark from a value.

### Lists
`(#map container fn)` applies `fn` to every element of a known-size Array
(a concat tree) or a List (a loop) and collects the results.
`(#filter list pred)` keeps the elements of a List for which the predicate
`pred` returns `1`, preserving order: `pred` must be a `Proc[Elem, Bit]` and
the result is a `List[Elem]`. Both accept closures and supply their context on
every application.
`(#flatten container)` concatenates one level of nesting: an
`Array[Array[T, m], n]` becomes an `Array[T, n*m]`, and a `List[List[T]]`
becomes a `List[T]`.
`(#zip a b fn)` walks two Arrays of equal, statically-known length in
lockstep: `fn` must be a `Proc[Product[A, B], R]` (where `A` and `B` are the
element types) and the result is an `Array[R, n]`.

### Checks and Pipelines
`(#check expr)` requires `expr` to be a `Bit` and faults the machine when it
is not `1`, evaluating to `Unit` otherwise. `(#check a b)` is
`(#check (#eq a b))`: the two values must have the same type. A failing
check's fault value is a compile-time `String` naming the check's location
(`file:line:col`), so a failure reports where it happened.
`(#=> data f1 f2 ...)` threads `data` through the procs (or closures): `f1`
must be a `Proc[Data, Out1]`, `f2` a `Proc[Out1, Out2]`, and so on; the
result is the last step's output. `data` is compiled against the first
step's input type, so literals widen to it. The intrinsic is spelled `#=>`,
one token.

### Quoting and #AST
A quote is written `'expr` and wraps the next value in a Quote node. The
compiler does not compile a quote: it translates the quoted AST into a value
of the `#AST` type, a TaggedUnion with one case per AST node kind (`symbol`,
`number`, `sexpr`, `tuple`, `lambda`, ...; a Spore statement is the `bind`
case). Quoted code is data, so `'(#panic missing)` compiles fine even though
neither the panic nor `missing` is resolved.

`#AST` names the quoted node's type. AST values are ordinary values: they can
be stored in a body, passed to procs, compared with `#eq`, and inspected
(`(#which ast)` is the node kind's case index, and `ast.case` reads a case's
payload).

`(#compileAST ast)` compiles the AST an `#AST` value holds at the call site.
Its operand must be a compile-time AST — a quote, or a symbol/def/import bound
to one — and the AST is compiled there, so it resolves names in the call
site's scope and takes the call's expected type. `(#TypeOfEval ast)` is its
static companion: it compiles the AST for its type only and evaluates to an
`AnyType` (the type `(#compileAST ast)` would produce).

`(#TypeOf expr)` evaluates to an `AnyType` holding `expr`'s static type
without evaluating it: `(#TypeOf 123)` is `B7`, and `(#TypeOf q)` for an
`#AST` value `q` is `#AST`. A bare `#AST` in expression position evaluates to
the boxed AST type (the same value `(#anyType #AST)` produces).

### Macros
A **find-and-replace macro** is `X = (#fnr (params) body)`: a call
`(X a b ...)` substitutes the argument forms into the template body and
compiles the result at the call site.

A **function macro** is `X = (#macro fn)`, where `fn` is a lambda (or a
symbol naming one) whose parameters are all annotated `#AST` and which
returns `#AST`. A call `(X a b)` passes each argument's form to the function:
the caller writes ordinary code and the compiler quotes it. The compiler
compiles and evaluates the function at compile time through the compilation's
MVM, then compiles the AST it returns at the call site, exactly as if it had
been written `(#compileAST ...)`. For example:

```
.Id   = (#macro \(x: #AST) #AST { x })          // (Id (#add 1 2)) is 3
.Answer = (#macro \() #AST { '(B32 42) })       // (Answer) is 42
```

Function macros expand in expression and type positions. A return-type
annotation cannot expand one yet (`#fnr` still can). Macros have no runtime
representation: their definitions are dropped from the package namespace, and
macros are package-local.

### Lazy
```
\B32 { 1234 }
\String { "hello world" }
```

### Spore
A Spore is a sequence of statements enclosed in `{}`, without commas.
They are the unit of modularization in Spore, and are used to hide complexity.
A whole file is also parsed as a Spore.
Directories are parsed the same as concatenating the files and then parsing that.
A statement is either a binding or a single expression:
```
{
  x = 42
  y = (#add x 1)
  (#add x y)
}
```
A binding is written `label = expr`; its value may refer to bindings
earlier in the same Spore. The value of a Spore is its last single
expression.

A Spore viewed from the outside, is equivalent to a namespace `(#List (#Product String AnyValue))`.
If there is a naked expression (at most one is allowed), then that will be assigned to the empty string in the resulting namespace.
At file scope a binding (`x = expr`) defines `x` in the Spore namespace.

Each statement in a Spore can either be:
1. an assignment to a local variable
```
localVariable = 42
```

2. Or an assignment to an exported variable (a DotPair with an empty
   qualifier). The export is also bound as the local `exportedVariable`
   (the locals are a superset of the exports).
```
{
  .exportedVariable = 42
}
```

3. An assignment to `_`, which discards the value: `_` is not a valid
   symbol, can never be read, and may be assigned more than once. The
   discarded expression is still evaluated for its effects (a call that
   faults, a `#check`, ...); only its result is dropped.
```
_ = (someproc 1 2 3)
```

4. An unassigned expression.
```
(callee "arg1" 2)
```

Writing to any other qualified symbol (`q.a = v`) is an error: imports bind
read-only aliases, and only a Spore's own exports are writable. Reading `.a`
has no form either — exports are reachable as plain names.

Spore (the language) views each Spore (the AST type) as having:
1. A set of exports (which may be empty)
2. A set of locals (a superset of the exports)
3. A set of unassigned expressions

Every local variable must be read at least once; exports and `_` are
exempt. Lambda and Lazy bodies may contain exports, but they carry no
meaning beyond the local binding.

At file scope a plain assignment (`x = expr`) is a local of the package's
body: resolvable while compiling, but only `.x = expr` writes to the
Spore's exported namespace — and only exported symbols (plus `test/`
entries and the main) appear in the final package namespace.

Spore's are used by some of the # primitives to specify data.
Struct and TaggedUnion types are declared with Spores whose exports name
the fields, and their values are bodies whose exports fill them:
```spore
MyStructTheType  = (#Struct {.fieldA = B32})
myStructTheValue = (MyStructTheType {
  temp1   = 41
  temp2   = 1
  .fieldA = (#add temp1 temp2)
})
```
Note how only the .fieldA is exported for use. The set of exported symbols
must match the struct's fields exactly (every field exported exactly once;
no extra exports). A TaggedUnion value body exports exactly one name: the
active case. Bare expressions are not allowed in these bodies.
`myStructTheValue.fieldA` reads a field back out.

`(#modify value {.field = expr, ...})` overrides selected fields of a `#Struct`
value. It evaluates to the same struct type with each named field replaced and
every other field unchanged; the namespace may name any subset of the struct's
fields, and its override expressions compile against those fields' declared
types. It lowers to `SET_FIELD` instructions on the struct's base Product, so
the struct's mark (and field names) are preserved:
```spore
value2 = (#modify value {.fieldB = "override"})
```

Products are constructed from tuples `{a, b, c}` and colon pairs `a: b`. A
bare Sum value is a colon pair with a numeral key naming the active case:
`0: "abc"` or `1: "abc"`. Enum values are named through their type:
`E.VARIANT`, with variant names capitalized by convention (e.g. `ZIP`,
`GZIP`).

## Natural Types
Every expression has a *natural type*: the type it is given when no expected type constrains it.
An expected type — a lambda parameter or return
annotation, a struct/union field, an explicit `(T ...)` application, or the
expected-type map passed to the compiler — supplies context, and under it much more coercion is allowed: number widening, a `String` into any string-typed position, a tuple into a `#Product`, an array into a `#List`/`#Array`, a lambda into a `#Proc`/`#Closure`, a LUT into a `#Proc`, a body into a struct/union value, and Bit ↔ `Array[Bit, 1]`.

Without an expected type, the compiler assigns literals their natural types:

| AST node | Natural type |
| --- | --- |
| `ast.Number` `0`, `1` | `Bit` |
| `ast.Number` other | the smallest `(#Array Bit n)` that fits the value |
| `ast.Tuple` | a `(#Product ...)` of the elements' natural types |
| `ast.ColonPair` | the two-field `(#Product A B)` of the sides' natural types |
| `ast.Array` | a `(#List T)` where T is the common natural type of the elements |
| `ast.String` | `String` |
| `ast.Lambda` | `(#Proc In Out)` from its annotations |
| `ast.LUT` | `(#Proc In Out)` where In/Out are the keys'/values' common natural types |
| `ast.Lazy` | `(#Lazy T)` from its annotation |
| `ast.Quote` | `#AST` |

Symbols and dotted references take the type of the value they resolve to.
An SExpr has no natural type: its type must be inferred from its callee (or
supplied by an expected type); when neither is possible, the expression is a
compile error. Spore code that needs a wider literal than its natural width
writes it with an explicit type application, e.g. `(B32 42)`.

## Compiler
The compiler always produces a Package, from a set of files or from a single file (a script).
A script is a one-file package: its single unassigned top-level expression is its result.

### Expected Types
The compiler takes an expected-type map alongside the package: it maps an
exported symbol name to the type that symbol's value must have. The empty
name constrains the single unassigned top-level expression. A name absent
from the map is unconstrained and may still be exported. A constrained value
that does not conform is a compile error, and an expected type enables the
coercions listed under Natural Types.

### Package Roots
Each file is a forest of AST nodes.
These AST's are called the root AST nodes for the file.
A file can have any number of roots.
When compiling a package (from a set of files), no definition can be defined multiple times across the whole set of files.

A package level definition is a top-level assignment. The label is defined
in the package's namespace and its value may reference earlier assignments,
definitions, imports, and builtins.
```spore
symbol = "string value"
```

Import a package by path and bind it to a symbol. The package's exported
symbols become available as qualified symbols (QSymbols) `symbol.name`
anywhere in the file. The binding is a top-level assignment whose value is
`(#import "path")`; the symbol is the qualifier and is not itself a value. The
import must name exactly one path. A standard library is selected with its
namespace prefix (`want:`, `core:`); a path with no colon resolves in the same
source as the importing file.
```spore
mypackage = (#import "path/to/mypackage")
// mypackage.aFunction, mypackage.aConstant, mypackage.aType
```

Mark the entrypoint for a package by leaving a single unassigned top-level
expression in its files. A package may have no entrypoint, but it may not have
more than one unassigned expression across all of its files. The entrypoint
is stored in the package namespace under the empty name:
* a constant expression is stored as its value, wrapped in an AnyValue like
  every other namespace entry;
* an SExpr is compiled to a Lazy, so the consumer decides when to run it.
```spore
\(ctx : Ctx) String { "hello world" }
```

Register a test. The runner runs every `test/` symbol in the namespace.
```spore
(#test "name" \() Unit {0})
```
