---
name: want-paths
description: Select Want target inputs, outputs, and parameter grants with path sets.
---

# Select paths

[Build recipes](./../SKILL.md) · [Want CLI](./../../../SKILL.md)

## Declare only the files a target reads

In a `.want` or `.wants` file:

```spore
paths = (#import "want:build/paths")

.input = [
	(paths.unit "./go.mod"),
	(paths.prefix "./src/"),
	(paths.suffix ".proto"),
]
```

The list is OR'd. `unit` selects one path, `prefix` all paths with a prefix,
and `suffix` all paths with a suffix. `(paths.and [set ...])` selects the
intersection of its sets, and `(paths.not set)` selects the complement.
An empty list means no inputs. `{.all = {}}` selects everything when a
`paths.Set` is expected; use it only when the target genuinely needs the whole
tree.

Input paths are module-root-relative unless prefixed with `./`, which means
the planning file's directory. In `app/build.want`, `./src/` selects
`app/src/`; the paths in `ctx.input` still retain the `app/` prefix. Absolute
paths and `..` segments are rejected. Include the trailing `/` when selecting
a directory prefix so `src/` does not also select `src-old/`.

## Declare a generator's output names

Inside a target in a `.wants` file:

```spore
.output = [
	(paths.suffix ".pb.go"),
	(paths.suffix ".twirp.go"),
]
```

Output sets and returned files are relative to that file's parent directory.
Every written path must match a declared output; different targets must not
claim overlapping outputs. Unit `.want` files derive their output path from
the filename and do not declare `.output`.

## Query those outputs from the CLI

```sh
want build 'api/*'
want generate '*.pb.go' '*.twirp.go'
```

CLI queries use path, `prefix*`, `*suffix`, or `*`, not general shell globs.
Quote wildcards. Prefer a narrow prefix when possible: a suffix can match
inside any directory-producing target and thus select extra work. Ignore
generated files in `.wantignore` before materializing them.
