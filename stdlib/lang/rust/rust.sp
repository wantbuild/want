b      = (#import "build")
git    = (#import "git")
linux  = (#import "os/linux")
alpine = (#import "os/linux/dist/alpine")
debian = (#import "os/linux/dist/debian")

/// downloadBudget is the ceiling a fetch or an unpack runs under: it is
/// I/O-bound, so one core and 2 GiB are enough, including the VM's host
/// overhead. The enclosing target's timeout still bounds the step.
downloadBudget = (b.Cost {
	.memory  = 2147483648
	.cpu     = 1000000
	.timeout = 0
})

/// Ctx defines a rust environment: the job port commands spawn through, the
/// resource ceiling they run under, the platform and version of the toolchain
/// to use, the vendored dependency directory builds read crates from, and a
/// command-wide environment. Callers set it up once with new and hand it to
/// every rust command; withVendor and withEnv return a copy with those slots
/// rebound.
///
/// The pinned toolchain is the musl-hosted distribution: the build containers
/// run the Alpine minirootfs, and rustc links user code with the bundled
/// self-contained musl through its own rust-lld, so no C toolchain is needed
/// and the produced binaries are static.
.Ctx = (#Struct {
	.jc       = b.JobCtx
	.budget   = b.Cost
	.platform = Platform
	.version  = Version
	.vendor   = b.FS
	.env      = (#List String)
})

/// new creates a new Ctx. `platform` and `version` select the toolchain to
/// fetch (see dist); `jc` and `budget` are the job resources commands run
/// under. The vendor directory starts empty, so a crate with no dependencies
/// builds as-is; point it at a fetched directory with withVendor. `env` starts
/// empty; fill it with withEnv. `version` is any Version value, so a caller
/// can force a newer rust than LATEST tracks by passing its own pin (or one
/// exported from versions.sp) without editing the stdlib.
.new = \(jc: b.JobCtx, budget: b.Cost, platform: Platform, version: Version) Ctx {
	(Ctx {
		.jc       = jc
		.budget   = budget
		.platform = platform
		.version  = version
		.vendor   = (b.emptyDir jc)
		.env      = []
	})
}

/// withVendor returns the context with its vendor directory rebound to
/// `vendor`: the tree pkg returned. Commands mount it at /vendor and use it
/// as CARGO_HOME, so the config.toml pkg captured there replaces every
/// source with the vendored directory and cargo never reaches the network.
.withVendor = \(ctx: Ctx, vendor: b.FS) Ctx {
	(Ctx {
		.jc       = ctx.jc
		.budget   = ctx.budget
		.platform = ctx.platform
		.version  = ctx.version
		.vendor   = vendor
		.env      = ctx.env
	})
}

/// withEnv returns the context with its command-wide environment rebound to
/// `env`. Commands prepend the entries to their fixed environment, and the
/// first entry for a variable wins, so an entry here overrides the fixed
/// value: pass e.g. ["RUSTFLAGS=-C target-feature=+crt-static"] or
/// ["CARGO_PROFILE_RELEASE_LTO=true"].
.withEnv = \(ctx: Ctx, env: (#List String)) Ctx {
	(Ctx {
		.jc       = ctx.jc
		.budget   = ctx.budget
		.platform = ctx.platform
		.version  = ctx.version
		.vendor   = ctx.vendor
		.env      = env
	})
}

/// linkStubs assembles the libraries the musl-hosted toolchain needs from the
/// pinned Alpine rootfs and libgcc package: libc.so (the Alpine musl loader,
/// which is also musl itself) so the direct rust-lld invocation resolves -lc,
/// and libgcc_s.so plus libgcc_s.so.1 so it resolves -lgcc_s. The loader also
/// finds libgcc_s.so.1 here at run time. Mount the tree at /usr/local/lib:
/// that is in musl's default library search path, and the container RUSTFLAGS
/// add it to the linker's search path.
/// linkStubsWith is linkStubs under an explicit ceiling for its extraction
/// container, so a smoke that budget itself does not hand it the whole
/// machine.
.linkStubsWith = \(jc: b.JobCtx, budget: b.Cost) b.FS {
	rootfs = (alpine.rootfs jc)
	libgcc = (alpine.libgccWith jc budget)

	(b.fsAssemble jc [
		(b.ent "libc.so" (b.fileAt jc rootfs "lib/ld-musl-x86_64.so.1")),
		(b.ent "libgcc_s.so" (b.fileAt jc libgcc "usr/lib/libgcc_s.so.1")),
		(b.ent "libgcc_s.so.1" (b.fileAt jc libgcc "usr/lib/libgcc_s.so.1")),
	])
}

/// Pin is the download.checked input behind pkg: the project tree (the
/// Cargo.toml/Cargo.lock pair driving the vendoring, plus every local
/// directory a path dependency or a workspace member names), the environment
/// the fetch runs with (so CARGO_* overrides participate in the task key), and
/// the rootfs, CA roots, linker stubs, git, and Rust toolchains the fetch
/// container mounts. The container pieces are built by pkg before the checked
/// download, so the fetch job itself only runs the vendoring. The callback
/// must be a plain Proc with no captures, so these ride in the pin.
.Pin = (#Struct {
	.src    = b.FS
	.env    = (#List String)
	.rootfs = b.FS
	.roots  = b.FS
	.stubs  = b.FS
	.git    = b.FS
	.rustc  = b.FS
	.cargo  = b.FS
})

/// fetchScript runs the dependency vendoring. An Alpine userland supplies sh
/// and the musl loader; the pinned rust distribution lives at /rust and
/// /cargo. cargo's installer writes the vendor directory, and its stdout --
/// the source-replacement config naming that directory -- is copied next to
/// it as /vendor/config.toml, where command containers find it as
/// CARGO_HOME/config.toml. The container's /etc comes from the writable
/// rootfs overlay, so writing resolv.conf there gives it a resolver (the
/// network proxy forwards the UDP query to the real resolver). The CA roots
/// are concatenated into one bundle because the Alpine image ships none. The
/// single quotes inside are literal shell quoting (the spore string is
/// delimited by double quotes).
fetchScript = (String "set -e; echo 'nameserver 1.1.1.1' > /etc/resolv.conf; cat /etc/ssl/certs/*.crt > /tmp/ca.pem; export SSL_CERT_FILE=/tmp/ca.pem GIT_SSL_CAINFO=/tmp/ca.pem CARGO_HTTP_CAINFO=/tmp/ca.pem; cargo vendor --locked /vendor/vendor > /tmp/cargo-config.toml; cp /tmp/cargo-config.toml /vendor/config.toml")

/// fetchEnv is the fixed environment pkg's fetch runs with. PATH prefers the
/// pinned cargo and rustc, then the static git. CARGO_HOME lives on a
/// per-run drive (see fetchVendor) so the registry cache never leaks into the
/// returned tree; the vendored directory is the output. GIT_TEMPLATE_DIR
/// points git at an existing empty directory because the static build ships
/// no templates.
fetchEnv = ((#List String) [
	"PATH=/cargo/bin:/rust/bin:/git:/usr/bin:/bin",
	"CARGO_HOME=/state/cargo",
	"HOME=/tmp",
	"TMPDIR=/tmp",
	"GIT_TEMPLATE_DIR=/tmp",
])

/// fetchVendor is the download.checked callback behind pkg: it takes the
/// callback context (jobs + internet) and the opaque pin (a Pin), and runs
/// `cargo vendor --locked` in a network-enabled container with the pinned rust
/// distribution mounted at /rust (a complete sysroot: dist merges the standard
/// library in) and /cargo, the static git on PATH for git-sourced dependencies,
/// and the pinned CA roots for TLS. The project tree is mounted read-only:
/// --locked refuses to touch the lock file, and editing it is the caller's job.
/// The vendored crates and the captured source-replacement config are written
/// to /vendor and returned as the tree. The registry cache stays per-run (a
/// drive), like the other toolchains' fetch caches: the returned tree is
/// content-pinned by download.checked, so a warm cache could only reject a tree
/// it would otherwise reproduce. It is a capture-free Proc so the download
/// executor can apply it directly.
fetchVendor = \(dc: b.DownloadCtx, pin: AnyValue) b.FS {
	p   = (#unwrap Pin pin)
	jc  = dc.jobs
	res = (linux.amd64 jc (b.budget jc) {
		.init    = (linux.initPath "/bin/sh")
		.args    = ["/bin/sh", "-c", fetchScript]
		.env     = (#concat p.env fetchEnv)
		.wd      = "/src"
		.mounts  = [
			// The root is writable: the snapshot is the read-only lower and a
			// small tmpfs upper takes the container's rootfs writes.
			(linux.mount "/" (linux.overlay (linux.snapshot p.rootfs) (linux.tmpfs 10000000))),
			(linux.mount "/etc/ssl/certs" (linux.snapshot p.roots)),
			(linux.mount "/rust" (linux.snapshot p.rustc)),
			(linux.mount "/cargo" (linux.snapshot p.cargo)),
			(linux.mount "/usr/local/lib" (linux.snapshot p.stubs)),
			(linux.mount "/git" (linux.snapshot p.git)),
			(linux.mount "/src" (linux.snapshot p.src)),
			(linux.mount "/vendor" (linux.output)),
			(linux.mount "/state" (linux.drive 8589934592)),
			(linux.mount "/tmp" (linux.drive 8589934592)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/dev" (linux.emptyDir)),
			(linux.mount "/dev/null" (linux.devNull)),
		]
		.network = [
			(linux.net "eth0" (linux.internet dc.internet)),
		]
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})
	// A failed fetch must fault here, not return a partial tree whose hash
	// only fails later: the exit code is the fetch's primary result.
	_ = (checkExit (res 0))

	((res 1) 1)
}

/// pkg fetches the vendored dependency graph for the project tree `src`: it
/// runs `cargo vendor --locked` in a network-enabled container with the pinned
/// toolchain and returns the resulting directory as a b.FS: the vendored
/// crates plus cargo's source-replacement config (config.toml), which
/// command containers read from CARGO_HOME. `src` must contain Cargo.toml and
/// a committed Cargo.lock; the lock is the pinned solution (like go.sum), and
/// --locked refuses to update it. The task carries the whole project tree
/// rather than just the manifests, because a workspace member or a path
/// dependency may name any local directory in it, and it carries ctx.env, so
/// the fetch runs under the same overrides the caller set on the context. The
/// result is audited by download.checked against `hash`: on a checksum
/// mismatch the build faults with the actual checksum, which should be pasted
/// back into the caller's pin. Mount the returned tree on the context with
/// withVendor before building.
.pkg = \(ctx: Ctx, src: b.FS, hash: B256) b.FS {
	pin = (Pin {
		.src    = src
		.env    = ctx.env
		.rootfs = (alpine.rootfs ctx.jc)
		.roots  = (debian.caRoots ctx.jc)
		.stubs  = (linkStubsWith ctx.jc downloadBudget)
		.git    = (git.tool ctx.jc)
		.rustc  = (rustcDist ctx)
		.cargo  = (cargoDist ctx)
	})

	(b.downloadCheckedWith ctx.jc downloadBudget {
		.fs    = fetchVendor
		.input = (#anyValue pin)
		.hash  = hash
	})
}

/// cmdEnv is the fixed environment every command container starts with. PATH
/// prefers the pinned cargo and rustc. CARGO_HOME is the vendor mount, so the
/// config.toml pkg captured there replaces every source with the vendored
/// directory. CARGO_TARGET_DIR is a named cache volume, so compiled artifacts
/// are reused across runs. CARGO_NET_OFFLINE keeps every command off the
/// network even when no source replacement is configured. The linker is the
/// rust-lld bundled with the toolchain: rustc links musl targets
/// self-contained, so no cc is needed. RUSTFLAGS adds the stubs directory
/// (see linkStubs) to the linker's search path. The CARGO_TARGET_* name and
/// RUSTFLAGS are spelled for the pinned musl triple; forcing a different
/// platform would need a matching pin and this environment revisited.
cmdEnv = ((#List String) [
	"PATH=/cargo/bin:/rust/bin:/usr/bin:/bin",
	"CARGO_HOME=/vendor",
	"CARGO_TARGET_DIR=/target",
	"CARGO_NET_OFFLINE=true",
	"CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=/rust/lib/rustlib/x86_64-unknown-linux-musl/bin/rust-lld",
	"RUSTFLAGS=-L /usr/local/lib",
	"HOME=/tmp",
	"TMPDIR=/tmp",
])

/// spawn is the shared container builder behind cmd, build, test, and sh: an
/// Alpine userland at /, the pinned compiler at /rust (a complete sysroot:
/// dist merges the standard library in), cargo at /cargo, the loader stubs at
/// /usr/local/lib, cwd at /src, ctx.vendor at /vendor, a persistent target
/// cache at /target, scratch at /tmp, and a writable output capture at /out.
/// The source at /src is an overlay: the cached snapshot is the read-only
/// lower layer and a 1 GB drive is the writable upper, so build scratch
/// (Cargo.lock updates, generated files) lands on the drive and is discarded
/// without touching the snapshot. The container has no network beyond
/// loopback, so a command can only use ctx.vendor or path dependencies in the
/// source tree. ctx.env is prepended to the fixed environment and the first
/// entry for a variable wins, so callers can override the fixed values.
/// stdout/stderr stream to the job log.
spawn = \(ctx: Ctx, cwd: b.FS, init_path: String, args: (#List String)) linux.CSpawnResult {
	rootfs    = (alpine.rootfs ctx.jc)
	stubs     = (linkStubsWith ctx.jc downloadBudget)
	rustcTool = (rustcDist ctx)
	cargoTool = (cargoDist ctx)

	(linux.amd64 ctx.jc ctx.budget {
		.init    = (linux.initPath init_path)
		.args    = args
		.env     = (#concat ctx.env cmdEnv)
		.wd      = "/src"
		.mounts  = [
			// The root is writable: the snapshot is the read-only lower and a
			// small tmpfs upper takes the container's rootfs writes.
			(linux.mount "/" (linux.overlay (linux.snapshot rootfs) (linux.tmpfs 10000000))),
			(linux.mount "/rust" (linux.snapshot rustcTool)),
			(linux.mount "/cargo" (linux.snapshot cargoTool)),
			(linux.mount "/usr/local/lib" (linux.snapshot stubs)),
			// The source is writable via a drive upper, so cargo's lock and
			// scratch writes are discarded instead of modifying the snapshot.
			(linux.mount "/src" (linux.overlay (linux.snapshot cwd) (linux.drive 1073741824))),
			// The vendor tree is CARGO_HOME: cargo reads its config.toml and
			// the vendored crates, and any cache writes land on the discarded
			// upper.
			(linux.mount "/vendor" (linux.overlay (linux.snapshot ctx.vendor) (linux.drive 1073741824))),
			(linux.mount "/out" (linux.output)),
			// The target directory persists across runs as a named cache
			// volume. It is keyed by content, so reuse only skips recompiles.
			(linux.mount "/target" (linux.cache (b.cache ctx.jc "rust-target"))),
			(linux.mount "/tmp" (linux.drive 8589934592)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/sys" (linux.sysfs)),
			(linux.mount "/sys/fs/cgroup" (linux.cgroup2fs)),
			(linux.mount "/dev" (linux.devnodes)),
			(linux.mount "/dev/pts" (linux.devpts)),
			(linux.mount "/dev/shm" (linux.tmpfs 268435456)),
			(linux.mount "/run" (linux.emptyDir)),
		]
		.network = [
			(linux.net "lo" (linux.loopback)),
		]
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})
}

/// cmd runs the pinned cargo over the project tree `cwd` in a minimal
/// container and returns the CSpawnResult: the exit code plus the tree
/// captured from the /out output mount. `cwd` is mounted at /src and is the
/// command's working directory; `args` is the full argv (normally starting
/// with "cargo", e.g. ["cargo", "build", "--release", "--bin", "app"]).
/// Everything is offline and resolves from the vendored directory (see
/// withVendor), so only commands cargo can run without the network succeed.
.cmd = \(ctx: Ctx, cwd: b.FS, args: (#List String)) linux.CSpawnResult {
	(spawn ctx cwd "/cargo/bin/cargo" args)
}

/// sh runs the shell `script` over the project tree `cwd` through spawn (the
/// Alpine busybox shell as init). build and test use it to redirect cargo's
/// output into /out and to copy artifacts, which a bare argv cannot express.
sh = \(ctx: Ctx, cwd: b.FS, script: String) linux.CSpawnResult {
	(spawn ctx cwd "/bin/sh" ((#List String) ["sh", "-c", script]))
}

/// build compiles the binary target `bin` in release mode into a static
/// executable and returns it at the root of a wantfs tree as "app". The
/// command runs with --locked, so it fails rather than updating Cargo.lock.
/// Dependencies come from ctx.vendor (see withVendor); a path dependency in
/// the source tree is read directly. The container's exit code is not checked
/// here: a failed build yields whatever cargo wrote before failing, which the
/// caller observes as a missing or partial tree. Use checkExit when a failure
/// must fault the build.
.build = \(ctx: Ctx, src: b.FS, bin: String) b.FS {
	res = (sh ctx src (#flatten (#list [
		"set -e; cargo build --release --locked --bin '",
		bin,
		"' && cp /target/release/",
		bin,
		" /out/app",
	])))

	((res 1) 1)
}

/// test builds and runs the project's tests with `cargo test --locked` in a
/// single container. It returns the CSpawnResult: the exit code plus an output
/// tree containing the captured stdout and stderr (as /stdout and /stderr),
/// enumerable with b.ls. A non-zero exit code means the tests (or the build)
/// failed; check it with checkExit. Dependencies come from ctx.vendor, and
/// with no network the test binaries may only bind loopback sockets.
.test = \(ctx: Ctx, src: b.FS) linux.CSpawnResult {
	(sh ctx src "cargo test --locked > /out/stdout 2> /out/stderr; exit $?")
}

/// rustFailed faults with `av`. It is only reached through an APPLY on a
/// taken #match arm, so an unselected arm cannot panic.
rustFailed = \(av: AnyValue) Unit {
	(#panic av)
}

/// checkExit faults unless `code` is zero. It turns a non-zero cargo exit (for
/// example a failing test) into a failed task instead of a silently accepted
/// output tree.
.checkExit = \(code: B8) Unit {
	(#match code {
		0 => {},
		_ => (#apply rustFailed (#anyValue (String "rust: command exited with a non-zero status"))),
	})
}
