---
name: want-go
description: Build and test Go modules with Want, including checked module downloads and cross-compilation.
---

# Build and test Go

[Want CLI](./../../../SKILL.md) · [Target basics](./../../build/SKILL.md)

## Test before producing a binary

For a dependency-free Go module at the workspace root, save as `app.want`:

```spore
build = (#import "want:build")
paths = (#import "want:build/paths")
go = (#import "want:lang/go")

.input = [(paths.unit "go.mod"), (paths.suffix ".go")]
.do = \(ctx: build.Ctx) build.FS {
	gctx = (go.new ctx.jobs (build.budget ctx.jobs) go.linux_amd64 go.LATEST)
	res = (go.test gctx ctx.input)
	_ = (go.checkExit res.exit_code)
	exe = (go.build gctx ctx.input ".")
	(build.fileAt ctx.jobs exe "app")
}
```

```sh
want build app
want export /tmp/my-app:app
```

Add embedded assets, `go.sum`, local replacements, and other required files to
`.input`. For a subdirectory module, re-root it with `build.pickRoot` first.
`go.test` returns `exit_code` and `console`; check the status. `go.build` fails
on compiler errors and returns a tree containing `app`. `go.compile` also
supports library packages and names its artifact `out`. Commands run in a
network-less machine-mode VM; see [VM requirements](./../../vm/SKILL.md).

## Fetch and pin external modules

With `src` the Go module tree, `gctx` as above, and `pkgHash` a reviewed `B256`
fingerprint of its module cache:

```spore
mods = (go.modDownload gctx src pkgHash)
ready = (go.withModcache gctx mods)
(go.build ready src "./cmd/server")
```

`go.pkg` is an alias for `modDownload`. The checked download reports the actual
checksum on a mismatch; review dependency changes before updating the pin.
Include any directories referenced by `replace` or `go.work`. See the
[complete example](./../../../example/hello-go/build.want).

## Cross-compile an executable

After tests have passed on the native platform:

```spore
cross = (go.withTarget gctx {.os = go.GOOS_Linux .arch = go.GOARCH_Arm64})
(go.build cross src "./cmd/server")
```

Cross-built tests cannot run on the native platform. CGO is disabled.
Use `go.withEnv` for command environment entries, `go.dist` for the toolchain
filesystem, and an exported [version](./dist.sp) instead of `go.LATEST` when
you need a specific pin.
