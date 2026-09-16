/// mirrors.sp pins the Zig distribution the stdlib tracks: the version, the
/// sha256 of its x86_64-linux tarball (verified by download.tree against every
/// fetched byte), the archive's top-level directory, and the community mirror
/// URLs the download tries in order. The urls are the mirrors listed at
/// https://ziglang.org/download/community-mirrors.txt with the tarball's file
/// name appended, so each entry serves the same tarball at
/// {mirror}/{tarball-name}. Moving the pin is an edit to this file: update
/// version, hash, topDir, and urls together.

/// version is the pinned Zig release.
(#def version (#typed String "0.17.0-dev.2131+d08989840"))

/// hash is the sha256 of the x86_64-linux tarball for `version`.
(#def hash (#typed B256 @e603f7b256d78d1f3899e83624b609b5cb04652c3641094892313769551587b0))

/// topDir is the directory the tarball unpacks into.
(#def topDir (#typed String "zig-x86_64-linux-0.17.0-dev.2131+d08989840"))

/// urls are the community mirrors serving the tarball, in the order the
/// download tries them.
(#def urls (#typed (#List String) [
    "https://pkg.hexops.org/zig/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://zigmirror.hryx.net/zig/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://zig.linus.dev/zig/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://zig.squirl.dev/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://zig.mirror.mschae23.de/zig/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://ziglang.freetls.fastly.net/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://zig.tilok.dev/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://zig-mirror.tsimnet.eu/zig/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://zig.karearl.com/zig/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://pkg.earth/zig/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://fs.liujiacai.net/zigbuilds/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://zigmirror.com/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://zig.chainsafe.dev/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://zig.savalione.com/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://zig.bcr.ist/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
    "https://zig.vortan.dev/zig/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz",
] ))
