b      = (#import "build")
linux  = (#import "linux")
debian = (#import "linux/dist/debian")
sys    = (#import "sys")

/// toolchain fetches the pinned Go distribution through the download executor
/// and expands it into a wantfs tree. The archive is a gzip-compressed tar, so
/// download.tree detects the container by magic bytes and decompresses it
/// before unpacking the tar.
toolchain = \(jc: b.JobCtx) b.FS {
    (b.downloadTree jc {
        .urls   = (urls)
        .hash   = hash
        .algo   = "sha256"
        .format = tar
    })
}

/// rootfs re-roots the downloaded distribution so its top-level directory
/// ("go") becomes the container root. The toolchain is self-contained (the
/// `go` binary plus its bundled GOROOT), so this re-rooted tree is all the
/// container needs at /usr/local/go.
rootfs = \(jc: b.JobCtx, dist: b.FS) b.FS {
    (b.pick jc dist topDir)
}

/// spawn runs one command in a minimal container: a Debian userland at /, the
/// pinned toolchain at /usr/local/go, modfs at /src, modcache at /go/pkg/mod,
/// and a writable output mount at /out. The container has no network; module
/// fetches are disabled (GOPROXY=off) and the Go toolchain is pinned
/// (GOTOOLCHAIN=local) so a build can only use the caller-provided module
/// cache or a vendor directory. The single captured output tree is returned in
/// the CSpawnResult.
spawn = \(ctx: sys.Ctx, modfs: b.FS, modcache: b.FS, goos: String, goarch: String, init_path: String, args: (#List String)) linux.CSpawnResult {
    jc   = (b.jobctx ctx)
    deb  = (debian.rootfs jc)
    tool = (rootfs jc (toolchain jc))

    (linux.run jc {
        .init    = (linux.initPath init_path)
        .args    = args
        .env     = [
            "PATH=/usr/local/go/bin:/usr/bin:/bin",
            "GOROOT=/usr/local/go",
            "GOPATH=/go",
            "GOMODCACHE=/go/pkg/mod",
            "GOCACHE=/tmp/gocache",
            "GOTOOLCHAIN=local",
            "GOPROXY=off",
            "CGO_ENABLED=0",
            "HOME=/tmp",
            (#concat "GOOS=" goos),
            (#concat "GOARCH=" goarch),
        ]
        .wd      = "/src"
        .mounts  = [
            (linux.mount "/" (linux.overlay (linux.snapshot deb) (linux.tmpfs 10000000))),
            (linux.mount "/usr/local/go" (linux.snapshot tool)),
            (linux.mount "/src" (linux.snapshot modfs)),
            // Go writes lock files into the module cache, so it needs a
            // writable upper over the read-only cache snapshot.
            (linux.mount "/go/pkg/mod" (linux.overlay (linux.snapshot modcache) (linux.tmpfs 10000000))),
            (linux.mount "/out" (linux.output)),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/dev" (linux.emptyDir)),
            (linux.mountPort "/dev/null" (sys.ctxPort ctx "devnull")),
            (linux.mount "/tmp" (linux.emptyDir)),
        ]
        .network = []
        .stdin   = (linux.stdinNull)
        .stdout  = (linux.stdout ctx)
        .stderr  = (linux.stderr ctx)
    })
}

/// build compiles the main package at `entrypoint` (a path within modfs, e.g.
/// "./cmd/foo") into a static executable and returns it at the root of a
/// wantfs tree. `modcache` is always required: pass (b.emptyDir ctx) for a
/// module with no dependencies, or a populated GOMODCACHE. Modules vendored in
/// modfs/vendor are picked up automatically. The pinned toolchain is
/// linux-amd64; because CGO is disabled, pure-Go builds cross-compile to any
/// GOOS/GOARCH.
.build = \(ctx: sys.Ctx, modfs: b.FS, entrypoint: String, modcache: b.FS, goos: String, goarch: String) b.FS {
    res = (spawn ctx modfs modcache goos goarch "/usr/local/go/bin/go"
        ((#List String) ["go", "build", "-trimpath", "-buildvcs=false", "-o", "/out/app", entrypoint]))

    ((res 1) 1)
}

/// test builds and runs the module's tests with `go test ./...` in a single
/// host-arch container. It returns the CSpawnResult: the exit code plus an
/// output tree containing the captured stdout and stderr (as /stdout and
/// /stderr), enumerable with b.ls.
.test = \(ctx: sys.Ctx, modfs: b.FS, modcache: b.FS, goos: String, goarch: String) linux.CSpawnResult {
    (spawn ctx modfs modcache goos goarch "/bin/sh"
        ((#List String) ["sh", "-c", "go test -buildvcs=false ./... > /out/stdout 2> /out/stderr; exit $?"]))
}

/// testBinariesScript compiles one test binary per package into /out, naming
/// each after its package path with '/' replaced by '_'.
testBinariesScript = (String "set -e; for pkg in $(go list ./...); do name=$(printf %s $pkg | tr / _); go test -buildvcs=false -c -o /out/$name.test $pkg; done")

/// testBinaries compiles every package's test binary into the output tree,
/// without running them. Enumerate the resulting binaries with b.ls and run
/// them (in parallel, in separate containers) as the caller sees fit.
.testBinaries = \(ctx: sys.Ctx, modfs: b.FS, modcache: b.FS, goos: String, goarch: String) linux.CSpawnResult {
    (spawn ctx modfs modcache goos goarch "/bin/sh"
        ((#List String) ["sh", "-c", testBinariesScript]))
}
