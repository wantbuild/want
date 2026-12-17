---
name: want-crosvm
description: Obtain a pinned crosvm executable as an artifact of a Want build.
---

# Obtain the crosvm tool

[Want CLI](./../../../SKILL.md) · [VM recipes](./../SKILL.md)

## Build and export the pinned executable

Save as `crosvm.want`:

```spore
build = (#import "want:build")
crosvm = (#import "want:vm/crosvm")

.input = []
.do = \(ctx: build.Ctx) build.FS {
	tools = (crosvm.dist ctx.jobs)
	(build.fileAt ctx.jobs tools "crosvm")
}
```

```sh
want build crosvm
want export /tmp/crosvm:crosvm
```

`dist` handles the pinned source, minijail dependency, Alpine development
root, checked crate vendoring, and offline compilation. This is a substantial
Rust build; give it adequate resources and reuse Want's cache.

For a customized pipeline, `source jc` fetches crosvm's tree, `root jc` supplies
the build environment, `vendorPkgs` audits dependencies, and `package` performs
the offline compile. Prefer `dist` unless you need to supply those stages
explicitly. Version pins are in [versions.sp](./versions.sp).

Want's current `vm.amd64` executor uses QEMU; producing this artifact does not
select crosvm as the executor or configure host virtualization.
