b = (#import "build")

/// dist.sp fetches the pinned QEMU distribution. Unlike the zig and go
/// toolchains, QEMU ships no prebuilt Linux binaries: qemu.org publishes only
/// source tarballs, and the project's own download page points Linux users at
/// their distribution's packages. The pinned artifact is therefore the
/// official source release, verified against its sha256 and re-rooted at its
/// top-level directory ("qemu-<version>") so a build container can mount it
/// at /src. Compiling it into a runnable VMM is deliberately left to a later
/// step; this package only pins and fetches the distribution.

/// Version is a tagged QEMU release and the sha256 of its source tarball. The
/// hash pins one version; dist verifies every fetched byte against it. Moving
/// the pin is an edit to versions.sp: define a new Version there and point
/// LATEST at it, or pass the Version to new directly.
.Version = (#Struct {
	.tag  = String
	.hash = B256
})

/// LATEST is the latest QEMU release tracked by this module.
.LATEST = v11_1_2

/// Platform is an instruction set architecture and operating system pair. The
/// source distribution itself is platform-independent; the platform selects
/// the host a later build targets and keeps this package's Ctx shaped like
/// the other toolchain packages.
.Platform = (#Struct {
	.arch = String
	.os   = String
})

/// x86_64_linux is the platform the pinned distribution targets.
.x86_64_linux = (Platform {
	.arch = "x86_64"
	.os   = "linux"
})

/// tarballName is the source archive's file name for `ver`, e.g.
/// "qemu-11.1.2.tar.xz".
tarballName = \(ver: Version) String {
	(#flatten (#list ["qemu-", ver.tag, ".tar.xz"]))
}

/// topDir is the directory the source tarball unpacks into, e.g.
/// "qemu-11.1.2".
topDir = \(ver: Version) String {
	(#flatten (#list ["qemu-", ver.tag]))
}

/// mirrors are the download bases, in the order the download tries them. The
/// tarball is served at {mirror}/{tarballName}.
mirrors = ((#List String) ["https://download.qemu.org"])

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

/// dist downloads the QEMU source distribution pinned by `ctx.version`
/// through the download executor, expands it into a wantfs tree, then re-roots
/// it so its top-level directory (e.g. "qemu-11.1.2") becomes the container
/// root. The archive is xz-compressed, so downloadTree is told to decompress
/// it before unpacking the tar. Each mirror is tried in order until the
/// tarball's sha256 matches the pinned hash. Mount the result at /src for a
/// later build.
.dist = \(ctx: Ctx) b.FS {
	archive = (b.downloadTree ctx.jc {
		.urls        = (mkurls (tarballName ctx.version))
		.hash        = ctx.version.hash
		.algo        = b.HashAlgo.SHA256
		.format      = b.ArchiveFormat.TAR
		.compression = b.CompressionFormat.XZ
	})

	(b.pickRoot ctx.jc archive (topDir ctx.version))
}
