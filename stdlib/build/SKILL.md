---
name: want-build
description: Write Want targets, assemble filesystem outputs, fetch pinned inputs, and configure publishing.
---

# Build recipes

[Want CLI](./../../SKILL.md) · [Path selection](./paths/SKILL.md)

## Create a single-file target

After `want init`, save this as `hello.txt.want` at the module root:

```spore
build = (#import "want:build")

.input = []
.do = \(ctx: build.Ctx) build.FS {
	(build.file ctx.jobs "Hello, World!\n" 0o100644)
}
```

```sh
want cat hello.txt
```

A `.want` file exports `.input` and `.do`; its filename minus `.want` is its
output path. A flat single-file filesystem lands exactly there; a tree lands
beneath it. Do not declare `.output` on a unit target, or create its output in
the source snapshot. Ignore any materialized copies with `.wantignore`.

## Read an input and assemble a directory

Save as `bundle.want` at the module root, with a source file `README.md`:

```spore
build = (#import "want:build")
paths = (#import "want:build/paths")

.input = [(paths.unit "README.md")]
.do = \(ctx: build.Ctx) build.FS {
	readme = (build.fileAt ctx.jobs ctx.input "README.md")
	(build.fsAssemble ctx.jobs [(build.ent "docs/README.md" readme)])
}
```

`want cat bundle/docs/README.md` reads the result. `ctx.input` contains only
declared inputs, with module-root-relative paths. `build.pick` selects a file
or subtree and re-roots it; `pickRoot` is the same operation with a descriptive
name for directories. Use `build.place jc tree "prefix"` to mount a whole
subtree (`fsAssemble` entries are single files).

Within a `.do` body, inspect/filter/overlay trees like this:

```spore
src = (build.filterPaths ctx.jobs ctx.input (paths.prefix "src/"))
empty = (build.emptyDir ctx.jobs)
(build.merge ctx.jobs [empty, src])
```

`filterPaths` preserves paths; `merge` overlays trees with later entries
winning. `build.ls jc tree ""` lists root children. To pass a derived tree to
another build procedure, use `build.withInput ctx tree`.

## Produce several named files

Save as `generated.wants` at the module root:

```spore
build = (#import "want:build")
paths = (#import "want:build/paths")

.targets = [{
	.input = []
	.output = [(paths.prefix "generated/")]
	.do = \(ctx: build.Ctx) build.FS {
		(build.fsAssemble ctx.jobs [
			(build.ent "generated/a.txt" (build.file ctx.jobs "A\n" 0o100644)),
			(build.ent "generated/b.txt" (build.file ctx.jobs "B\n" 0o100644)),
		])
	}
}]
```

```sh
want build 'generated/*'
```

Each `.wants` target declares `.input`, `.output`, and `.do`. Its result and
output sets are relative to the planning file's parent directory. Undeclared
outputs fail; overlapping target outputs invalidate the plan. Multi-target
files do not support sinks. To materialize this example, ignore `generated/`
then run `want generate 'generated/*'`.

## Fetch a pinned archive or file

Inside `.do`, with `ctx: build.Ctx` and the `build` import:

```spore
tree = (build.downloadTree ctx.jobs {
	.urls = ["https://github.com/madler/zlib/releases/download/v1.3.1/zlib-1.3.1.tar.gz"]
	.hash = @9a93b2b7dfdac77ceba5a558a580e74667dd6fede4585b91eefb60f03b72df23
	.algo = build.HashAlgo.SHA256
	.format = build.ArchiveFormat.TAR
	.compression = build.CompressionFormat.GZIP
})
(build.fileAt ctx.jobs tree "zlib-1.3.1/README")
```

For a flat file use `build.downloadFile` with a `DownloadFileTask`: the same
fields except `.format`. Downloads verify the fetched bytes against the pin.
Archive formats are `TAR`, `ZIP`, `DEB`, `APK`; compression is `NONE`, `GZIP`,
`XZ`, or `ZSTD`. Hash algorithms are `SHA1`, `SHA256`, and `BLAKE3` (SHA1 uses
20 digest bytes followed by 12 zero bytes).

For dependency managers, prefer their language skill's checked fetch helper.
`build.downloadChecked` runs a custom fetch with a network capability and
verifies the returned filesystem's dirhash/BLAKE3 fingerprint. Review changes
before updating pins; do not blindly accept an unexpected checksum.
See also [Git](./../git/SKILL.md) and [OCI images](./../os/linux/podman/SKILL.md).

## Bound resource use and spawn a child job

A tool's budget is a `build.Cost`: bytes of memory, CPU microseconds per second
(`1000000` = one core), and timeout seconds (`0` = no timeout ceiling).
Use `(build.budget ctx.jobs)` to inherit the current ceiling. For a module-wide
limit, add this export to `WANT`:

```spore
.budget = {.memory = 2147483648 .cpu = 2000000 .timeout = 600}
```

Zero memory/CPU is a zero ceiling, not "unset". Prefer higher-level helpers;
when a recipe needs a raw job, explicitly box its input and unbox its result:

```spore
id = (build.spawn ctx.jobs (build.budget ctx.jobs)
	(build.SmallString "want.file")
	(#anyValue (build.FileTask {.data = "hello\n" .mode = 0o100644})))
(#unwrap build.FS (build.await ctx.jobs id))
```

`spawn` returns immediately, so spawn independent work before awaiting it.
`await` faults on failure; `awaitAny` and `inspect` support orchestration.
`build.collectJobLogs jc id (build.SmallString "stderr")` reads a child's logs,
including cached results.

## Publish a unit target

A unit file may additionally export `.sink`, a procedure taking
`build.SinkCtx` and returning `Unit`. It receives the `.do` result as
`ctx.input`, plus `jobs`, `internet`, `env`, and `metadata`. The build context
has `jobs`, filtered `input`, `secrets`, and `metadata`; it has no host cwd or
stdio. Ordinary builds are hermetic; use checked downloads for network inputs
and sinks for publishing side effects.

Grant only the publishing file the parameters it needs, in `WANT`:

```spore
paths = (#import "want:build/paths")

.allow = [{(paths.unit "image.want"), ["registry"]}]
```

Keep the existing `.deps` export. Parameter names must be unique across secret
and HTTP-client flags. The sink reads its typed ports from `ctx.env`; missing
grants fail a publish before targets run. See the complete
[OCI sink recipe](./../os/linux/podman/SKILL.md#publish-an-oci-image).

```sh
want build image --publish --secrets registry:/secure/registry.sp
```

Sinks run only after the build is green and only for directly queried targets;
they are never cached. A `build-git` context also provides Git revision
metadata; see [git](./../git/SKILL.md).
