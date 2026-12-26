---
name: want-podman
description: Pull, unpack, build, and publish OCI images; run single containers or service stacks as Want targets.
---

# Work with OCI images and containers

[Want CLI](./../../../../SKILL.md) · [VM requirements](./../../../vm/SKILL.md) · [Database images](./../../../db/SKILL.md)

Podman runs inside a pinned Alpine VM, not against a host Docker daemon.
Images are OCI layouts, not rootfs trees; `podman.rootfs` unpacks a layout with
the pinned umoci binary.

## Pull a pinned image and extract a file

Save as `os-release.want`:

```spore
build  = (#import "want:build")
podman = (#import "want:os/linux/podman")

.input = []
.do = \(ctx: build.Ctx) build.FS {
	image = (podman.pull ctx.jobs {
		.url = "https://ghcr.io/v2/"
		.repo = "rblaine95/debian"
		.algo = "sha256"
		.hash = @5ae3c39ebd15e229dcedd5cee596b2497182493d41ff162e824ba13fc1b2b867
	})
	root = (podman.rootfs ctx.jobs image)
	(build.fileAt ctx.jobs root "etc/os-release")
}
```

```sh
want cat os-release
```

`pull` (also `build.downloadOciImage`) returns an **OCI layout**, not a rootfs.
`rootfs` unpacks it. Pin an architecture-specific manifest digest; pulling a
multi-architecture index does not select an architecture for you. Registry
URLs include `/v2/`. Use `build.fileAt` on the unpacked tree, not the layout.

## Publish an OCI image

In `image.want`, have `.do` return an OCI layout (from `podman.pull` or
`podman.buildImage`). Keep the `want:build` import from the first recipe, then
add the `ns` import and this sink:

```spore
ns = (#import "core:ns")

.sink = \(ctx: build.SinkCtx) Unit {
	credentials = (#unwrap (#Port Unit Unit) ((ns.get ctx.env "registry") 1))
	_ = (build.pushOciImage ctx.jobs {
		.url = "https://registry.example.com/v2/"
		.repo = "team/app"
		.tags = ["v1"]
		.image = ctx.input
		.secrets = credentials
	})
	{}
}
```

Replace the registry/repository/tag. In `WANT`, grant `registry` to
`image.want` via [`.allow`](./../../../build/SKILL.md#publish-a-unit-target).
Keep the credential map outside the module, e.g. `/secure/registry.sp`:

```spore
.OCI_USERNAME = "your-user"
.OCI_PASSWORD = "your-token"
```

```sh
want build image --publish --secrets registry:/secure/registry.sp
```

Pushes skip blobs, manifests, and tags already present. The result contains
`digest` and `tags` if your sink needs them. Ordinary builds do not publish.

## Run a container and retain its files

Import `want:build` as `build` and `want:os/linux/podman` as `podman`. Inside `.do`, with
`image` a layout from `podman.pull`:

```spore
res = (podman.run ctx.jobs {
	.image = image
	.args = ["/bin/sh", "-c", "echo hello > /out/result.txt"]
	.env = []
	.wd = "/"
	.mounts = []
	.output = "/out"
})
_ = (podman.checkExit res.exit_code 0)
res.output
```

The image must supply `/bin/sh`. Add `{.src = tree .dst = "/in"}` to `.mounts`
for a read-only input. `runWith jc budget args` sets an explicit budget.
Inspect `res.console` for diagnostics; see the [complete run example](./run_test.want).

## Build an image without pulling during the build

With `src` a filesystem containing a Dockerfile and `base` a pinned OCI layout:

```spore
(podman.buildImage ctx.jobs {
	.context = src
	.dockerfile = "Dockerfile"
	.base = base
})
```

The Dockerfile must name the supplied base as `FROM localhost/base:latest`.
The returned OCI layout can feed `run`, `compose`, or an
[image-publishing sink](#publish-an-oci-image).

## Wait for a service to become healthy

Import `want:db/redis` as `redis`. Inside `.do`:

```spore
res = (podman.compose ctx.jobs {.services = [{
	.name = "redis"
	.image = (redis.image ctx.jobs)
	.entrypoint = ""
	.args = []
	.env = []
	.wd = ""
	.mounts = []
	.depends_on = []
	.healthcheck = {.args = ["redis-cli", "ping"] .interval_ms = 200 .timeout_s = 30}
	.lifecycle = (podman.daemon)
}]})
_ = (podman.checkExit res.exit_code 0)
res.logs
```

Add a test-runner service with `.lifecycle = (podman.oneshot)` and
`.depends_on = [(podman.afterHealthy "redis")]`. Services share an isolated
network and resolve one another by name. `afterStarted` and `afterCompleted`
cover other dependencies. Use `bind` for inputs, `volume` for ephemeral shared
data, and `outputMount` for named retained outputs. Compose returns per-service
status, output trees, and logs; it tears services down after the run.
`composeWith` accepts an explicit budget. See the
[PostgreSQL + Redis example](./compose_test.want).
