(import "build")
(import "linux")

/// download fetches the pinned Zig distribution tarball through the download
/// executor and expands it into a wantfs tree. The archive is xz-compressed,
/// so `download.tree` detects the container by magic bytes and decompresses it
/// before unpacking the tar.
(def download \{ctx : build.Ctx} build.FS {
    (build.downloadTree ctx (#typed build.TreeTask {
        urls   : ["https://ziglang.org/download/0.14.1/zig-x86_64-linux-0.14.1.tar.xz"],
        hash   : @24aeeec8af16c381934a6cd7d95c807a8cb2cf7df9fa40d359aa884195c4716c,
        algo   : "sha256",
        format : (typed Bit 1),
    }))
})

/// rootfs re-roots the downloaded distribution so its top-level directory
/// (e.g. "zig-x86_64-linux-0.14.1") becomes the container root. The zig
/// toolchain is fully self-contained (a statically-linked `zig` binary plus
/// its bundled lib/), so this re-rooted tree is all a container needs to run
/// zig.
(def rootfs \{ctx : build.Ctx, dist : build.FS} build.FS {
    (build.pick ctx dist "zig-x86_64-linux-0.14.1")
})

/// run spawns the zig compiler inside a minimal container whose root is the
/// unpacked distribution, wiring stdio to the host and forwarding `args` to
/// the `zig` binary. The container's exit code is returned.
(def run \{ctx : build.Ctx, args : (List String)} AnyValue {
    (let dist (download ctx))
    (let root (rootfs ctx dist))
    (let res (linux.run ctx (#typed linux.CSpec {
        init   : (build.fileAt ctx root "/zig"),
        args   : (concat (typed (List String) ["/zig"]) args),
        env    : ["PATH=/usr/bin", "HOME=/root"],
        wd     : "/",
        mounts : [
            (linux.mount "/" (linux.snapshot root)),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/dev" (linux.emptyDir)),
            (linux.mount "/tmp" (linux.emptyDir)),
        ],
        stdin  : (linux.stdin ctx),
        stderr : (linux.stderr ctx),
        stdout : (linux.stdout ctx),
    })))
    (field res 0)
})