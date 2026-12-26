build  = (#import "build")
podman = (#import "os/linux/podman")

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
/// rblaine95/debian (bookworm), the byte-identical GHCR mirror
/// (ghcr.io/rblaine95/debian) of Docker Hub's library/debian:bookworm: the
/// digest is upstream's amd64 manifest digest, unchanged by the mirror.
digest = \() B256 {@5ae3c39ebd15e229dcedd5cee596b2497182493d41ff162e824ba13fc1b2b867}

/// image pulls the pinned Debian image through the download executor,
/// returning it as a read-only OCI layout FS.
image = \(jc: build.JobCtx) build.FS {
	(podman.pull jc {
		.url  = "https://ghcr.io/v2/"
		.repo = "rblaine95/debian"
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

/// caDebURL and caDebHash pin the Debian ca-certificates package whose Mozilla
/// roots caRoots returns. The Debian base image ships no CA bundle, so a
/// container that verifies TLS (e.g. Zig fetching git+https dependencies) must
/// be given a trust store. download.tree fetches the .deb over the host's
/// network and verifies it against caDebHash before unpacking, so the roots
/// are content-addressed. Moving the pin is an edit here: update the URL and
/// hash together (bookworm's current ca-certificates).
caDebURL  = (String "https://deb.debian.org/debian/pool/main/c/ca-certificates/ca-certificates_20230311+deb12u1_all.deb")
caDebHash = (B256 @0d5f444f594e48c1e16a41d8fc628a09b24c658916a1274025c2330f2a802bed)

/// caRootsDir is the directory inside the ca-certificates package holding the
/// Mozilla trust anchors, one PEM certificate per file.
caRootsDir = (String "usr/share/ca-certificates/mozilla")

/// caRoots returns the Mozilla CA roots from the pinned ca-certificates package
/// (see caDebURL) as a wantfs tree of PEM files. The package's data.tar member
/// is xz-compressed (bookworm's dpkg default), so download.tree is told to
/// decompress it before unpacking. Mount the result at /etc/ssl/certs in a
/// container to give TLS clients a trust store: Zig scans that directory and
/// loads every certificate it finds.
.caRoots = \(jc: build.JobCtx) build.FS {
	pkg = (build.downloadTree jc {
		.urls        = ((#List String) [caDebURL])
		.hash        = caDebHash
		.algo        = build.HashAlgo.SHA256
		.format      = build.ArchiveFormat.DEB
		.compression = build.CompressionFormat.XZ
	})

	(build.pickRoot jc pkg caRootsDir)
}
