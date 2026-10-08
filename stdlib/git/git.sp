b = (#import "build")

/// git.sp pins a static build of git (darkvertex/static-git) and expands it
/// into a wantfs tree, so a container can be given a git binary without a
/// distribution package manager or network. The binaries are statically
/// linked (static-pie), so they run on any x86_64 userland; the archive is
/// flat, with `git` and its sibling binaries at the root.
///
/// Moving the pin is an edit to this file: update `version`, `hash`, and
/// `url` together.

/// version is the pinned git release.
.version = "2.55.0"

/// hash is the sha256 of the x86_64-linux static tarball for `version`.
hash = (B256 @8c34e40809b9ec271db4b344953f73c9c3a2c3de022be308d567adeee6eb770e)

/// url is the pinned release tarball.
url = "https://github.com/darkvertex/static-git/releases/download/2.55.0/git-binaries.linux-64bit.tar.gz"

/// tool downloads and expands the pinned static git distribution, returning a
/// tree whose root holds `git` (plus git-shell/git-upload-pack/... siblings).
/// Mount it at a directory on PATH, e.g. /git, and set GIT_TEMPLATE_DIR to an
/// existing directory to silence git's missing-templates warning.
.tool = \(jc: b.JobCtx) b.FS {
    (b.downloadTree jc {
        .urls        = [url]
        .hash        = hash
        .algo        = "sha256"
        .format      = b.ArchiveFormat.tar
        .compression = b.CompressionFormat.gzip
    })
}
