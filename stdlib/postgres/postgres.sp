build  = (#import "build")
docker = (#import "docker")

/// postgres.sp pins the PostgreSQL server image used by container tests and
/// encapsulates pulling it, so callers never spell out the registry URL,
/// repository, or digest.
///
/// The image sets no USER: its entrypoint starts as root and drops to the
/// `postgres` user (uid/gid 999) with gosu, and it declares
/// VOLUME /var/lib/postgresql/data, so podman chowns the volume to that uid.
/// Running it needs the executor's subordinate-id mapping (or a root caller):
/// see stdlib/podman.
///
/// Moving the pin is an edit to this file: update `digest` together with the
/// registry/repo below.

/// digest is the sha256 of the x86_64 image manifest (the image id) for
/// rblaine95/postgres:16, the byte-identical GHCR mirror
/// (ghcr.io/rblaine95/postgres) of Docker Hub's library/postgres:16: the
/// digest is upstream's amd64 manifest digest, unchanged by the mirror.
/// docker.pull does not filter a multi-arch index by architecture, so pin the
/// per-arch manifest digest rather than the `16` tag's index digest.
digest = \() B256 {@a85daf0dbd5e79586e850e3fe4b21b796799828ad015ce2166aeb98cc24da61c}

/// image pulls the pinned PostgreSQL image through the download executor,
/// returning it as a read-only OCI layout FS.
.image = \(jc: build.JobCtx) build.FS {
    (docker.pull jc {
        .url  = "https://ghcr.io/v2/"
        .repo = "rblaine95/postgres"
        .algo = "sha256"
        .hash = (digest)
    })
}

/// rootfs materializes the image's root filesystem as a wantfs tree by
/// unpacking the OCI layout inside a throwaway container.
.rootfs = \(jc: build.JobCtx) build.FS {
    (docker.rootfs jc (image jc))
}

/// fileAt pulls a single file out of the image's rootfs.
.fileAt = \(jc: build.JobCtx, path: String) build.FS {
    (build.fileAt jc (rootfs jc) path)
}
