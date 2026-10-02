b      = (#import "build")
linux  = (#import "linux")
debian = (#import "linux/dist/debian")

/// Ctx defines a Go environment: the job port commands spawn through, the
/// resource ceiling they run under, the platform and version of the toolchain
/// to use, the module cache builds read dependencies from, and a command-wide
/// environment. Callers set it up once with new and hand it to every go
/// command. Platform and version select the distribution (dist); the modcache
/// and env slots are rebound with withModcache and withEnv (or withTarget).
.Ctx = (#Struct {
    .jc       = b.JobCtx
    .limits   = b.Limits
    .platform = Platform
    .version  = Version
    .modcache = b.FS
    .env      = (#List String)
})

/// new creates a new Ctx. `platform` and `version` select the toolchain to
/// fetch (see dist); `jc` and `limits` are the job resources commands run
/// under. The module cache starts empty, so a module with no dependencies
/// builds as-is; point it at a fetched module cache with withModcache. `env`
/// starts empty; fill it with withEnv.
.new = \(jc: b.JobCtx, limits: b.Limits, platform: Platform, version: Version) Ctx {
    (Ctx {
        .jc       = jc
        .limits   = limits
        .platform = platform
        .version  = version
        .modcache = (b.emptyDir jc)
        .env      = []
    })
}

/// withModcache returns the context with its module cache rebound to
/// `modcache`: the tree pkg returned. Commands mount it read-only at the
/// container's GOMODCACHE.
.withModcache = \(ctx: Ctx, modcache: b.FS) Ctx {
    (Ctx {
        .jc       = ctx.jc
        .limits   = ctx.limits
        .platform = ctx.platform
        .version  = ctx.version
        .modcache = modcache
        .env      = ctx.env
    })
}

/// withEnv returns the context with its command-wide environment rebound to
/// `env`. The entries are prepended to the fixed environment spawn sets, and
/// the first entry for a variable wins (Go's os.Getenv), so an entry here
/// overrides the fixed value: pass e.g. ["GOFLAGS=-mod=mod"] or
/// ["CGO_ENABLED=1"].
.withEnv = \(ctx: Ctx, env: (#List String)) Ctx {
    (Ctx {
        .jc       = ctx.jc
        .limits   = ctx.limits
        .platform = ctx.platform
        .version  = ctx.version
        .modcache = ctx.modcache
        .env      = env
    })
}

/// withTarget returns the context with GOOS and GOARCH for `target` prepended
/// to its environment, so commands build for that platform instead of the
/// toolchain's own. Because CGO is disabled, pure-Go builds cross-compile to
/// any GOOS/GOARCH the toolchain supports; the toolchain itself still runs on
/// ctx.platform. Cross-compiled test binaries cannot run: use build, or test
/// on a native context.
.withTarget = \(ctx: Ctx, target: Platform) Ctx {
    (Ctx {
        .jc       = ctx.jc
        .limits   = ctx.limits
        .platform = ctx.platform
        .version  = ctx.version
        .modcache = ctx.modcache
        .env      = (#concat ((#List String) [(#concat "GOOS=" target.os), (#concat "GOARCH=" target.arch)]) ctx.env)
    })
}

/// modFetchScript runs the module download. A Debian userland supplies `sh`
/// and `/etc`; the pinned Go distribution lives at /usr/local/go. The
/// container's /etc comes from the writable rootfs overlay, so writing
/// resolv.conf there gives it a resolver (the network proxy forwards the UDP
/// query to the real resolver). The single quotes inside are literal shell
/// quoting (the spore string is delimited by double quotes).
modFetchScript = (String "echo 'nameserver 1.1.1.1' > /etc/resolv.conf; exec /usr/local/go/bin/go mod download")

/// Pin is the download.checked input behind pkg: the module source tree (the
/// go.mod/go.sum pair driving the fetch, plus every local directory a replace
/// directive or a go.work workspace names), the environment the fetch runs
/// with (so GOPROXY, GOPRIVATE, GOFLAGS, and friends participate in the task
/// key), and the platform/version of the toolchain to fetch with. The callback
/// must be a plain Proc with no captures, so these ride in the pin and
/// fetchMods rebuilds its Ctx from the callback's job port.
Pin = (#Struct {
    .mods     = b.FS
    .env      = (#List String)
    .platform = Platform
    .version  = Version
})

/// fetchMods is the download.checked callback behind pkg: it takes the
/// callback context (jobs + internet) and the opaque pin (a Pin), rebuilds the
/// go Ctx from the callback's job port and the pin's platform/version, and
/// runs `go mod download` in a network-enabled Debian container with the
/// pinned Go distribution at /usr/local/go and the pinned CA roots at
/// /etc/ssl/certs so the fetch can verify TLS. The pin's env is prepended to
/// the fetch environment. The module cache is written to /out (GOMODCACHE) and
/// captured back as the returned tree. It is a capture-free Proc so the
/// download executor can apply it directly.
fetchMods = \(dc: b.DownloadCtx, pin: AnyValue) b.FS {
    p     = (#unwrapAnyValue Pin pin)
    jc    = dc.jobs
    ctx   = (new jc (b.limits jc) p.platform p.version)
    deb   = (debian.rootfs jc)
    roots = (debian.caRoots jc)
    tool  = (dist ctx)
    res   = (linux.run jc {
        .init    = (linux.initPath "/bin/sh")
        .args    = ["/bin/sh", "-c", modFetchScript]
        .env     = (#concat p.env ((#List String) [
            "PATH=/usr/local/go/bin:/usr/bin:/bin",
            "GOROOT=/usr/local/go",
            "GOPATH=/state/gopath",
            "GOMODCACHE=/out",
            "GOCACHE=/state/gocache",
            "GOTOOLCHAIN=local",
            "CGO_ENABLED=0",
            "HOME=/tmp",
            "TMPDIR=/tmp",
        ]))
        .wd      = "/src"
        .mounts  = [
            // The root is writable: the snapshot is the read-only lower and a
            // small tmpfs upper takes the container's rootfs writes.
            (linux.mount "/" (linux.overlay (linux.snapshot deb) (linux.tmpfs 10000000))),
            (linux.mount "/etc/ssl/certs" (linux.snapshot roots)),
            (linux.mount "/usr/local/go" (linux.snapshot tool)),
            // The source is writable: `go mod download` may add go.sum
            // entries. The drive upper keeps the mounted snapshot read-only
            // and discards the additions; the returned module cache is what
            // the caller keeps.
            (linux.mount "/src" (linux.overlay (linux.snapshot p.mods) (linux.drive 1073741824))),
            (linux.mount "/out" (linux.output)),
            // The fetch caches stay per-run (a drive): the returned module
            // tree is content-pinned by download.checked, so a warm cache can
            // only reject a tree it would otherwise reproduce.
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

    ((res 1) 1)
}

/// pkg fetches the Go module cache for the module tree `src`: it runs
/// `go mod download` in a network-enabled container with the pinned toolchain
/// and returns the resulting GOMODCACHE as a b.FS. The task carries the whole
/// module tree rather than just go.mod/go.sum, because a replace directive or
/// a go.work workspace may name any local directory in it, and it carries
/// ctx.env, so the fetch runs under the same GOFLAGS/GOPROXY/... overrides the
/// caller set on the context. The result is audited by download.checked
/// against `hash`: on a checksum mismatch the build faults with the actual
/// checksum, which should be pasted back into the caller's pin. Mount the
/// returned tree on the context with withModcache before building.
.pkg = \(ctx: Ctx, src: b.FS, hash: B256) b.FS {
    pin = (Pin {
        .mods     = src
        .env      = ctx.env
        .platform = ctx.platform
        .version  = ctx.version
    })

    (b.downloadChecked ctx.jc {
        .fs    = fetchMods
        .input = (#anyValue pin)
        .hash  = hash
    })
}

/// cmd runs the pinned go tool over the module tree `cwd` in a minimal
/// container and returns the CSpawnResult: the exit code plus the tree
/// captured from the /out output mount. `cwd` is mounted at /src and is the
/// command's working directory; `args` is the full argv (normally starting
/// with "go", e.g. ["go", "build", "-o", "/out/app", "./cmd/foo"]). It is the
/// general entry point behind build; test and testBinaries use the same
/// container through spawn with the Debian shell as init.
.cmd = \(ctx: Ctx, cwd: b.FS, args: (#List String)) linux.CSpawnResult {
    (spawn ctx cwd "/usr/local/go/bin/go" args)
}

/// spawn is the shared container builder behind cmd, test, and testBinaries:
/// a Debian userland at /, the pinned toolchain at /usr/local/go, cwd at /src,
/// ctx.modcache at GOMODCACHE (/go/pkg/mod), a persistent build cache at
/// /gocache, scratch at /tmp, and a writable output mount at /out. The
/// container has no network: module fetches are disabled (GOPROXY=off) and the
/// Go toolchain is pinned (GOTOOLCHAIN=local), so a command can only use
/// ctx.modcache or a vendor directory. ctx.env is prepended to the fixed
/// environment; the first entry for a variable wins, so callers can override
/// the fixed values.
spawn = \(ctx: Ctx, cwd: b.FS, init_path: String, args: (#List String)) linux.CSpawnResult {
    deb  = (debian.rootfs ctx.jc)
    tool = (dist ctx)

    (linux.run ctx.jc {
        .init    = (linux.initPath init_path)
        .args    = args
        .env     = (#concat ctx.env ((#List String) [
            "PATH=/usr/local/go/bin:/usr/bin:/bin",
            "GOROOT=/usr/local/go",
            "GOPATH=/go",
            "GOMODCACHE=/go/pkg/mod",
            "GOCACHE=/gocache",
            "GOTOOLCHAIN=local",
            "GOPROXY=off",
            "CGO_ENABLED=0",
            "HOME=/tmp",
            "TMPDIR=/tmp",
        ]))
        .wd      = "/src"
        .mounts  = [
            (linux.mount "/" (linux.overlay (linux.snapshot deb) (linux.tmpfs 10000000))),
            (linux.mount "/usr/local/go" (linux.snapshot tool)),
            (linux.mount "/src" (linux.snapshot cwd)),
            // Go writes lock files into the module cache, so it needs a
            // writable upper over the read-only cache snapshot.
            (linux.mount "/go/pkg/mod" (linux.overlay (linux.snapshot ctx.modcache) (linux.tmpfs 10000000))),
            (linux.mount "/out" (linux.output)),
            // The Go build cache persists across runs as a named cache volume.
            // It is keyed by content, so reuse only skips recompilation.
            (linux.mount "/gocache" (linux.cache "go-build")),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/sys" (linux.sysfs)),
            (linux.mount "/sys/fs/cgroup" (linux.cgroup2fs)),
            (linux.mount "/dev" (linux.devnodes)),
            (linux.mount "/dev/pts" (linux.devpts)),
            (linux.mount "/dev/shm" (linux.tmpfs 268435456)),
            (linux.mount "/tmp" (linux.drive 8589934592)),
        ]
        .network = []
        .stdin   = (linux.stdinNull)
        .stdout  = (linux.outputLog)
        .stderr  = (linux.outputLog)
    })
}

/// sh runs the shell `script` over the module tree `cwd` through spawn (the
/// Debian shell as init). test and testBinaries use it to redirect go's output
/// into /out and to loop over packages, which the go tool alone cannot do.
sh = \(ctx: Ctx, cwd: b.FS, script: String) linux.CSpawnResult {
    (spawn ctx cwd "/bin/sh" ((#List String) ["sh", "-c", script]))
}

/// build compiles the main package at `entrypoint` (a path within modfs, e.g.
/// "./cmd/foo") into a static executable and returns it at the root of a
/// wantfs tree. The command runs on ctx.platform and targets it unless ctx.env
/// overrides GOOS/GOARCH (see withTarget); because CGO is disabled, pure-Go
/// builds cross-compile to any GOOS/GOARCH. Dependencies come from
/// ctx.modcache (see withModcache); a vendor directory in modfs is picked up
/// automatically. The container's exit code is not checked here: a failed
/// build yields whatever go wrote before failing, which the caller observes as
/// a missing or partial tree. Use checkExit when a failure must fault the
/// build.
.build = \(ctx: Ctx, modfs: b.FS, entrypoint: String) b.FS {
    res = (cmd ctx modfs
        ((#List String) ["go", "build", "-trimpath", "-buildvcs=false", "-o", "/out/app", entrypoint]))

    ((res 1) 1)
}

/// test builds and runs the module's tests with `go test ./...` in a single
/// container on ctx.platform. It returns the CSpawnResult: the exit code plus
/// an output tree containing the captured stdout and stderr (as /stdout and
/// /stderr), enumerable with b.ls. A non-zero exit code means the tests (or
/// the build) failed; check it with checkExit. GOOS/GOARCH overrides on ctx
/// apply here too, but cross-compiled test binaries cannot run: test on the
/// toolchain's own platform.
.test = \(ctx: Ctx, modfs: b.FS) linux.CSpawnResult {
    (sh ctx modfs "go test -buildvcs=false ./... > /out/stdout 2> /out/stderr; exit $?")
}

/// testBinariesScript compiles one test binary per package into /out, naming
/// each after its package path with '/' replaced by '_'.
testBinariesScript = (String "set -e; for pkg in $(go list ./...); do name=$(printf %s $pkg | tr / _); go test -buildvcs=false -c -o /out/$name.test $pkg; done")

/// testBinaries compiles every package's test binary into the output tree,
/// without running them. Enumerate the resulting binaries with b.ls and run
/// them (in parallel, in separate containers) as the caller sees fit.
.testBinaries = \(ctx: Ctx, modfs: b.FS) linux.CSpawnResult {
    (sh ctx modfs testBinariesScript)
}

/// goFailed faults with `av`. It is only reached through an APPLY on a taken
/// #match arm, so an unselected arm cannot panic.
goFailed = \(av: AnyValue) Unit {
    (#panic av)
}

/// checkExit faults unless `code` is zero. It turns a non-zero `go` exit (for
/// example a failing test) into a failed task instead of a silently accepted
/// output tree.
.checkExit = \(code: B8) Unit {
    (#match (#eq code (B8 0)) {
        0 => (#apply goFailed (#anyValue (String "go: command exited with a non-zero status"))),
        1 => {},
    })
}
