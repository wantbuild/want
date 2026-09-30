# Module Files

Want operates on units called Modules.  A Module is a filesystem tree with a
file named `WANT` at its root.

The `WANT` file provides module level configuration and doubles as a sanity
check that a directory is supposed to be built by Want.  It is a Spore body
that evaluates to a module config:

```spore
.deps = [
    {"want", \(_: Ctx) FS LATEST},
]
```

## `.deps`
`.deps` lists the module's dependencies.  Each dep is a tuple of a name and a
proc that produces the dependency's filesystem from a build context
(`(#Product String (#Proc build.Ctx build.FS))`).  At plan time every dep's
proc runs and its returned filesystem is registered as a Spore source under
`<name>:`; planning files import its packages as `<name>:pkg`.

The `WANT` file is compiled with a preamble binding `Ctx` (`build.Ctx`), `FS`
(`build.FS`, a `wantfs.Segment`) and `LATEST` (the compiled-in want standard
library as an FS), so the default dep above gives the module the standard
library under `want:` without any imports.  The spore standard library
(`core:`) is always implicit; a module that does not declare a `want` dep has
no want stdlib.  `want init` writes the default config above.

## `.wantignore`
Which paths are imported into the module is configured separately, by a root
`.wantignore` file.  It uses gitignore-style patterns, one per line: any path
matching a pattern is left out of the imported module tree.

By default a project that uses Git should ignore its VCS metadata and build
outputs.  For example:

```text
.*
zig-out/
zig-cache/
```

`.*` ignores every dotfile (including `.git`), which keeps the import fast; the
other entries ignore build output directories.

`.want` is always ignored, and files starting with .want cannot be imported.
