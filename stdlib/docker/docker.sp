(import "build")
(import "fs")

/// imageURL builds a canonical image reference "path:tag@digest" from a
/// registry path, the release tag and the pinned digest.
(def imageURL \{path : String, tag : String, digest : String} String {
    (concat (concat (concat (concat path ":") tag) "@") digest)
})

/// pull downloads the OCI image at ref through the download executor,
/// returning the image as a read-only FS.
(def pull \{ctx : build.Ctx, ref : String} FS {
    (build.spawn ctx "download.oci_image" ref)
})

/// rootfs materializes the root filesystem of a pulled image.
(def rootfs \{ctx : build.Ctx, img : FS} FS {
    (build.spawn ctx "docker.unpack" img)
})

/// fileAtPath picks a single file out of a pulled image's root.
(def fileAtPath \{img : FS, path : String} FS {
    (fs.pick img path)
})