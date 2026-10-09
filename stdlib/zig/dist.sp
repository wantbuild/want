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

/// mirrors are the community mirror base URLs, in the order the download tries
/// them. These are the mirrors listed at
/// https://ziglang.org/download/community-mirrors.txt with the tarball's file
/// name removed, so the URL for a mirror is {mirror}/{tarballName}.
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

/// mkurls builds the per-mirror tarball URLs by mapping "/" ++ filename over
/// each mirror base.
mkurls = \(filename: String) (#List String) {
    (#map mirrors \(mirror: String) String {
        (mkurl mirror filename)
    })
}

/// dist downloads the Zig distribution pinned by `ctx` (ctx.platform and
/// ctx.version) through the download executor, expands it into a wantfs tree,
/// then re-roots it so its top-level directory (e.g.
/// "zig-x86_64-linux-0.17.0") becomes the container root.
/// The archive is xz-compressed, so `download.tree` is told to decompress it
/// before unpacking the tar. Each mirror is tried in order until the
/// tarball's sha256 matches the pinned hash. The zig toolchain is fully
/// self-contained (a statically-linked `zig` binary plus its bundled lib/), so
/// this re-rooted tree is all a container needs to run zig.
.dist = \(ctx: Ctx) b.FS {
    archive = (b.downloadTree ctx.jc {
        .urls        = (mkurls (tarballName ctx.platform ctx.version))
        .hash        = ctx.version.hash
        .algo        = "sha256"
        .format      = b.ArchiveFormat.tar
        .compression = b.CompressionFormat.xz
    })

    (b.pickRoot ctx.jc archive (topDir ctx.platform ctx.version))
}
