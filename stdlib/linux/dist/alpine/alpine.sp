build = (#import "build")

/// alpine.sp pins the Alpine minirootfs the build containers run on and
/// encapsulates expanding it into a wantfs tree, so callers never spell out
/// the release URL or checksum.
///
/// The minirootfs is a small musl userland: the busybox shell and its applets,
/// the musl loader, and the base /etc and /lib skeleton. It is enough to run
/// statically or dynamically linked tools that only need a shell, and is much
/// smaller than a full distribution image.
///
/// Moving the pin is an edit to this file: update `version`, `arch`, `hash`,
/// and `url` together.

/// version is the pinned Alpine release.
.version = "3.23.4"

/// arch is the CPU architecture the minirootfs is built for.
.arch = "x86_64"

/// hash is the sha256 of the minirootfs tarball for `version`/`arch`.
hash = (B256 @85498865362aa7ebececa0d725a2f2e4db7ac4e4b2850b8df21645afa0d03ee3)

/// url is the tarball's download URL.
url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-minirootfs-3.23.4-x86_64.tar.gz"

/// rootfs expands the pinned minirootfs tarball into a wantfs tree. The
/// archive is gzip-compressed, so download.tree is told to decompress it
/// before unpacking the tar.
.rootfs = \(jc: build.JobCtx) build.FS {
    (build.downloadTree jc {
        .urls        = [url]
        .hash        = hash
        .algo        = "sha256"
        .format      = build.ArchiveFormat.tar
        .compression = build.CompressionFormat.gzip
    })
}

/// fileAt pulls a single file out of the minirootfs.
.fileAt = \(jc: build.JobCtx, path: String) build.FS {
    (build.fileAt jc (rootfs jc) path)
}
