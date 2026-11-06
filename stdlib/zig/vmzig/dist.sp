//! dist.sp is vmzig's copy of the Zig toolchain download. It is deliberately
//! self-contained (imports only build) so a package can get a Zig build
//! environment without importing stdlib/lang/zig, which imports stdlib/linux.
//! Moving the pin is an edit to versions.sp.
b = (#import "build")

/// Version is a tagged version of zig and its checksum.
.Version = (#Struct {
	.tag  = String
	.hash = B256
})

/// Platform is an instruction set architecture and operating system pair.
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

/// mirrors are the community mirror base URLs, in the order the download
/// tries them (names only; the tarball name is appended).
mirrors = ((#List String) [
	"https://pkg.hexops.org/zig",
	"https://zigmirror.hryx.net/zig",
	"https://zig.linus.dev/zig",
	"https://zig.squirl.dev/zig",
	"https://zig.mirror.mschae23.de/zig",
	"https://ziglang.freetls.fastly.net",
	"https://zig.tilok.dev",
	"https://zig-mirror.tsimnet.eu/zig",
	"https://zig.karearl.com/zig",
	"https://pkg.earth/zig",
	"https://fs.liujiacai.net/zigbuilds",
	"https://zigmirror.com",
	"https://zig.chainsafe.dev",
	"https://zig.savalione.com",
	"https://zig.bcr.ist/zig",
	"https://zig.vortan.dev/zig",
])

mkurl = \(mirror: String, file: String) String {
	(#concat (#concat mirror "/") file)
}

/// mkurls builds the per-mirror tarball URLs.
mkurls = \(filename: String) (#List String) {
	(#map mirrors \(mirror: String) String {
		(mkurl mirror filename)
	})
}

/// dist downloads the Zig distribution pinned by `platform`/`version` through
/// the download executor and re-roots it so the toolchain sits at the tree
/// root (e.g. "zig-x86_64-linux-0.17.0" becomes the root). The archive is
/// xz-compressed; the toolchain is self-contained, so this tree is all a guest
/// needs to run zig.
.dist = \(jc: b.JobCtx, platform: Platform, version: Version) b.FS {
	archive = (b.downloadTree jc {
		.urls        = (mkurls (tarballName platform version))
		.hash        = version.hash
		.algo        = b.HashAlgo.SHA256
		.format      = b.ArchiveFormat.TAR
		.compression = b.CompressionFormat.XZ
	})

	(b.pickRoot jc archive (topDir platform version))
}
