std    = (#import "build")
linux  = (#import "linux")
debian = (#import "linux/dist/debian")
ns     = (#import "std:ns")
sys    = (#import "sys")

/// latest fetches the pinned Zig distribution tracked by mirrors.sp through
/// the download executor and expands it into a wantfs tree. The archive is
/// xz-compressed, so `download.tree` detects the container by magic bytes and
/// decompresses it before unpacking the tar. The mirror URLs are built by
/// mirrors.sp's `urls` proc, which maps "/" ++ tarballName over the mirror
/// bases; each mirror is tried in order until the tarball's sha256 matches the
/// pinned hash.
latest = \(jc: std.JobCtx) std.FS {
    (std.downloadTree jc {
        .urls   = (urls)
        .hash   = hash
        .algo   = "sha256"
        .format = tar
    })
}

/// rootfs re-roots the downloaded distribution so its top-level directory
/// (e.g. "zig-x86_64-linux-0.17.0-dev.2131+d08989840") becomes the container
/// root. The zig toolchain is fully self-contained (a statically-linked `zig`
/// binary plus its bundled lib/), so this re-rooted tree is all a container
/// needs to run zig.
.rootfs = \(jc: std.JobCtx, dist: std.FS) std.FS {
    (std.pickRoot jc dist topDir)
}

/// pkgFetchScript runs the dependency fetch. A Debian userland supplies `sh`
/// (the pinned Zig distribution has no shell). `zig build --fetch` downloads
/// the packages declared by build.zig.zon into /out; Zig verifies the
/// git+https dependency URLs against the CA roots mounted at /etc/ssl/certs
/// (the Debian base image ships none; see debian.caRoots). The container's /etc
/// comes from the writable rootfs overlay, so writing resolv.conf there gives
/// the container a resolver (the network proxy forwards the UDP query to the
/// real resolver). The single quotes inside are literal shell quoting (the
/// spore string is delimited by double quotes).
pkgFetchScript = (String "echo 'nameserver 1.1.1.1' > /etc/resolv.conf; mkdir -p /out; exec /zig/zig build --fetch --pkg-dir /out")

/// fetchPkgs is the download.checked callback behind pkg: it takes the
/// callback context (jobs + internet) and the opaque src (the module's source
/// tree, including build.zig, build.zig.zon, and vendor/ so path-dependencies
/// resolve), and runs `zig build --fetch` in a network-enabled Debian
/// container with the pinned Zig distribution at /zig. The pinned
/// ca-certificates roots are mounted at /etc/ssl/certs so the fetch can verify
/// the git+https dependencies. The fetched package directory is captured from
/// the /out mount and returned. It is a capture-free Proc so the download
/// executor can apply it directly.
fetchPkgs = \(dc: std.DownloadCtx, pin: AnyValue) std.FS {
    jc    = dc.jobs
    src   = (#unwrapAnyValue std.FS pin)
    deb   = (debian.rootfs jc)
    roots = (debian.caRoots jc)
    dist  = (latest jc)
    tool  = (rootfs jc dist)
    res   = (linux.run jc {
        .init    = (linux.initPath "/bin/sh")
        .args    = ["/bin/sh", "-c", pkgFetchScript]
        .env     = [
            "HOME=/tmp",
            "TMPDIR=/tmp",
            "ZIG_LOCAL_PKG_DIR=/out",
            "ZIG_LOCAL_CACHE_DIR=/tmp/zig-cache",
            "ZIG_GLOBAL_CACHE_DIR=/tmp/zig-global",
        ]
        .wd      = "/src"
        .mounts  = [
            (linux.mount "/" (linux.snapshot deb)),
            (linux.mount "/etc/ssl/certs" (linux.snapshot roots)),
            (linux.mount "/zig" (linux.snapshot tool)),
            (linux.mount "/src" (linux.snapshot src)),
            (linux.mount "/out" (linux.output)),
            (linux.mount "/tmp" (linux.tmpfs 4294967295)),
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

/// pkg fetches the Zig dependencies declared by the source tree `src` (whose
/// root holds a build.zig.zon) and returns the resulting zig-pkg directory as
/// a build.FS. The fetch runs in a network-enabled container and its result is
/// audited by download.checked against `hash`: on a checksum mismatch the
/// build faults with a Failure naming the actual checksum, which should be
/// pasted back into the caller's pin.
.pkg = \(jc: std.JobCtx, src: std.FS, hash: B256) std.FS {
    (std.downloadChecked jc {
        .fs    = fetchPkgs
        .input = (#anyValue src)
        .hash  = hash
    })
}

/// build runs the `binaries` build step over the source tree `src` in a
/// container and returns the captured output tree (the installed release
/// binary, e.g. want_amd64-linux). The container root is the pinned Zig
/// distribution; the source is mounted at /src, the fetched package directory
/// `pkgfs` (see pkg) is mounted at /src/zig-pkg (the value ZIG_LOCAL_PKG_DIR
/// names), the install prefix /out is an output-capture mount (its contents
/// come back as the result's first output), and /tmp holds the caches. The
/// container's exit code is not checked here: a failed build yields whatever
/// zig wrote before failing, which the caller observes as a missing or partial
/// tree.
.build = \(jc: std.JobCtx, src: std.FS, pkgfs: std.FS) std.FS {
    dist = (latest jc)
    tool = (rootfs jc dist)
    res  = (linux.run jc {
        .init    = (linux.initPath "/zig")
        .args    = [
            "/zig",
            "build",
            "binaries",
            "--build-file",
            "/src/build.zig",
            "--prefix",
            "/out",
            "--cache-dir",
            "/tmp/zig-cache",
            "-Draylib_display=headless",
        ]
        .env     = [
            "PATH=/usr/bin:/bin",
            "ZIG_EXE=/zig",
            "HOME=/tmp",
            "TMPDIR=/tmp",
            "XDG_CACHE_HOME=/tmp/cache",
            "ZIG_GLOBAL_CACHE_DIR=/tmp/zig-global",
            "ZIG_LOCAL_PKG_DIR=/src/zig-pkg",
        ]
        .wd      = "/src"
        .mounts  = [
            (linux.mount "/" (linux.snapshot tool)),
            (linux.mount "/src" (linux.snapshot src)),
            (linux.mount "/src/zig-pkg" (linux.snapshot pkgfs)),
            (linux.mount "/out" (linux.output)),
            (linux.mount "/tmp" (linux.tmpfs 4294967295)),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/dev" (linux.emptyDir)),
            (linux.mount "/dev/null" (linux.devNull)),
        ]
        .network = []
        .stdin   = (linux.stdinNull)
        .stderr  = (linux.outputLog)
        .stdout  = (linux.outputLog)
    })

    ((res 1) 1)
}

/// run spawns the zig compiler inside a minimal container whose root is the
/// unpacked distribution, wiring stdio to the host and forwarding `args` to
/// the `zig` binary. The container's exit code is returned.
.run = \(ctx: sys.Ctx, args: (#List String)) AnyValue {
    jc   = (std.jobctx ctx)
    dist = (latest jc)
    tool = (rootfs jc dist)
    res  = (linux.run jc {
        .init    = (linux.initPath "/zig")
        .args    = (#concat ((#List String) ["/zig"]) args)
        .env     = ["PATH=/usr/bin", "HOME=/root"]
        .wd      = "/"
        .mounts  = [
            (linux.mount "/" (linux.snapshot tool)),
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
    jc   = (std.jobctx ctx)
    deb  = (debian.rootfs jc)
    dist = (latest jc)
    tool = (rootfs jc dist)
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
            (linux.mount "/" (linux.snapshot deb)),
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
