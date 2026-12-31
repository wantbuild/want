b = (#import "build")

/// LATEST is the latest version of odin
.LATEST = v2026_12

/// Version is a tagged Odin release, the name of its release archive, and the
/// sha256 of the x86_64 Linux tarball. Odin names its release tarballs with
/// the release tag, while the directory inside the archive uses the nightly
/// date, so the unpacked root is pinned alongside the tag and hash. Moving the
/// pin is an edit to versions.sp: define a new Version there and point LATEST
/// at it, or pass the Version to new directly.
.Version = (#Struct {
	.tag  = String
	.root = String
	.hash = B256
})

/// Platform is an instruction set architecture and operating system pair.
.Platform = (#Struct {
	.arch = String
	.os   = String
})

/// x86_64_linux is the platform the pinned distributions target. Odin names
/// x86_64 Linux release assets "linux-amd64", while the Platform keeps the
/// canonical architecture name.
.x86_64_linux = (Platform {
	.arch = "x86_64"
	.os   = "linux"
})

/// assetArch spells a Platform the way Odin's release asset names do, e.g.
/// "amd64" for x86_64.
assetArch = \(platform: Platform) String {
	(#match platform.arch {
		"x86_64"  => "amd64",
		"aarch64" => "arm64",
		_         => platform.arch,
	})
}

/// tarballName is the release archive's file name for `platform` and `ver`,
/// e.g. "odin-linux-amd64-dev-2026-12.tar.gz".
tarballName = \(platform: Platform, ver: Version) String {
	(#flatten (#list [
		"odin-",
		platform.os,
		"-",
		(assetArch platform),
		"-",
		ver.tag,
		".tar.gz",
	]))
}

/// downloadBase is Odin's official release download root. Release tarballs
/// live at {downloadBase}/{tag}/{tarballName}.
downloadBase = (String "https://github.com/odin-lang/Odin/releases/download")

/// downloadUrl is the official release tarball URL for `platform` and `ver`.
downloadUrl = \(platform: Platform, ver: Version) String {
	(#flatten (#list [
		downloadBase,
		"/",
		ver.tag,
		"/",
		(tarballName platform ver),
	]))
}

/// dist downloads the Odin distribution pinned by `ctx` (ctx.platform and
/// ctx.version) through the download executor, expands the gzip-compressed
/// tar into a wantfs tree, then re-roots it so the unpacked nightly directory
/// becomes the container root. The tarball's sha256 is verified against the
/// pinned hash. The tree holds the statically linked `odin` compiler together
/// with its bundled base/, core/, vendor/, and shared/ collections; mount it
/// at /odin. Linking a produced executable additionally needs a C compiler,
/// which odin.sp supplies through the pinned Zig toolchain.
.dist = \(ctx: Ctx) b.FS {
	archive = (b.downloadTree ctx.jc {
		.urls        = [(downloadUrl ctx.platform ctx.version)]
		.hash        = ctx.version.hash
		.algo        = b.HashAlgo.SHA256
		.format      = b.ArchiveFormat.TAR
		.compression = b.CompressionFormat.GZIP
	})

	(b.pickRoot ctx.jc archive ctx.version.root)
}
