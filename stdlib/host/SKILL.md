---
name: want-host
description: Run Spore tools with Want's host context, terminal I/O, working-directory ports, and explicit network grants.
---

# Run a host tool

[Want CLI](./../../SKILL.md) · [Linux command recipes](./../os/linux/SKILL.md)

## Invoke a pinned tool with terminal I/O

Save as `tools/zig-version.sp` in an initialized module:

```spore
host = (#import "want:host")
zig = (#import "want:lang/zig")

\(ctx: host.Ctx) AnyValue {
	(zig.run ctx ["version"])
}
```

```sh
want host-run tools/zig-version.sp
```

A bare top-level expression is `main`. `host-run` supplies a `host.Ctx`
namespace, unlike `want sp run`'s empty context or a hermetic target's
`build.Ctx`. The package is `want:host`, not `want:sys`.

## Attach host streams or the working directory

In a custom Linux command, use `build.jobctx ctx` for the job port and
`linux.stdin ctx`, `linux.stdout ctx`, and `linux.stderr ctx` for terminal I/O.
A host directory mount is an explicit capability:

```spore
(linux.mountPort "/workspace" (host.ctxPort ctx "cwd"))
```

This is a `.mounts` entry, with `host` and `linux` imported. Treat `cwd` as a
read-write host directory: commands can modify the real project. Prefer
snapshot inputs for repeatable builds. See the complete
[bash example](./../../tool/bash.sp) and [Zig watch tool](./../../tool/zig-watch.sp).

## Grant network access

```sh
want host-run --net eth0:internet tools/network.sp
```

In that program's command specification, retrieve the granted backend:

```spore
.network = [(linux.net "eth0" (host.net ctx "net/eth0"))]
```

Import `want:os/linux` and `want:host`. Backends are `internet`, `private`,
`stdout` (packet summaries, no forwarding), and `loopback` (the name may be
omitted). Grant only what the tool needs. A grant is not automatically attached
to a command: the program must pass it to its network configuration.
