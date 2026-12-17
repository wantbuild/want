---
name: want-rust
description: Vendor locked Cargo dependencies and build or test Rust projects hermetically with Want.
---

# Build and test Rust

[Want CLI](./../../../SKILL.md) · [Target basics](./../../build/SKILL.md)

## Vendor dependencies, test, and build

Import these packages in your planning file:

```spore
build = (#import "want:build")
rust = (#import "want:lang/rust")
```

Declare `Cargo.toml`, `Cargo.lock`, sources, tests, and assets as inputs.
Inside `.do`, let `src` be the crate-root filesystem and `pkgHash` its reviewed
`B256` vendor-tree fingerprint:

```spore
rctx = (rust.new ctx.jobs (build.budget ctx.jobs) rust.x86_64_linux rust.LATEST)
vendor = (rust.pkg rctx src pkgHash)
ready = (rust.withVendor rctx vendor)
res = (rust.test ready src)
_ = (rust.checkExit (res 0))
exe = (rust.build ready src "my-app")
(build.fileAt ctx.jobs exe "app")
```

Replace `my-app` with the Cargo binary target's name. If saved as `app.want`:

```sh
want build app
want export /tmp/my-app:app
```

`pkg` runs `cargo vendor --locked` as a checked download; mismatches report the
actual fingerprint for review. Builds and tests then run offline. `build`
returns the release binary at `app`; `test` returns a command result whose
exit code must be checked. Re-root subdirectory crates with `build.pickRoot`.
See the [complete example](./../../../example/hello-rust/build.want).

## Run a custom Cargo command

With the configured `ready` context:

```spore
res = (rust.cmd ready src ["/cargo/bin/cargo", "check", "--locked", "--offline"])
_ = (rust.checkExit (res 0))
((res 1) 1)
```

Use `rust.withEnv` for environment entries. `rust.LATEST` is pinned by this
Want distribution; pass an exported [version](./versions.sp) for a specific
release. `rustcDist`, `cargoDist`, and `stdDist` expose the component trees.
The default build targets static musl in an Alpine environment; do not assume
it supplies an arbitrary native C toolchain for build scripts.
