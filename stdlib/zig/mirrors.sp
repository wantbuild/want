/// mirrors.sp pins the Zig distribution the stdlib tracks: the version, the
/// sha256 of its x86_64-linux tarball (verified by download.tree against every
/// fetched byte), the archive's top-level directory, the tarball's file name,
/// and the community mirror base URLs the download tries in order. The `urls`
/// proc maps over `mirrors`, appending "/" and `tarballName`, so each entry
/// serves the same tarball at {mirror}/{tarballName}. Moving the pin is an edit
/// to this file: update version, hash, topDir, and tarballName together.

/// version is the pinned Zig release.
.version = "0.17.0-dev.2131+d08989840"

/// hash is the sha256 of the x86_64-linux tarball for `version`.
hash = (B256 @e603f7b256d78d1f3899e83624b609b5cb04652c3641094892313769551587b0)

/// topDir is the directory the tarball unpacks into.
topDir = (String "zig-x86_64-linux-0.17.0-dev.2131+d08989840")

/// tarballName is the x86_64-linux tarball's file name, shared by every mirror.
tarballName = (String "zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz")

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

/// urls builds the per-mirror tarball URLs by mapping "/" ++ tarballName over
/// each mirror base. It is a zero-argument proc so the list is built once at
/// run time when the download is assembled.
urls = \() (#List String) {
    (#map mirrors \(m: String) String {
        (mkurl m tarballName)
    })
}
