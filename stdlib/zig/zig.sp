b      = (#import "build")
git    = (#import "git")
linux  = (#import "linux")
debian = (#import "linux/dist/debian")
ns     = (#import "core:ns")
paths  = (#import "build/paths")
sys    = (#import "sys")

/// Ctx defines a zig environment: the job port commands spawn through, the
/// resource ceiling they run under, the platform and version of the toolchain
/// to use, the zig-pkg directory commands read dependencies from, and a
/// command-wide environment. Callers set it up once with new and hand it to
/// every zig command; withPkgfs and withEnv return a copy with those slots
/// rebound.
.Ctx = (#Struct {
    .jc       = b.JobCtx
    .limits   = b.Limits
    .platform = Platform
    .version  = Version
    .pkgfs    = b.FS
    .env      = (#List String)
})

/// new creates a new Ctx. `platform` and `version` select the toolchain to
/// fetch; `jc` and `limits` are the job resources commands run under. The
/// package directory starts empty, so a module with no remote dependencies
/// builds as-is; point it at a fetched package directory with withPkgfs. `env`
/// starts empty; fill it with withEnv.
.new = \(jc: b.JobCtx, limits: b.Limits, platform: Platform, version: Version) Ctx {
    (Ctx {
        .jc       = jc
        .limits   = limits
        .platform = platform
        .version  = version
        .pkgfs    = (b.emptyDir jc)
        .env      = []
    })
}

/// withPkgfs returns the context with its package directory rebound to
/// `pkgfs`: the tree pkg returned. Commands mount it at /src/zig-pkg, the
/// value ZIG_LOCAL_PKG_DIR names, so build steps read dependencies from there
/// instead of the network.
.withPkgfs = \(ctx: Ctx, pkgfs: b.FS) Ctx {
    (Ctx {
        .jc       = ctx.jc
        .limits   = ctx.limits
        .platform = ctx.platform
        .version  = ctx.version
        .pkgfs    = pkgfs
        .env      = ctx.env
    })
}

/// withEnv returns the context with its command-wide environment rebound to
/// `env`. cmd prepends the entries to its fixed environment, and the first
/// entry for a variable wins, so an entry here overrides the fixed value.
.withEnv = \(ctx: Ctx, env: (#List String)) Ctx {
    (Ctx {
        .jc       = ctx.jc
        .limits   = ctx.limits
        .platform = ctx.platform
        .version  = ctx.version
        .pkgfs    = ctx.pkgfs
        .env      = env
    })
}

/// pkgFetchScript runs the dependency fetch. A Debian userland supplies `sh`
/// (the pinned Zig distribution has no shell). `zig build --fetch` downloads
/// the packages declared by build.zig.zon into /out; Zig verifies the
/// git+https dependency URLs against the CA roots mounted at /etc/ssl/certs
/// (the Debian base image ships none; see debian.caRoots). Fetching never
/// executes the build file, but `zig build` still requires one to exist and
/// resolves build.zig.zon next to it, so --build-file names the mounted
/// build.zig.zon itself: the package root is /src either way. The container's
/// /etc comes from the writable rootfs overlay, so writing resolv.conf there
/// gives the container a resolver (the network proxy forwards the UDP query to
/// the real resolver). The single quotes inside are literal shell quoting (the
/// spore string is delimited by double quotes).
pkgFetchScript = (String "echo 'nameserver 1.1.1.1' > /etc/resolv.conf; mkdir -p /out; exec /zig/zig build --fetch --build-file /src/build.zig.zon --pkg-dir /out")

/// Pin is the download.checked input behind pkg: the module manifests (the
/// root build.zig.zon and the build.zig.zon of every path dependency it names)
/// plus the platform and version of the toolchain to fetch. The callback must
/// be a plain Proc with no captures, so platform/version ride in the pin and
/// fetchPkgs rebuilds its Ctx from the callback's job port.
Pin = (#Struct {
    .manifests = b.FS
    .platform  = Platform
    .version   = Version
})

/// fetchPkgs is the download.checked callback behind pkg: it takes the
/// callback context (jobs + internet) and the opaque pin (a Pin), rebuilds the
/// zig Ctx from the callback's job port and the pin's platform/version, and
/// runs `zig build --fetch` in a network-enabled Debian container with the
/// pinned Zig distribution at /zig. The pinned ca-certificates roots are
/// mounted at /etc/ssl/certs so the fetch can verify the git+https
/// dependencies. The fetched package directory is captured from the /out mount
/// and returned. It is a capture-free Proc so the download executor can apply
/// it directly.
fetchPkgs = \(dc: b.DownloadCtx, pin: AnyValue) b.FS {
    p     = (#unwrapAnyValue Pin pin)
    jc    = dc.jobs
    ctx   = (new jc (b.limits jc) p.platform p.version)
    deb   = (debian.rootfs jc)
    roots = (debian.caRoots jc)
    tool  = (dist ctx)
    res   = (linux.run jc {
        .init    = (linux.initPath "/bin/sh")
        .args    = ["/bin/sh", "-c", pkgFetchScript]
        .env     = [
            "HOME=/tmp",
            "TMPDIR=/tmp",
            "ZIG_LOCAL_PKG_DIR=/out",
            "ZIG_LOCAL_CACHE_DIR=/state/zig-cache",
            "ZIG_GLOBAL_CACHE_DIR=/state/zig-global",
        ]
        .wd      = "/src"
        .mounts  = [
            // The root is writable: the snapshot is the read-only lower and a
            // small tmpfs upper takes the container's rootfs writes.
            (linux.mount "/" (linux.overlay (linux.snapshot deb) (linux.tmpfs 10000000))),
            (linux.mount "/etc/ssl/certs" (linux.snapshot roots)),
            (linux.mount "/zig" (linux.snapshot tool)),
            (linux.mount "/src" (linux.snapshot p.manifests)),
            (linux.mount "/out" (linux.output)),
            // The fetch caches stay per-run (a drive), unlike the build caches
            // in buildArgs: the returned package tree is content-pinned by
            // download.checked, and a warm Zig cache can produce a slightly
            // different tree, which the pin rejects as a checksum mismatch.
            (linux.mount "/state" (linux.drive 8589934592)),
            (linux.mount "/tmp" (linux.tmpfs 10000000)),
            // 10 MB tmpfs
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

/// pkg fetches the Zig dependencies declared by the build.zig.zon in the
/// source tree `src` and returns the resulting zig-pkg directory as a
/// b.FS. The fetch task carries the module's manifests — the root
/// build.zig.zon and the build.zig.zon of every path dependency it names
/// (e.g. this module's `vendor/`) — because `zig build --fetch` resolves each
/// path dependency's manifest to discover the remote dependencies it brings
/// in, plus the toolchain platform/version the fetch should run with (see
/// Pin). Editing any other file in `src` keeps the same task and its cached
/// package directory instead of refetching. The fetch runs in a
/// network-enabled container and its result is audited by download.checked
/// against `hash`: on a checksum mismatch the build faults with a Failure
/// naming the actual checksum, which should be pasted back into the caller's
/// pin.
.pkg = \(ctx: Ctx, src: b.FS, hash: B256) b.FS {
    manifests = (b.filterPaths ctx.jc src (paths.suffix "build.zig.zon"))
    pin       = (Pin {
        .manifests = manifests
        .platform  = ctx.platform
        .version   = ctx.version
    })

    (b.downloadChecked ctx.jc {
        .fs    = fetchPkgs
        .input = (#anyValue pin)
        .hash  = hash
    })
}

/// buildFlags are the fixed `zig build` arguments appended after the caller's
/// arguments: the build file inside the mounted source, the install prefix on
/// the output-capture mount, and the local cache directory (a named cache
/// volume; see cmd). Dependencies are read from the mounted zig-pkg directory
/// (ZIG_LOCAL_PKG_DIR), never the network.
buildFlags = ((#List String) ["--build-file", "/src/build.zig", "--prefix", "/out", "--cache-dir", "/cache/local"])

/// cmd runs the pinned zig tool over the source tree `cwd` and returns the
/// CSpawnResult: the container's exit code plus the output tree captured from
/// the /out install mount. `cwd` is mounted at /src and is the command's
/// working directory; `args` is the full argv (normally starting with
/// "/zig/zig", for example ["/zig/zig", "build", "test"]). buildArgs adds the
/// fixed `zig build` flags for the common case.
///
/// The container root is the pinned Debian base: steps like `test` link and
/// run executables against a libc userland, which the bare Zig distribution
/// does not provide. The pinned Zig distribution is mounted at /zig, the
/// context's package directory (see withPkgfs) at /src/zig-pkg (the value
/// ZIG_LOCAL_PKG_DIR names), and /out is an output-capture mount. /tmp is
/// scratch (HOME, TMPDIR, git templates). The Zig local cache (--cache-dir)
/// and global cache are named cache volumes that persist across runs, so a
/// rebuild after some inputs change reuses compiled artifacts instead of
/// recompiling everything.
///
/// The source at /src is an overlay: the cached snapshot is the read-only
/// lower layer and a 1 GB drive is the writable upper. `zig build` writes its
/// generated embedded payloads (via addCopyFileToSource) back into the tree;
/// those additions land on the drive, so the snapshot stays read-only, the
/// source's materialization cache is reused across runs, and the small root
/// tmpfs is never involved. The container has no network, so a command may
/// only use dependencies already in the package directory or the source tree.
/// ctx.env is prepended to the fixed environment and the first entry for a
/// variable wins, so callers can override the fixed values. stdout/stderr
/// stream to the job log.
.cmd = \(ctx: Ctx, cwd: b.FS, args: (#List String)) linux.CSpawnResult {
    deb  = (debian.rootfs ctx.jc)
    tool = (dist ctx)
    gitt = (git.tool ctx.jc)

    (linux.run ctx.jc {
        .init    = (linux.initPath "/zig/zig")
        .args    = args
        .env     = (#concat ctx.env ((#List String) [
            "PATH=/git:/usr/bin:/bin",
            "HOME=/tmp",
            "TMPDIR=/tmp",
            "XDG_CACHE_HOME=/tmp/cache",
            "ZIG_GLOBAL_CACHE_DIR=/cache/global",
            "ZIG_LOCAL_PKG_DIR=/src/zig-pkg",
            // The static git ships no templates directory; point it at an
            // existing empty directory so git does not warn on every run.
            "GIT_TEMPLATE_DIR=/tmp",
        ]))
        .wd      = "/src"
        .mounts  = [
            // The root is writable: the snapshot is the read-only lower and a
            // small tmpfs upper takes the container's rootfs writes.
            (linux.mount "/" (linux.overlay (linux.snapshot deb) (linux.tmpfs 10000000))),
            (linux.mount "/git" (linux.snapshot gitt)),
            (linux.mount "/zig" (linux.snapshot tool)),
            // The source is an overlay: the cached snapshot is the read-only
            // lower, and a 1 GB drive is the writable upper. `zig build` writes
            // its generated embedded payloads back into the tree; those
            // additions land on the drive, so the snapshot stays untouched and
            // the small root tmpfs is not involved.
            (linux.mount "/src" (linux.overlay (linux.snapshot cwd) (linux.drive 1073741824))),
            (linux.mount "/src/zig-pkg" (linux.snapshot ctx.pkgfs)),
            (linux.mount "/out" (linux.output)),
            // The Zig build caches are named cache volumes shared across runs:
            // the local cache (--cache-dir) holds this project's compiled
            // artifacts, and the global cache holds compiler outputs reused
            // across projects. Persisting them is what makes an incremental
            // `want build` skip recompilation.
            (linux.mount "/cache/local" (linux.cache "zig-local")),
            (linux.mount "/cache/global" (linux.cache "zig-global")),
            // /tmp stays scratch (HOME, TMPDIR, git templates), so it is a
            // drive removed when the task ends rather than a persistent cache.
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

/// buildArgs runs an arbitrary `zig build` command over the source tree `src`
/// through cmd and returns its CSpawnResult. `args` are the arguments passed
/// after `zig build` (for example ["test"] or ["binaries",
/// "-Draylib_display=headless"]); the fixed --build-file, --prefix, and
/// --cache-dir flags follow (see buildFlags).
.buildArgs = \(ctx: Ctx, src: b.FS, args: (#List String)) linux.CSpawnResult {
    (cmd ctx src (#concat ((#List String) ["/zig/zig", "build"]) (#concat args buildFlags)))
}

/// build runs the `binaries` build step over the source tree `src` for the Zig
/// target triple `target` (see buildArgs) and returns the captured output tree
/// (the install prefix, containing the installed `want` binary). It builds with
/// `ReleaseFast` for a static, self-contained release binary (e.g.
/// `x86_64-linux-musl`). The container's exit code is not checked here: a
/// failed build yields whatever zig wrote before failing, which the caller
/// observes as a missing or partial tree. Use checkExit when a failure must
/// fault the build.
.build = \(ctx: Ctx, src: b.FS, target: String) b.FS {
    res = (buildArgs ctx src ((#List String) [
        "binaries",
        "-Draylib_display=headless",
        (#concat "-Dtarget=" target),
        "-Doptimize=ReleaseFast",
    ]))

    ((res 1) 1)
}

/// zigFailed faults with `av`. It is only reached through an APPLY on a taken
/// #match arm, so an unselected arm cannot panic.
zigFailed = \(av: AnyValue) Unit {
    (#panic av)
}

/// checkExit faults unless `code` is zero. It turns a non-zero `zig build` exit
/// (for example a failing test) into a failed task instead of a silently
/// accepted output tree.
.checkExit = \(code: B8) Unit {
    (#match (#eq code (B8 0)) {
        0 => (#apply zigFailed (#anyValue (String "zig: build exited with a non-zero status"))),
        1 => {},
    })
}

/// run spawns the zig compiler inside a minimal container whose root is the
/// unpacked distribution, wiring stdio to the host and forwarding `args` to
/// the `zig` binary. The container's exit code is returned.
.run = \(ctx: sys.Ctx, args: (#List String)) AnyValue {
    jc   = (b.jobctx ctx)
    zctx = (new jc (b.limits jc) x86_64_linux LATEST)
    tool = (dist zctx)
    res  = (linux.run jc {
        .init    = (linux.initPath "/zig")
        .args    = (#concat ((#List String) ["/zig"]) args)
        .env     = ["PATH=/usr/bin", "HOME=/root"]
        .wd      = "/"
        .mounts  = [
            (linux.mount "/" (linux.overlay (linux.snapshot tool) (linux.tmpfs 10000000))),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/dev" (linux.emptyDir)),
            (linux.mount "/tmp" (linux.emptyDir)),
        ]
        .network = []
        .stdin   = (linux.stdin ctx)
        .stderr  = (linux.stderr ctx)
        .stdout  = (linux.stdout ctx)
    })

    (#anyValue (res 0))
}

StdIO = (#Port Unit Unit)

/// watch runs `zig build --watch` on the build context's working directory
/// inside a container whose root is the pinned Debian base, with the pinned
/// Zig distribution bind mounted at /zig. The directory is bind mounted
/// read-write at /workspace (the "cwd" context port), so edits on the host are
/// seen by zig's watcher and build outputs (.zig-cache, zig-out) land back on
/// the host. stdin, stdout, and stderr are wired to the given ports, so the
/// watch streams to the terminal and Ctrl-C stops it. Returns the container's
/// exit code as a B32.
///
/// Debian supplies a normal userland (glibc, sh, /usr/lib) that the bare Zig
/// tarball lacks. It does not ship a Wayland/X11 dev stack, so the build is
/// configured with `-Drawlib_display=headless` (raylib's software framebuffer
/// platform), which links no display or GL system libraries and lets the
/// project's UI compile. Change that argument to build a displayable binary in
/// a container that has the matching Wayland libraries installed.
.watch = \(ctx: sys.Ctx, stdin: StdIO, stdout: StdIO, stderr: StdIO) B8 {
    jc   = (b.jobctx ctx)
    zctx = (new jc (b.limits jc) x86_64_linux LATEST)
    deb  = (debian.rootfs jc)
    tool = (dist zctx)
    res  = (linux.run jc {
        .init    = (linux.initPath "/zig/zig")
        .args    = ["/zig/zig", "build", "--watch", "-Draylib_display=headless"]
        .env     = [
            "PATH=/usr/bin:/bin",
            "ZIG_EXE=/zig/zig",
            "HOME=/root",
            "XDG_CACHE_HOME=/tmp/zig-cache",
            "TMPDIR=/tmp",
        ]
        .wd      = "/workspace"
        .mounts  = [
            // The root is writable: the snapshot is the read-only lower and a
            // small tmpfs upper takes the container's rootfs writes.
            (linux.mount "/" (linux.overlay (linux.snapshot deb) (linux.tmpfs 10000000))),
            (linux.mount "/zig" (linux.snapshot tool)),
            (linux.mountPort "/workspace" (sys.ctxPort ctx "cwd")),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/dev" (linux.emptyDir)),
            (linux.mountPort "/dev/null" (sys.ctxPort ctx "devnull")),
            (linux.mount "/tmp" (linux.emptyDir)),
        ]
        .network = []
        .stdin   = {.attach = stdin}
        .stderr  = {.port = stderr}
        .stdout  = {.port = stdout}
    })

    (res 0)
}
