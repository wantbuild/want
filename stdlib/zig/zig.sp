(#import "build")
(#import "linux")

/// latest fetches the pinned Zig distribution tracked by mirrors.sp through
/// the download executor and expands it into a wantfs tree. The archive is
/// xz-compressed, so `download.tree` detects the container by magic bytes and
/// decompresses it before unpacking the tar. The mirror URLs are built by
/// mirrors.sp's `urls` proc, which maps "/" ++ tarballName over the mirror
/// bases; each mirror is tried in order until the tarball's sha256 matches the
/// pinned hash.
(#def latest \{ctx : build.Ctx} build.FS {
    (build.downloadTree ctx {
        urls   : (urls),
        hash   : hash,
        algo   : "sha256",
        format : (#typed #Bit 1),
    })
})

/// rootfs re-roots the downloaded distribution so its top-level directory
/// (e.g. "zig-x86_64-linux-0.17.0-dev.2131+d08989840") becomes the container
/// root. The zig toolchain is fully self-contained (a statically-linked `zig`
/// binary plus its bundled lib/), so this re-rooted tree is all a container
/// needs to run zig.
(#def rootfs \{ctx : build.Ctx, dist : build.FS} build.FS {
    (build.pick ctx dist topDir)
})

/// run spawns the zig compiler inside a minimal container whose root is the
/// unpacked distribution, wiring stdio to the host and forwarding `args` to
/// the `zig` binary. The container's exit code is returned.
(#def run \{ctx : build.Ctx, args : (#List String)} AnyValue {
    (#let dist (latest ctx))
    (#let tool (rootfs ctx dist))
    (#let res (linux.run ctx {
        init   : (linux.initPath "/zig"),
        args   : (#concat (#typed (#List String) ["/zig"]) args),
        env    : ["PATH=/usr/bin", "HOME=/root"],
        wd     : "/",
        mounts : [
            (linux.mount "/" (linux.snapshot tool)),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/dev" (linux.emptyDir)),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/dev" (linux.emptyDir)),
            (linux.mount "/tmp" (linux.emptyDir)),
        ],
        stdin  : (linux.stdin ctx),
        stderr : (linux.stderr ctx),
        stdout : (linux.stdout ctx),
    }))
    (#field res 0)
})

/// watch runs `zig build --watch` on the build context's working directory
/// inside a container running the pinned distribution. The directory is bind
/// mounted read-write at /workspace (the "cwd" context port), so edits on the
/// host are seen by zig's watcher and build outputs (.zig-cache, zig-out)
/// land back on the host. stdin, stdout, and stderr are wired to the given
/// ports, so the watch streams to the terminal and Ctrl-C stops it. Returns
/// the container's exit code as a B32.
(#def watch \{ctx : build.Ctx, stdin : (#Port Empty Empty), stdout : (#Port Empty Empty), stderr : (#Port Empty Empty)} B8 {
    (#let dist (latest ctx))
    (#let tool (rootfs ctx dist))
    (#let res (linux.run ctx {
        init   : (linux.initPath "/zig"),
        args   : ["/zig", "build", "--watch"],
        env    : [
            "PATH=/",
            "ZIG_EXE=/zig",
            "HOME=/tmp",
            "XDG_CACHE_HOME=/tmp/zig-cache",
            "TMPDIR=/tmp",
        ],
        wd     : "/workspace",
        mounts : [
            (linux.mount "/" (linux.snapshot tool)),
            (linux.mountPort "/workspace" (build.ctxPort ctx "cwd")),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/dev" (linux.emptyDir)),
            (linux.mountPort "/dev/null" (build.ctxPort ctx "devnull")),
            (linux.mount "/tmp" (linux.emptyDir)),
        ],
        stdin  : {1 : stdin},
        stderr : {2 : stderr},
        stdout : {2 : stdout},
    }))
    (#field res 0)
})
