b     = (#import "build")
linux = (#import "os/linux")

/// downloadBudget is the ceiling the Go plugin fetch's rootfs unpack runs
/// under: it is I/O-bound, so one core and 2 GiB are enough, including the
/// VM's host overhead. The enclosing target's timeout still bounds the step.
downloadBudget = (b.Cost {
	.memory  = 2147483648
	.cpu     = 1000000
	.timeout = 0
})

/// pluginBudget bounds a `go install` plugin build. Unlike a pure fetch, it
/// compiles a real dependency graph (grpc is large), so it gets several cores
/// and 4 GiB, covering the guest's heap plus the VM's host overhead; a single
/// core makes the protobuf smoke crawl. The enclosing target's timeout still
/// bounds it.
pluginBudget = (b.Cost {
	.memory  = 4294967296
	.cpu     = 4000000
	.timeout = 0
})

/// protobuf.sp wraps the pinned protoc compiler: a Ctx fixes the protoc
/// version and platform (see dist), and cmd/run execute it hermetically over
/// a source tree with optional plugin executables. Language support lives in
/// sibling files (go.sp for Go); a language that protoc generates natively
/// (Python, Java, C++, ...) needs only run.
///
/// Example (a .want or .wants target that generates Go):
///
///     gctx = (protobuf.newGo
///         (protobuf.new jc (build.budget jc) protobuf.linux_amd64 protobuf.LATEST)
///         (go.new jc (build.budget jc) go.linux_amd64 go.LATEST))
///     (protobuf.generateGo gctx ctx.input ["api/foo.proto"])

/// Ctx defines a protoc environment: the job port commands spawn through, the
/// resource ceiling they run under, the platform and version of the protoc
/// distribution to use, and a command-wide environment. Callers set it up
/// once with new and hand it to every protobuf command; withEnv returns a
/// copy with env rebound.
.Ctx = (#Struct {
	.jc       = b.JobCtx
	.budget   = b.Cost
	.platform = Platform
	.version  = Version
	.env      = (#List String)
})

/// new creates a new Ctx. `platform` and `version` select the protoc
/// distribution to fetch (see dist); `jc` and `budget` are the job resources
/// commands run under. `env` starts empty; fill it with withEnv.
.new = \(jc: b.JobCtx, budget: b.Cost, platform: Platform, version: Version) Ctx {
	(Ctx {
		.jc       = jc
		.budget   = budget
		.platform = platform
		.version  = version
		.env      = []
	})
}

/// withEnv returns the context with its command-wide environment rebound to
/// `env`. cmd prepends the entries to the fixed environment, and the first
/// entry for a variable wins, so an entry here overrides the fixed value.
.withEnv = \(ctx: Ctx, env: (#List String)) Ctx {
	(Ctx {
		.jc       = ctx.jc
		.budget   = ctx.budget
		.platform = ctx.platform
		.version  = ctx.version
		.env      = env
	})
}

/// Plugin is a protoc plugin: the binary name protoc invokes it under and the
/// executable as a flat single-file FS. cmd mounts each plugin at
/// /plugins/<name> and passes --plugin=<name>=/plugins/<name>, so the
/// caller's args only need the output flag (e.g. --go_out=/out).
.Plugin = (#Struct {
	.name = String
	.exe  = b.FS
})

/// plugin builds a Plugin from its name and executable file.
.plugin = \(name: String, exe: b.FS) Plugin {
	{.name = name .exe = exe}
}

/// protocPath is the protoc executable's path within the distribution tree.
protocPath = (String "bin/protoc")

/// protoc returns the pinned protoc executable as a flat single-file FS, the
/// shape linux.initMemfd wants. The distribution zip's executable bit does
/// not survive download.tree's zip expander, so protoc is exec'd from a
/// memfd rather than from a path inside the mounted distribution.
.protoc = \(ctx: Ctx) b.FS {
	(b.fileAt ctx.jc (dist ctx) protocPath)
}

/// pluginMount mounts the plugin executables at /plugins/<name> through an
/// assembled tree. A plugin's executable is a flat single-file FS (see
/// build.fileAt); a flat file cannot be mounted at a path directly, so
/// fsAssemble gives each one its name inside a fresh tree, which is mounted
/// whole.
pluginMount = \(ctx: Ctx, plugins: (#List Plugin)) linux.Mount {
	names = (#map plugins \(p: Plugin) b.AssembleEnt {
		(b.ent p.name p.exe)
	})

	(linux.mount "/plugins" (linux.snapshot (b.fsAssemble ctx.jc names)))
}

/// pluginFlags builds one --plugin=<name>=/plugins/<name> per plugin.
pluginFlags = \(plugins: (#List Plugin)) (#List String) {
	(#map plugins \(p: Plugin) String {
		(#flatten (#list ["--plugin=", p.name, "=/plugins/", p.name]))
	})
}

/// baseArgs are the fixed protoc arguments, starting with argv[0] (the memfd
/// init execs with this list as the full argv): the program name, the source
/// root, then the distribution's include directory (the well-known types), so
/// a proto the caller ships shadows the shipped copy of the same import path.
baseArgs = ((#List String) ["protoc", "-I/src", "-I/protoc/include"])

/// cmd runs the pinned protoc over the source tree `src` in a minimal
/// container and returns the CSpawnResult: the exit code plus the tree
/// captured from the /out output mount. `src` is mounted read-only at /src
/// and is protoc's working directory; each plugin is mounted at
/// /plugins/<name> and passed as --plugin=<name>=/plugins/<name>. `args` are
/// the caller's protoc arguments after the fixed ones: output flags plus the
/// .proto paths to compile, for example ["--go_out=/out"
/// "--go_opt=paths=source_relative" "api/foo.proto"]. protoc and the plugins
/// are statically linked, so the container root is empty apart from the
/// mounts and has no network; ctx.env is prepended to a minimal environment.
.cmd = \(ctx: Ctx, src: b.FS, plugins: (#List Plugin), args: (#List String)) linux.CSpawnResult {
	(linux.amd64 ctx.jc ctx.budget {
		.init    = (linux.initMemfd (protoc ctx))
		.args    = (#concat baseArgs (#concat (pluginFlags plugins) args))
		.env     = (#concat ctx.env ((#List String) [
			"HOME=/tmp",
			"TMPDIR=/tmp",
		]))
		.wd      = "/src"
		.mounts  = [
			(linux.mount "/protoc" (linux.snapshot (dist ctx))),
			(linux.mount "/src" (linux.snapshot src)),
			(pluginMount ctx plugins),
			(linux.mount "/out" (linux.output)),
			(linux.mount "/tmp" (linux.drive 1073741824)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/dev" (linux.emptyDir)),
			(linux.mount "/dev/null" (linux.devNull)),
		]
		.network = []
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})
}

/// run runs the pinned protoc over `src` with no plugins. It is cmd with an
/// empty plugin list: protoc's built-in generators (--python_out, --java_out,
/// --cpp_out, --descriptor_set_out, ...) need no plugin executable.
.run = \(ctx: Ctx, src: b.FS, args: (#List String)) linux.CSpawnResult {
	(cmd ctx src [] args)
}

/// descriptorSet compiles `protos` (paths relative to the root of src) into
/// one FileDescriptorSet at /out/descriptor.pb, including every imported
/// file, and returns it as a flat single-file FS. A failed compile faults the
/// build instead of returning a partial tree.
.descriptorSet = \(ctx: Ctx, src: b.FS, protos: (#List String)) b.FS {
	res = (run ctx src (#concat ((#List String) [
		"--descriptor_set_out=/out/descriptor.pb",
		"--include_imports",
	]) protos))
	_ = (checkExit (res 0))

	((res 1) 1)
}

/// protobufFailed faults with `av`. It is only reached through an APPLY on a
/// taken #match arm, so an unselected arm cannot panic.
protobufFailed = \(av: AnyValue) Unit {
	(#panic av)
}

/// checkExit faults unless `code` is zero. It turns a non-zero protoc exit
/// (for example a missing import) into a failed task instead of a silently
/// accepted partial output tree.
.checkExit = \(code: B8) Unit {
	(#match code {
		0 => {},
		_ => (#apply protobufFailed (#anyValue (String "protobuf: protoc exited with a non-zero status"))),
	})
}
