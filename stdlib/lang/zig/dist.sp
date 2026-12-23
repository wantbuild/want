b = (#import "build")

/// LATEST is the latest version of zig
.LATEST = v0_17_0

/// STABLE is the latest stable version of zig
.STABLE = v0_17_0

/// Version is a tagged version of zig and it's checksum
.Version = (#Struct {
	.tag  = String
	.hash = B256
})

/// Platform is an instruction set architecture and operating system pair
.Platform = (#Struct {
	.arch = String
	.os   = String
})

/// x86_64_linux is the platform the pinned distributions target.
.x86_64_linux = (Platform {
	.arch = "x86_64"
	.os   = "linux"
})

/// tarballName is the archive's file name, shared by every mirror.
tarballName = \(platform: Platform, ver: Version) String {
	(#flatten (#list ["zig-", platform.arch, "-", platform.os, "-", ver.tag, ".tar.xz"]))
}

/// topDir is the directory the tarball unpacks into.
topDir = \(platform: Platform, ver: Version) String {
	(#flatten (#list ["zig-", platform.arch, "-", platform.os, "-", ver.tag]))
}

/// downloadBase is Zig's official release download root. Released tarballs
/// live at {downloadBase}/{tag}/{tarballName}. Unlike the community mirror
/// list, which churns as volunteer mirrors appear and disappear, the official
/// versioned release path is stable, so it is the only source pinned here.
downloadBase = (String "https://ziglang.org/download")

/// downloadUrl is the official release tarball URL for `platform` and `ver`.
downloadUrl = \(platform: Platform, ver: Version) String {
	(#flatten (#list [downloadBase, "/", ver.tag, "/", (tarballName platform ver)]))
}

/// dist downloads the Zig distribution pinned by `ctx` (ctx.platform and
/// ctx.version) through the download executor, expands it into a wantfs tree,
/// then re-roots it so its top-level directory (e.g.
/// "zig-x86_64-linux-0.17.0") becomes the container root.
/// The archive is xz-compressed, so `download.tree` is told to decompress it
/// before unpacking the tar. The tarball's sha256 is verified against the
/// pinned hash. The zig toolchain is fully
/// self-contained (a statically-linked `zig` binary plus its bundled lib/), so
/// this re-rooted tree is all a container needs to run zig.
.dist = \(ctx: Ctx) b.FS {
	archive = (b.downloadTree ctx.jc {
		.urls        = [(downloadUrl ctx.platform ctx.version)]
		.hash        = ctx.version.hash
		.algo        = b.HashAlgo.SHA256
		.format      = b.ArchiveFormat.TAR
		.compression = b.CompressionFormat.XZ
	})

	(b.pickRoot ctx.jc archive (topDir ctx.platform ctx.version))
}
