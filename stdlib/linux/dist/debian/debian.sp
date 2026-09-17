(#import "build")
(#import "docker")

/// debian.sp pins the Debian base image the build containers run on and
/// encapsulates pulling and unpacking it, so callers never spell out the
/// registry URL, repository, or digest.
///
/// The image is a plain Debian base: it provides a normal userland (`sh`,
/// `dpkg`, `apt`, glibc, `/usr/lib`) but no build dependencies. Callers that
/// need extra libraries are expected to layer them on top.
///
/// Moving the pin is an edit to this file: update `digest` together with the
/// registry/repo below.

/// digest is the sha256 of the image manifest (the image id) for
/// library/debian (bookworm).
(#def digest \{} B256 { @5ae3c39ebd15e229dcedd5cee596b2497182493d41ff162e824ba13fc1b2b867 })

/// image pulls the pinned Debian image through the download executor,
/// returning it as a read-only OCI layout FS.
(#def image \{ctx : build.Ctx} build.FS {
    (docker.pull ctx {
        url  : "https://registry-1.docker.io/v2/",
        repo : "library/debian",
        algo : "sha256",
        hash : (digest),
    })
})

/// rootfs materializes the image's root filesystem as a wantfs tree by
/// unpacking the OCI layout inside a throwaway container.
(#def rootfs \{ctx : build.Ctx} build.FS {
    (docker.rootfs ctx (image ctx))
})

/// fileAt pulls a single file out of the image's rootfs.
(#def fileAt \{ctx : build.Ctx, path : String} build.FS {
    (build.fileAt ctx (rootfs ctx) path)
})
