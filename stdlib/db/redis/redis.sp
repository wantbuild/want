build  = (#import "build")
podman = (#import "os/linux/podman")

/// redis.sp pins the Redis server image used by container tests and
/// encapsulates pulling it, so callers never spell out the registry URL,
/// repository, or digest.
///
/// Moving the pin is an edit to this file: update `digest` together with the
/// registry/repo below.

/// digest is the sha256 of the x86_64 image manifest (the image id) for
/// docker.io/library/redis:7.4-alpine. podman.pull does not filter a
/// multi-arch index by architecture, so pin the per-arch manifest digest
/// rather than the tag's index digest (7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe).
digest = \() B256 {@e4ee3e03ce8f75471f40937a7c6b2b0e500390b6812fcdf5cb32c01295ded446}

/// image pulls the pinned Redis image through the download executor,
/// returning it as a read-only OCI layout FS.
.image = \(jc: build.JobCtx) build.FS {
	(podman.pull jc {
		.url  = "https://registry-1.docker.io/v2/"
		.repo = "library/redis"
		.algo = "sha256"
		.hash = (digest)
	})
}

/// rootfs materializes the image's root filesystem as a wantfs tree by
/// unpacking the OCI layout inside a throwaway container.
.rootfs = \(jc: build.JobCtx) build.FS {
	(podman.rootfs jc (image jc))
}

/// fileAt pulls a single file out of the image's rootfs.
.fileAt = \(jc: build.JobCtx, path: String) build.FS {
	(build.fileAt jc (rootfs jc) path)
}
