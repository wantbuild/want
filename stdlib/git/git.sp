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
		.algo        = b.HashAlgo.SHA256
		.format      = b.ArchiveFormat.TAR
		.compression = b.CompressionFormat.GZIP
	})
}

// -- SSH client -------------------------------------------------------------
//
// The static git above uses an external `ssh` for ssh:// remotes (it is not
// built with libssh2), so a usable guest needs an SSH client. Dropbear's
// client is the smallest self-contained option: its only runtime dependencies
// beyond the Alpine minirootfs's musl and zlib are the two small libraries
// pinned below, and everything is a hash-pinned Alpine apk. The four apks are
// overlaid onto the minirootfs; `ssh` is a symlink to `dbclient`, so git's
// default `ssh` lookup finds it.

/// sshBase is the Alpine package directory of the release the minirootfs
/// (os/linux/dist/alpine) pins. The version strings below move with it.
sshBase = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64"

/// apkTree downloads and expands one Alpine .apk into a tree (the data
/// segment; the root control metadata is skipped).
apkTree = \(jc: b.JobCtx, url: String, hash: B256) b.FS {
	(b.downloadTree jc {
		.urls        = [url]
		.hash        = hash
		.algo        = b.HashAlgo.SHA256
		.format      = b.ArchiveFormat.APK
		.compression = b.CompressionFormat.NONE
	})
}

/// ssh returns the guest SSH client tree: Dropbear's `dbclient` and the `ssh`
/// symlink, plus its utmps and skalibs dependencies. Overlay it on the Alpine
/// minirootfs (see stdlib/git/runner.sp) so `ssh` resolves on PATH.
.ssh = \(jc: b.JobCtx) b.FS {
	(b.merge jc [
		(apkTree jc (#concat sshBase "/dropbear-dbclient-2025.88-r1.apk") (B256 @4f3f87285e11db192a616db7af29e62c4cb50081dff9cf93b65fb2deda93f50c)),
		(apkTree jc (#concat sshBase "/dropbear-ssh-2025.88-r1.apk") (B256 @013174cb6f1ba37177926419335ff7ec36e6fd11bab5c2f97beac8ecd0dfdd26)),
		(apkTree jc (#concat sshBase "/utmps-libs-0.1.3.1-r0.apk") (B256 @8fd3aaf2c4cafd744c844eeabaea52d6dbd2b801d568eaadf4392611f48aa65e)),
		(apkTree jc (#concat sshBase "/skalibs-libs-2.14.4.0-r0.apk") (B256 @1f502dd6a2a69609fbecde4bbf1684cfc8aac0130275a9746fcd907f209ec4d7)),
	])
}
