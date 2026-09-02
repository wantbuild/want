(import "build")
(import "linux")

/// imageURL builds a canonical image reference "path:tag@digest" from a
/// registry path, the release tag and the pinned digest.
(def imageURL \{path : String, tag : String, digest : String} String {
    (concat (concat (concat (concat path ":") tag) "@") digest)
})

/// pull downloads the OCI image at ref (a canonical "path:tag@digest" string
/// from imageURL) through the download executor, returning the image as a
/// read-only OCI layout FS.
(def pull \{ctx : build.Ctx, ref : String} build.FS {
    (build.spawn ctx "download.oci_image_ref" ref)
})

/// umoci downloads the pinned umoci release binary through the download
/// executor, returning it as a flat single-file FS (the executable at the
/// root, the shape linux.cspawn's init wants).
(def umoci \{ctx : build.Ctx} build.FS {
    (build.spawn ctx "download.file"
        (#typed (Product {urls : (List String), hash : (Ref Opaque), algo : String}) {
            urls : ["https://github.com/opencontainers/umoci/releases/download/v0.6.0/umoci.linux.amd64"],
            hash : @b51c267ec394499e42c6fde47f240b7b7dba57ea49df0b5acd304378b82a3b71,
            algo : "sha256",
        }))
})

/// rootfs materializes the root filesystem of a pulled image by unpacking its
/// OCI layout inside a fresh container: umoci unpacks /image:latest into the
/// writable /out mount, which is captured back as a wantfs tree.
(def rootfs \{ctx : build.Ctx, img : build.FS} build.FS {
    (let {umi : (umoci ctx)}
        (let {res : (linux.run ctx (#typed linux.CSpec {
            init   : umi,
            args   : ["umoci", "unpack", "--rootless", "--image", "/image:latest", "/out"],
            env    : ["PATH=/usr/bin"],
            wd     : "/",
            mounts : [(linux.mount "/image" (linux.snapshot img)),
                      (linux.mount "/out" (linux.output)),
                      (linux.mount "/proc" (linux.procfs))],
            stdin  : (linux.stdinClosed),
            stdout : (linux.outputLog),
            stderr : (linux.outputLog),
        }))}
            (listslot (field res 1) 0)))
})

/// fileAtPath picks a single file out of a pulled image's root, returning it
/// as a flat single-file FS.
(def fileAtPath \{ctx : build.Ctx, img : build.FS, path : String} build.FS {
    (build.fileAt ctx img path)
})
