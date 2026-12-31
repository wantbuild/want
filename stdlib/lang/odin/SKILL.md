---
name: want-odin
description: Build and test Odin projects with Want's pinned toolchain.
---

# Build and test Odin

[Want CLI](./../../../SKILL.md) · [Target basics](./../../build/SKILL.md)

## Test before producing a binary

Import these packages in your planning file:

```spore
build = (#import "want:build")
paths = (#import "want:build/paths")
odin  = (#import "want:lang/odin")
```

Declare the Odin sources, tests, and assets in `.input`. Inside `.do`, let
`src` be the package-root filesystem:

```spore
.input = [(paths.suffix ".odin")]
.do = \(ctx: build.Ctx) build.FS {
	octx = (odin.new ctx.jobs (build.budget ctx.jobs) odin.x86_64_linux odin.LATEST)
	res = (odin.test octx ctx.input ".")
	_ = (odin.checkExit (res 0))
	exe = (odin.build octx ctx.input ".")
	(build.fileAt ctx.jobs exe "app")
}
```

```sh
want build app
want export /tmp/my-app:app
```

`odin.test` runs the package's `@(test)` procedures and captures stdout and
stderr in the result tree; check its exit code. `odin.build` compiles the
package at the given directory into an executable and returns a tree
containing `app`. Re-root subdirectory projects with `build.pickRoot` first.

## Run a custom Odin command

With the configured context:

```spore
res = (odin.cmd octx src ["/odin/odin", "check", "."])
_ = (odin.checkExit (res 0))
((res 1) 1)
```

Use `odin.sh` for shell scripts and `odin.setEnv` for environment entries.
`odin.LATEST` is pinned by this Want distribution; pass an exported
[version](./versions.sp) to select an explicit toolchain. `odin.dist` exposes
the toolchain filesystem. Odin's compiler is statically linked; linking its
output uses the pinned Zig toolchain's `clang` driver automatically.
