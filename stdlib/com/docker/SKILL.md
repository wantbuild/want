---
name: want-oci
description: Pull pinned OCI images, unpack root filesystems, and publish image layouts with Want.
---

# Work with OCI images

[Want CLI](./../../../SKILL.md) · [Linux commands](./../../os/linux/SKILL.md) · [Podman](./../../os/linux/podman/SKILL.md)

## Pull a pinned image and extract a file

Save as `os-release.want`:

```spore
build = (#import "want:build")
docker = (#import "want:com/docker")

.input = []
.do = \(ctx: build.Ctx) build.FS {
	image = (docker.pull ctx.jobs {
		.url = "https://ghcr.io/v2/"
		.repo = "rblaine95/debian"
		.algo = "sha256"
		.hash = @5ae3c39ebd15e229dcedd5cee596b2497182493d41ff162e824ba13fc1b2b867
	})
	root = (docker.rootfs ctx.jobs image)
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

In `image.want`, have `.do` return an OCI layout (from `docker.pull` or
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
`image.want` via [`.allow`](./../../build/SKILL.md#publish-a-unit-target).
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
