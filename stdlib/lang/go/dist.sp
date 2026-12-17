b = (#import "build")

/// Version is a tagged release of the Go toolchain and the sha256 of its
/// distribution tarball. The hash pins one (platform, version) pair, and dist
/// verifies every fetched byte against it; pinning a different platform means
/// pinning that platform's tarball hash. Moving the pin is an edit to this
/// file: update tag and hash together with a matching Platform.
.Version = (#Struct {
	.tag  = String
	.hash = B256
})

/// LATEST is the latest release tracked by this module.
.LATEST = v1_27_5

/// v1_27_5 pins go1.27.5. The hash is for the linux-amd64 tarball, the
/// platform linux_amd64 names.
.v1_27_5 = (Version {
	.tag  = "go1.27.5"
	.hash = @174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91
})

/// v1_27_1 pins go1.27.1, kept for callers that need the older release.
.v1_27_1 = (Version {
	.tag  = "go1.27.1"
	.hash = @63d339f0da5ab53635a56f2490a7984dfe12dfcff22ad749f63edaf590168445
})

/// Platform is an operating system and instruction set architecture pair. It
/// selects the toolchain distribution a Ctx fetches (see dist), and it is also
/// the natural spelling of a build target (see go.withTarget): Go names the
/// pair GOOS/GOARCH.
.Platform = (#Struct {
	.os   = String
	.arch = String
})

/// linux_amd64 is the platform the LATEST pin targets: the linux-amd64
/// toolchain runs in the Debian build containers on amd64 hosts.
.linux_amd64 = (Platform {
	.os   = "linux"
	.arch = "amd64"
})

/// topDir is the directory a Go distribution tarball unpacks into.
topDir = (String "go")

/// tarballName is the distribution archive's file name for `platform` and
/// `ver`, e.g. "go1.27.5.linux-amd64.tar.gz", shared by every mirror.
tarballName = \(platform: Platform, ver: Version) String {
	(#flatten (#list [ver.tag, ".", platform.os, "-", platform.arch, ".tar.gz"]))
}

/// mirrors are the download bases, in the order the download tries them. The
/// tarball is served at {mirror}/{tarballName}.
mirrors = ((#List String) [
	"https://go.dev/dl",
	"https://dl.google.com/go",
])

/// mkurl builds one mirror's URL for `file` by joining the base and "/".
mkurl = \(mirror: String, file: String) String {
	(#concat (#concat mirror "/") file)
}

/// mkurls builds the per-mirror tarball URLs by mapping "/" ++ filename over
/// each mirror base.
.mkurls = \(filename: String) (#List String) {
	(#map mirrors \(mirror: String) String {
		(mkurl mirror filename)
	})
}

/// dist downloads the Go distribution pinned by `ctx` (ctx.platform and
/// ctx.version) through the download executor, expands it into a wantfs tree,
/// then re-roots it so its top-level directory ("go") becomes the container
/// root. The archive is a gzip-compressed tar, so download.tree is told to
/// decompress it before unpacking the tar. Each mirror is tried in order until
/// the tarball's sha256 matches the pinned hash. Mount the result at
/// /usr/local/go: it is the `go` binary plus its bundled GOROOT.
.dist = \(ctx: Ctx) b.FS {
	archive = (b.downloadTree ctx.jc {
		.urls        = (mkurls (tarballName ctx.platform ctx.version))
		.hash        = ctx.version.hash
		.algo        = b.HashAlgo.SHA256
		.format      = b.ArchiveFormat.TAR
		.compression = b.CompressionFormat.GZIP
	})

	(b.pickRoot ctx.jc archive topDir)
}
