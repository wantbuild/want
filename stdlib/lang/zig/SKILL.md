---
name: want-zig
description: Build and test Zig projects with Want's pinned toolchain and dependency cache.
---

# Build and test Zig

[Want CLI](./../../../SKILL.md) · [Target basics](./../../build/SKILL.md)

## Run a project's build steps

For a project with `build.zig` at the module root, save as `dist.want`:

```spore
build = (#import "want:build")
paths = (#import "want:build/paths")
zig = (#import "want:lang/zig")

.input = [(paths.unit "build.zig"), (paths.prefix "src/")]
.do = \(ctx: build.Ctx) build.FS {
	zctx = (zig.new ctx.jobs (build.budget ctx.jobs) zig.x86_64_linux zig.LATEST)
	res = (zig.buildArgs zctx ctx.input ["test", "install"])
	_ = (zig.checkExit (res 0))
	((res 1) 1)
}
```

```sh
want build 'dist/*'
want ls dist
want export /tmp/zig-dist:dist
```

Declare every source/manifest the build reads. `buildArgs` passes arguments
after `zig build` and captures the install prefix `/out`; check the exit code
before returning the tree. Use the step names your project defines.
`zig.build` is specifically a `binaries` step shorthand, not a generic
replacement for `buildArgs`. Re-root subdirectory projects with
`build.pickRoot` before passing them to the toolchain.

## Fetch dependencies once, then build offline

Include `build.zig.zon` and manifests of local path dependencies in `.input`.
After creating `zctx`, with `src` the project tree and `pkgHash` a reviewed
`B256` filesystem fingerprint:

```spore
pkgs = (zig.pkg zctx src pkgHash)
ready = (zig.withPkgfs zctx pkgs)
res = (zig.buildArgs ready src ["test", "install"])
_ = (zig.checkExit (res 0))
((res 1) 1)
```

`pkg` fetches and checks the dependency tree; a mismatch reports the actual
checksum for review. Builds have no network. `zig.LATEST` selects the version
pinned in this Want distribution; use an exported version from
[versions.sp](./versions.sp) to select an explicit toolchain.

For custom invocations use `zig.cmd ctx src ["/zig/zig", ...]`, `zig.withEnv`
for environment entries, and `zig.dist` for the toolchain filesystem.
Interactive `zig.run`/`zig.watch` require a host context; see
[host programs](./../../host/SKILL.md) and [zig-watch.sp](./../../../tool/zig-watch.sp).
