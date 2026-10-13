/*

  tree-sitter grammar for the Spore programming language.

  Mirrors the lexer/parser in src/spore/parser.zig and the token classification
  in src/spore/print.zig. Primitives are `#name` (pound), there is a
  `\inputs ret {body}` lambda form whose inputs are a paren-delimited
  `(name: Type, ...)` list, and a `{...}` brace literal is classified by its
  top-level content: a `:` makes a Table, a `,` makes a Product (tuple), and
  neither makes a Body. Bodies are statement sequences, so they may contain
  `label = value` assignments; a leading-dot label (`.name = value`) exports
  the binding.

  This grammar is the single source of truth; parser.c is generated with:

      tree-sitter generate

*/

module.exports = grammar({
    name: 'spore',

    extras: ($) => [
        /[\s\uFEFF\u2060\u200B]/,
    ],

    rules: {
        // A source file is a Body: a sequence of statements, optionally
        // separated by commas or semicolons.
        source_file: ($) => repeat(choice($._stmt, ',', ';')),

        // A statement is a binding or a single expression.
        _stmt: ($) => choice($.assign, $._node),

        // label = value  -- a binding. The label is a plain symbol (a local,
        // or `_` to discard) or a leading-dot export (`.name`).
        assign: ($) => seq($._label, '=', $._node),

        _label: ($) => choice($.symbol, $.export),

        // Anything that can appear as a value, expression, or table entry.
        _node: ($) => choice(
            $.sexpr,
            $.lambda,
            $.table,
            $.body,
            $.array,
            $.comment,
            $.string,
            $.raw_string,
            $.number,
            $.symbol,
            $.export,
            $.ref,
            $.prim,
        ),

        // ( a b, c )  -- space or comma separated children.
        sexpr: ($) => seq(
            '(',
            repeat(choice($._node, ',', ';')),
            ')',
        ),

        // \ (name: Type, ...) Ret { body }
        // The inputs are a paren-delimited list of `name: Type` pairs; an
        // empty list is `()`. The return type is a single node; the final
        // `{...}` is always a Body.
        lambda: ($) => seq('\\', $.inputs, $._node, $.body),

        // (name: Type, ...)  -- a lambda's input list. Commas separate the
        // entries; an empty list is `()`.
        inputs: ($) => seq(
            '(',
            optional(seq($.pair, repeat(seq(',', $.pair)), optional(','))),
            ')',
        ),

        // { k: v, k2: v2 }  -- key/value pairs.
        table: ($) => seq(
            '{',
            $.pair,
            repeat(seq(',', $.pair)),
            optional(','),
            '}',
        ),

        // key ':' value entry in a table or lambda input.
        pair: ($) => seq($._node, ':', $._node),

        // { a b } or { a, b } or { .field = v }  -- a Body (statements
        // separated by whitespace) or a Product (comma separated values).
        // Both are statement/value sequences and collapse to one node kind
        // for highlighting.
        body: ($) => seq('{', repeat(choice($._stmt, ',', ';')), '}'),

        // [ a, b ]  -- comma separated array.
        array: ($) => seq('[', repeat(choice($._node, ',', ';')), ']'),

        // // to end of line
        comment: ($) => token(seq('//', /[^\n]*/)),

        // "..." with escapes from the parser's set: \n \t \r \0 \\ \" \xHH.
        // The rule is permissive about which escape follows the backslash;
        // the compiler diagnoses unknown ones.
        string: ($) => token(seq('"', repeat(choice(/[^"\\]/, seq('\\', /./))), '"')),

        // `...` -- a raw string. Everything up to the next backtick is
        // contents, newlines and backslashes included; a backtick cannot
        // appear inside.
        raw_string: ($) => token(seq('`', repeat(/[^`]/), '`')),

        // [+-]?d+(.d+)?([eE][+-]?d+)?
        number: ($) => token(seq(
            optional(/[+\-]/),
            /[0-9]+/,
            optional(seq('.', /[0-9]+/)),
            optional(seq(/[eE]/, optional(/[+\-]/), /[0-9]+/)),
        )),

        // A dotted or plain symbol: one or more `[A-Za-z0-9_]` segments joined
        // by `.`, e.g. `a`, `abc123`, `bits.b8Add`, or `alpha.beta.gamma`.
        // A trailing or empty segment is a parse error, matching the parser.
        symbol: ($) => token(seq(
            /[A-Za-z_]/,
            /[A-Za-z0-9_]*/,
            repeat(seq('.', /[A-Za-z0-9_]+/)),
        )),

        // A leading-dot export label: `.name` (a body's exported binding).
        export: ($) => token(seq(
            '.',
            /[A-Za-z_]/,
            /[A-Za-z0-9_]*/,
            repeat(seq('.', /[A-Za-z0-9_]+/)),
        )),

        // @ + exactly 64 hex chars
        ref: ($) => token(seq('@', /[0-9a-fA-F]{64}/)),

        // #name  (any name; the parser resolves known primitives)
        prim: ($) => token(seq('#', /[A-Za-z_]/, /[A-Za-z0-9_]*/)),
    },
});
