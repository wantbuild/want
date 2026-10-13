; ============================================================================
; Spore highlight queries.
; Mirrors node kinds in src/spore/parser.zig / ast.zig. More specific rules
; come first so they win over the generic symbol/variable capture.
; ============================================================================

; ---- comments & literals ----
(comment) @comment
(string) @string
(raw_string) @string
(number) @number

; ---- a @... content ID reference ----
(ref) @string.special.symbol

; ---- primitives ----
; Type constructors
((prim) @type.builtin
  (#match? @type.builtin "^(Array|Sum|Product|List|Distinct|Bit|Lazy|Proc)$"))
; Everything else is a keyword-ish primitive
(prim) @keyword

; ---- table keys ----
(table (pair . (symbol) @property))

; ---- lambda parameter names ----
(inputs (pair . (symbol) @variable.parameter))

; ---- exported bindings (.name) ----
(export) @property

; ---- lambda head marker ----
(lambda "\\" @keyword.operator)

; ---- punctuation ----
["(" ")" "[" "]" "{" "}"] @punctuation.bracket
["," ";"] @punctuation.delimiter
[":" "="] @punctuation.delimiter

; ---- sexpr heads are calls ----
(sexpr . (symbol) @function)

; A generic symbol is a variable/type reference. Dotted names read as
; namespaced references; highlight the last segment as the callee.
(symbol) @variable
