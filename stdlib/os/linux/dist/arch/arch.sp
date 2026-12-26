build  = (#import "build")
podman = (#import "os/linux/podman")

/// arch.sp pins the official Arch Linux container image the packaging
/// containers run on and encapsulates pulling and unpacking it, so callers
/// never spell out the registry URL, repository, or digest.
///
/// The image is Arch's base userland (bash, pacman, libarchive's bsdtar,
/// gzip, coreutils) as published by the Arch Linux team.  The packager runs
/// it to assemble .pkg.tar.zst files exactly the way makepkg does, so the
/// output is what Arch itself produces.
///
/// Moving the pin is an edit to this file: update `version` together with
/// `digest`.

/// version is the pinned image build (org.opencontainers.image.version).
.version = "20261012.0.610122"

/// digest is the sha256 of the image manifest (the image id) for
/// ghcr.io/archlinux/archlinux, the official containerd image built from
/// gitlab.archlinux.org/archlinux/archlinux-docker.
digest = \() B256 {@86092797e32aa19d3f45a831b2873cf557c21c5280e9d197ca7a43c8ea79bcd3}

/// image pulls the pinned image through the download executor, returning it
/// as a read-only OCI layout FS.
image = \(jc: build.JobCtx) build.FS {
	(podman.pull jc {
		.url  = "https://ghcr.io/v2/"
		.repo = "archlinux/archlinux"
		.algo = "sha256"
		.hash = (digest)
	})
}

/// rootfs materializes the image's root filesystem as a wantfs tree by
/// unpacking the OCI layout inside a throwaway container.
.rootfs = \(jc: build.JobCtx) build.FS {
	(podman.rootfs jc (image jc))
}

/// rootfsWith is rootfs under an explicit ceiling, so a smoke that budget
/// itself does not hand the rootfs unpack the whole machine.
.rootfsWith = \(jc: build.JobCtx, budget: build.Cost) build.FS {
	(podman.rootfsWith jc budget (image jc))
}

/// fileAt pulls a single file out of the image's rootfs.
.fileAt = \(jc: build.JobCtx, path: String) build.FS {
	(build.fileAt jc (rootfs jc) path)
}
