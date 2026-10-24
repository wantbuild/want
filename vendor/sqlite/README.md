# Vendored zig-sqlite + session bindings

Upstream: https://github.com/vrischmann/zig-sqlite
Pinned commit: `961c14efb2c9cc4bc6c065926ac3bdb74520c995` (MIT, see `LICENSE`)
SQLite: 3.49.2 (`sqlite-amalgamation-3490200.zip`, pinned by hash in
`build.zig.zon`; fetched from sqlite.org, not committed)

This is a vendored copy because the Zig 0.17 build API and translate-c migration
are required and upstream has no 0.17 branch, and because we add Zig bindings
for SQLite's session extension.

## Divergence from upstream

`build.zig` is a wholesale rewrite:

- Uses `@typeInfo(T).@"struct".field_names/field_types/field_attrs` instead of
  the removed `std.meta.fields`.
- Uses `b.createModule` for the private helper modules (0.17 forbids duplicate
  `b.addModule` names).
- Replaces `@cImport` (removed in 0.17) with a translate-c module built from
  `c/zig-sqlite.h`.
- Fetches the SQLite amalgamation directly from sqlite.org; no C sources are
  committed.
- Drops upstream's loadable-extension path and its header preprocessor step.

Source patches (kept minimal so future upstream merges are easy):

- `sqlite.zig` / `vtab.zig`: `std.meta.fields` → `@typeInfo` field arrays;
  `Fn.params` → `Fn.param_types`; `Fn.is_var_args` → `Fn.attrs.varargs`;
  `Pointer.is_volatile/is_allowzero` → `Pointer.attrs.@"volatile"/@"allowzero"`;
  `allocator.dupeZ` → `allocator.dupeSentinel`; the removed `**` array
  repetition operator replaced with `++` / `@splat`.

## Session extension

SQLite's session implementation is compiled in with both
`SQLITE_ENABLE_SESSION` and `SQLITE_ENABLE_PREUPDATE_HOOK` (the second is
required; the amalgamation guards the implementation on both). `c/zig-sqlite.h`
defines the same two macros before including `sqlite3.h`, so the whole session /
changeset / changegroup / rebaser API is present in the `c` translate-c module.

`session.zig` wraps the core (`Session.init`, `deinit`, `attach`, `changeset`,
`patchset`, `apply`). Anything not wrapped is reachable directly, e.g.
`sqlite.c.sqlite3changeset_concat(...)` or `sqlite.c.sqlite3rebaser_create(...)`;
add a wrapper in `session.zig` when a Zig-native shape is wanted.
