---
name: want-databases
description: Use pinned PostgreSQL and Redis images in Want builds and integration tests.
---

# Use database images

[Want CLI](./../../SKILL.md) · [Service-stack recipes](./../os/linux/podman/SKILL.md)

## Fetch a pinned server image

In a planning file:

```spore
postgres = (#import "want:db/postgres")
redis = (#import "want:db/redis")
```

Inside `.do`, pass one of these OCI layouts as a Podman service's `.image`:

```spore
(postgres.image ctx.jobs)
(redis.image ctx.jobs)
```

PostgreSQL uses the pinned amd64 PostgreSQL 16 image from GHCR; Redis uses the
pinned amd64 `library/redis:7.4-alpine` image. Versions/digests are supplied by
the packages, not mutable tags resolved during the build. Fetching an image
does not start a database.

For PostgreSQL, set an isolated test password in the service's `.env` and use
`pg_isready` as its health check. For Redis, use `redis-cli ping`. See the
[complete stack](./../os/linux/podman/compose_test.want) and
[Podman service recipe](./../os/linux/podman/SKILL.md#wait-for-a-service-to-become-healthy).
Do not put production credentials in build inputs.

## Extract a program or inspect the filesystem

Both packages expose `rootfs jc` and `fileAt jc path`. For example, in a
`.do` returning `build.FS`:

```spore
(postgres.fileAt ctx.jobs "usr/lib/postgresql/16/bin/pg_isready")
```

This returns a flat single-file filesystem. A dynamically linked executable
may require the rest of the image to run; use the OCI layout with Podman when
you want the image's normal entrypoint, users, volumes, and runtime libraries.
