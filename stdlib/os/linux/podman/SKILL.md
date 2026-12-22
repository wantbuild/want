---
name: want-podman
description: Build OCI images and run single containers or service stacks as Want targets.
---

# Run containers and integration tests

[Want CLI](./../../../../SKILL.md) · [OCI images](./../../../com/docker/SKILL.md) · [Database images](./../../../db/SKILL.md)

Podman runs inside a pinned Alpine VM, not against a host Docker daemon.
See [VM requirements](./../../../vm/SKILL.md). Images are OCI layouts, not rootfs trees.

## Run a container and retain its files

Import `want:build` as `build` and `want:os/linux/podman` as `podman`. Inside `.do`, with
`image` a layout from `docker.pull`:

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
[image-publishing sink](./../../../com/docker/SKILL.md#publish-an-oci-image).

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
