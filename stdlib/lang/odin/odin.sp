b      = (#import "build")
zig    = (#import "lang/zig")
linux  = (#import "os/linux")
debian = (#import "os/linux/dist/debian")

/// downloadBudget is the ceiling a fetch or a rootfs unpack runs under: it is
/// I/O-bound, so one core and 2 GiB are enough, including the VM's host
/// overhead. The enclosing target's timeout still bounds the step.
downloadBudget = (b.Cost {
	.memory  = 2147483648
	.cpu     = 1000000
	.timeout = 0
})

/// Ctx defines an Odin environment: the job port commands spawn through, the
/// resource ceiling they run under, the platform and version of the toolchain
/// to use, and a command-wide environment. Callers set it up once with new and
/// hand it to every odin command; setEnv and setMounts return a copy with
/// those slots rebound.
.Ctx = (#Struct {
	.jc       = b.JobCtx
	.budget   = b.Cost
	.platform = Platform
	.version  = Version
	.env      = (#List String)
	.mounts   = (#List linux.Mount)
})

/// new creates a new Ctx. `platform` and `version` select the toolchain to
/// fetch (see dist); `jc` and `budget` are the job resources commands run
/// under. `env` starts empty; fill it with setEnv.
.new = \(jc: b.JobCtx, budget: b.Cost, platform: Platform, version: Version) Ctx {
	(Ctx {
		.jc       = jc
		.budget   = budget
		.platform = platform
		.version  = version
		.env      = []
		.mounts   = []
	})
}

/// setEnv returns the context with its command-wide environment rebound to
/// `env`. cmd prepends the entries to its fixed environment, and the first
/// entry for a variable wins, so an entry here overrides the fixed value.
.setEnv = \(ctx: Ctx, env: (#List String)) Ctx {
	(#modify ctx {.env = env})
}

/// setMounts returns the context with extra mounts appended to every command
/// container.
.setMounts = \(ctx: Ctx, mounts: (#List linux.Mount)) Ctx {
	(#modify ctx {.mounts = mounts})
}

/// clangScript is the clang wrapper mounted at /tools/clang. Odin invokes a C
/// compiler to link the object files it produces; the pinned Zig distribution
/// provides `zig cc`, a self-contained clang-compatible driver with bundled
/// libc headers, so no extra C toolchain package has to be pinned.
clangScript = (String "#!/bin/sh\nexec /zig/zig cc \"$@\"\n")

/// linkerTool assembles the clang wrapper tree mounted at /tools.
linkerTool = \(jc: b.JobCtx) b.FS {
	(b.fsAssemble jc [(b.ent "clang" (b.file jc clangScript 0o100755))])
}

/// spawn is the shared container builder behind cmd, build, test, and sh: a
/// Debian userland at /, the pinned Odin distribution at /odin, the pinned
/// Zig toolchain at /zig (used by the clang wrapper for linking), cwd at /src,
/// scratch at /tmp, and a writable output capture at /out. The source at /src
/// is an overlay: the cached snapshot is the read-only lower layer and a 1 GB
/// drive is the writable upper, so generated files are discarded without
/// touching the snapshot. The container has no network beyond loopback.
/// ctx.env is prepended to the fixed environment and the first entry for a
/// variable wins, so callers can override the fixed values. stdout/stderr
/// stream to the job log.
spawn = \(ctx: Ctx, cwd: b.FS, init_path: String, args: (#List String)) linux.CSpawnResult {
	deb    = (debian.rootfsWith ctx.jc downloadBudget)
	tool   = (dist ctx)
	zctx   = (zig.new ctx.jc downloadBudget zig.x86_64_linux zig.LATEST)
	ztool  = (zig.dist zctx)
	linker = (linkerTool ctx.jc)

	(linux.amd64 ctx.jc ctx.budget {
		.init    = (linux.initPath init_path)
		.args    = args
		.env     = (#concat ctx.env ((#List String) [
			"PATH=/odin:/tools:/zig:/usr/bin:/bin",
			"ODIN_ROOT=/odin",
			"HOME=/tmp",
			"TMPDIR=/tmp",
			"XDG_CACHE_HOME=/tmp/cache",
		]))
		.wd      = "/src"
		.mounts  = (#concat [
			// The root is writable: the snapshot is the read-only lower and a
			// small tmpfs upper takes the container's rootfs writes.
			(linux.mount "/" (linux.overlay (linux.snapshot deb) (linux.tmpfs 10000000))),
			(linux.mount "/odin" (linux.snapshot tool)),
			(linux.mount "/zig" (linux.snapshot ztool)),
			(linux.mount "/tools" (linux.snapshot linker)),
			// The source is writable via a drive upper, so build scratch is
			// discarded instead of modifying the snapshot.
			(linux.mount "/src" (linux.overlay (linux.snapshot cwd) (linux.drive 1073741824))),
			(linux.mount "/out" (linux.output)),
			(linux.mount "/tmp" (linux.drive 8589934592)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/sys" (linux.sysfs)),
			(linux.mount "/sys/fs/cgroup" (linux.cgroup2fs)),
			(linux.mount "/dev" (linux.devnodes)),
			(linux.mount "/dev/pts" (linux.devpts)),
			(linux.mount "/dev/shm" (linux.tmpfs 268435456)),
			(linux.mount "/run" (linux.emptyDir)),
		] ctx.mounts)
		.network = [
			(linux.net "lo" (linux.loopback)),
		]
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})
}

/// cmd runs the pinned Odin compiler over the source tree `cwd` and returns
/// the CSpawnResult: the container's exit code plus the output tree captured
/// from /out. `cwd` is mounted at /src and is the command's working directory;
/// `args` is the full argv starting with "/odin/odin", for example
/// ["/odin/odin", "build", ".", "-out:/out/app"].
.cmd = \(ctx: Ctx, cwd: b.FS, args: (#List String)) linux.CSpawnResult {
	(spawn ctx cwd "/odin/odin" args)
}

/// sh runs the shell `script` over the source tree `cwd` through spawn (the
/// Debian shell as init). build and test use it to redirect Odin's output.
.sh = \(ctx: Ctx, cwd: b.FS, script: String) linux.CSpawnResult {
	(spawn ctx cwd "/bin/sh" ((#List String) ["sh", "-c", script]))
}

/// build compiles the Odin package at `pkg` (usually "." for the source root)
/// into an executable at /out/app and returns the captured output tree, so the
/// executable is at "app". A failed build yields whatever Odin wrote before
/// failing, which the caller observes as a missing or partial tree; use
/// checkExit when a failure must fault the build.
.build = \(ctx: Ctx, src: b.FS, pkg: String) b.FS {
	res = (cmd ctx src ((#List String) ["/odin/odin", "build", pkg, "-out:/out/app"]))

	((res 1) 1)
}

/// test builds and runs the package's @(test) procedures with `odin test` in
/// a single container. It returns the CSpawnResult: the exit code plus an
/// output tree containing the captured stdout and stderr (as /stdout and
/// /stderr), enumerable with b.ls. A non-zero exit code means the tests (or
/// the build) failed; check it with checkExit.
.test = \(ctx: Ctx, src: b.FS, pkg: String) linux.CSpawnResult {
	(sh ctx src (#flatten (#list [
		"/odin/odin test '",
		pkg,
		"' > /out/stdout 2> /out/stderr; exit $?",
	])))
}

/// odinFailed faults with `av`. It is only reached through an APPLY on a
/// taken #match arm, so an unselected arm cannot panic.
odinFailed = \(av: AnyValue) Unit {
	(#panic av)
}

/// checkExit faults unless `code` is zero. It turns a non-zero Odin exit (for
/// example a failing test) into a failed task instead of a silently accepted
/// output tree.
.checkExit = \(code: B8) Unit {
	(#match code {
		0 => {},
		_ => (#apply odinFailed (#anyValue (String "odin: command exited with a non-zero status"))),
	})
}
