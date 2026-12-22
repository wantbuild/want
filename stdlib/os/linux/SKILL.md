---
name: want-linux
description: Run isolated Linux commands in a machine-mode VM with explicit filesystems, captured outputs, logs, and network capabilities.
---

# Run a Linux command

[Want CLI](./../../../SKILL.md) · [Distribution roots](./dist/SKILL.md) · [Host programs](./../../host/SKILL.md)

## Capture a shell command's output

Save as `report.txt.want`:

```spore
build = (#import "want:build")
linux = (#import "want:os/linux")
debian = (#import "want:os/linux/dist/debian")

.input = []
.do = \(ctx: build.Ctx) build.FS {
	root = (debian.rootfs ctx.jobs)
	res = (linux.amd64 ctx.jobs (build.budget ctx.jobs) {
		.init = (linux.initPath "/bin/sh")
		.args = ["sh", "-c", "printf 'hello\n' > /out/report.txt"]
		.env = ["PATH=/usr/bin:/bin"]
		.wd = "/"
		.mounts = [
			(linux.mount "/" (linux.overlay (linux.snapshot root) (linux.tmpfs 16777216))),
			(linux.mount "/out" (linux.output)),
		]
		.network = []
		.stdin = (linux.stdinNull)
		.stdout = (linux.outputLog)
		.stderr = (linux.outputLog)
	})
	_ = (#check res.exit_code (B8 0))
	(build.fileAt ctx.jobs ((res 1) 1) "report.txt")
}
```

```sh
want cat report.txt
```

`amd64` runs the container through the machine-mode VM backend with an explicit
resource budget; `amd64Task` exposes the underlying `vm.AMD64Task` for callers
that need the job ID. Its result is an exit code and an optional output tree:
`((res 1) 1)` unwraps the tree when an output mount was declared. Always check
the status before accepting output. Container stdio is carried to the guest as
named VM character devices; the guest init wires them to the process fds. See
the [machine-mode VM backend](./../../vm/SKILL.md).

## Mount sources and scratch space

Add entries like these to the command's `.mounts` list, with `src` your input
tree:

```spore
(linux.mount "/src" (linux.snapshot src))
(linux.mount "/work" (linux.drive 1073741824))
(linux.mount "/tmp" (linux.tmpfs 10000000))
(linux.mount "/proc" (linux.procfs))
(linux.mount "/dev/null" (linux.devNull))
```

Use `linux.overlay (linux.snapshot src) (linux.drive size)` for a writable
copy; source snapshots remain unchanged. Only `linux.output` mounts become
retained artifacts. Use `tmpfs` for small in-memory scratch, `drive` for larger
scratch, and `cache` only for data the command can safely reuse. Other explicit
mount sources include `emptyDir`, `sysfs`, `cgroup2fs`, `devnodes`, and `devpts`.

`initPath` runs a binary inside the rootfs (needed for self-reexecing tools).
`initMemfd` runs an executable supplied as a flat single-file `build.FS`;
dynamic executables still need their libraries in the rootfs.

## Choose logs, terminal I/O, and networking

Use `stdinNull` and `outputLog` for hermetic tasks. In a host program use
`linux.stdin ctx`, `linux.stdout ctx`, and `linux.stderr ctx`, and bind a host
directory with `mountPort` only when explicitly needed.

Build commands get no internet by default. `linux.loopback` and `linux.private`
need no capability; `linux.internet cap` requires one from a checked download
or host context. `linux.netLogged` logs packets without forwarding them. See
[host networking](./../../host/SKILL.md#grant-network-access) rather than embedding
host assumptions in a build target.
