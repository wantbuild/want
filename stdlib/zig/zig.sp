std    = (#import "build")
linux  = (#import "linux")
debian = (#import "linux/dist/debian")
ns     = (#import "ns")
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

/// build runs `zig build` over the source tree `src` in a container and
/// returns the captured output tree. The container root is the pinned Zig
/// distribution; the source is mounted at /src, the install prefix /out is
/// an output-capture mount (its contents come back as the result's first
/// output), and /tmp holds the caches. The container's exit code is not
/// checked here: a failed build yields whatever zig wrote before failing,
/// which the caller observes as a missing or partial tree.
.build = \(jc: std.JobCtx, src: std.FS) std.FS {
    dist = (latest jc)
    tool = (rootfs jc dist)
    res  = (linux.run jc {
        .init    = (linux.initPath "/zig")
        .args    = [
            "/zig",
            "build",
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
