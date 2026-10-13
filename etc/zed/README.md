# Spore for Zed

A [Zed](https://zed.dev) language extension for the [Spore] programming
language: syntax highlighting, bracket matching, indentation, and folding,
backed by a tree-sitter grammar that mirrors the hand-written parser in
[`src/spore/parser.zig`](../../src/spore/parser.zig).

The tree-sitter grammar lives in [`../tree-sitter-spore/`](../tree-sitter-spore)
and is the single source of truth for the parse. This directory is just the Zed
extension that loads it.

## Layout

```
etc/
├── tree-sitter-spore/          # the grammar package
│   ├── grammar.js              #   grammar definition (source of truth)
│   ├── tree-sitter.json        #   grammar metadata (name, scope, file types)
│   ├── package.json            #   tree-sitter CLI package metadata
│   ├── queries/                #   highlights.scm, folds.scm, indents.scm
│   ├── src/parser.c            #   generated (ABI 15), checked in
│   └── test/corpus/basics.txt  #   grammar corpus tests
└── zed/                        # the Zed extension
    ├── extension.toml          #   manifest; [grammars.spore] points at the grammar
    ├── languages/spore/        #   config.toml + queries copied for Zed
    └── README.md
```

## How Zed loads the grammar

Zed does **not** read a vendored `grammars/` directory. For each entry under
`[grammars.*]` in `extension.toml`, Zed:

1. clones `repository` at the pinned `rev`,
2. into `etc/zed/grammars/<name>/` (i.e. `etc/zed/grammars/spore/`),
3. then compiles `<clone>/<path>/src/parser.c` to WebAssembly with
   [wasi-sdk] (`path` is relative to the repository root; here
   `path = "etc/tree-sitter-spore"`).

`etc/zed/grammars/` is a clone and is git-ignored.

## Prerequisites

- A recent Zed.
- Rust via [rustup]. Zed installs the `wasm32-wasip2` target automatically, but
  only Rust-based extensions compile Rust; this extension has no Rust code.
- [wasi-sdk] to compile the tree-sitter C parser. Zed downloads it
  automatically; set `WASI_SDK_PATH` to use an existing install instead.
- Optional: the `tree-sitter` CLI (0.25.x) to regenerate `parser.c` and run the
  corpus tests.

## Load it in Zed (dev extension)

1. In Zed, open the command palette and run
   **`zed: install dev extension`** (or use the Extensions page and click
   **Install Dev Extension**).
2. Select this directory: `etc/zed`.
3. Zed reads `extension.toml`, clones the grammar repository at `rev` into
   `etc/zed/grammars/spore/`, and compiles it. Watch progress/errors in the
   log (`zed: open log`, or launch with `zed --foreground` for verbose output).
4. Open any `.sp` file — the language should be detected as **Spore**.

The installed dev extension is a symlink to this directory, so Zed picks up
changes to the queries and manifest when you rebuild it
(**`zed: rebuild dev extensions`**).

## Iterating on the grammar

Zed clones the grammar from `repository` at the pinned `rev`. It does **not**
see uncommitted working-tree edits, so the loop is commit-first:

1. Edit `etc/tree-sitter-spore/grammar.js`.
2. Regenerate and test the parser (below), then commit.
3. Point `rev` at the new commit:
   ```sh
   sed -i "s/^rev = .*/rev = \"$(git rev-parse HEAD)\"/" etc/zed/extension.toml
   ```
4. Push (if `repository` is the remote URL) and run
   **`zed: rebuild dev extensions`**.

### Faster local loop (no push)

Set `repository` to a `file://` URL that points at this repository:

```toml
[grammars.spore]
repository = "file:///absolute/path/to/want2"
rev = "<sha>"
path = "etc/tree-sitter-spore"
```

`git fetch` still reads only committed objects from the local repo, so commit
your grammar changes before bumping `rev`. This avoids pushing every iteration;
switch `repository` back to the remote URL before publishing.

## Regenerating the parser

`src/parser.c` is checked in so the extension builds without the tree-sitter
CLI. After editing `grammar.js`:

```sh
cd etc/tree-sitter-spore
tree-sitter generate     # rewrites src/parser.c, src/grammar.json, src/node-types.json
tree-sitter test         # run the corpus in test/corpus/
```

The grammar is spot-checked against the repository's real programs with:

```sh
tree-sitter parse path/to/file.sp   # look for ERROR nodes
```

## Syntax covered

| Construct | Example | Node |
|---|---|---|
| S-expression | `(f a b, c)` | `sexpr` |
| Lambda | `\(ctx: t) Ret { body }` | `lambda` (`inputs` + ret + `body`) |
| Inputs | `\(a: A, b: B)` / `\()` | `inputs` (`pair`) |
| Table | `{ k: v, k2: v2 }` | `table` (`pair`) |
| Product / Body | `{ a, b }` / `{ a b }` | `body` (folded together for highlighting) |
| Binding | `x = e`, `.x = e`, `_ = e` | `assign` (`symbol` / `export`) |
| Array | `[ a, b ]` | `array` |
| Comment | `// to end of line` | `comment` |
| String | `"..."` (escapes: `\n \t \r \0 \\ \" \xHH`) | `string` |
| Raw string | `` `...` `` (verbatim, multi-line) | `raw_string` |
| Number | `[+-]?\d+(\.\d+)?([eE][+-]?\d+)?` | `number` |
| Symbol | `[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)*` (e.g. `bits.b8Add`) | `symbol` |
| Export label | `.name` | `export` |
| Ref | `@<64 hex>` | `ref` |
| Primitive | `#name` (e.g. `#def`, `#Array`, `#match`) | `prim` |

## Notes / limitations

- Highlighting treats `{a, b}` (Product) and `{a b}` (Body) as one `body` node.
  Both have distinct parses in the Zig compiler; split them later if
  Product-versus-Body styling is ever wanted.
- `grammar.js` lexes any `#name` as a `prim`; whether a name is a real
  primitive is a semantic concern of the compiler, not the grammar.

[Spore]: ../../src/spore
[rustup]: https://www.rust-lang.org/tools/install
[wasi-sdk]: https://github.com/WebAssembly/wasi-sdk
