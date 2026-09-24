# Module Files

Want operates on units called Modules.  A Module is a filesystem tree with a
file named `WANT` at its root.

The `WANT` file provides module level configuration and doubles as a sanity
check that a directory is supposed to be built by Want.  It is a Spore body
that evaluates to a module config:

```spore
.vcs = "git"
```

## `.vcs`
`.vcs` names the version-control system the module is tracked with.  It is
currently informational.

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
