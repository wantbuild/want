/// go-version.sp pins the Go toolchain the stdlib tracks: the release, the
/// sha256 of its linux-amd64 tarball (verified by download.tree against every
/// fetched byte), the directory the tarball unpacks into, the tarball's file
/// name, and the download base URLs tried in order. The `urls` proc maps over
/// `mirrors`, appending "/" and `tarballName`, so each entry serves the same
/// tarball at {base}/{tarballName}. Moving the pin is an edit to this file:
/// update version, hash, topDir, and tarballName together.

/// version is the pinned Go release.
.version = "go1.27.1"

/// hash is the sha256 of the linux-amd64 tarball for `version`.
hash = (B256 @63d339f0da5ab53635a56f2490a7984dfe12dfcff22ad749f63edaf590168445)

/// topDir is the directory the tarball unpacks into.
topDir = (String "go")

/// tarballName is the linux-amd64 tarball's file name, shared by every mirror.
tarballName = (String "go1.27.1.linux-amd64.tar.gz")

/// mirrors are the download bases, in the order the download tries them. The
/// tarball is served at {mirror}/{tarballName}.
mirrors = ((#List String) [
    "https://go.dev/dl",
    "https://dl.google.com/go",
])

/// urls builds the per-mirror tarball URLs by mapping "/" ++ tarballName over
/// each mirror base.
urls = \() (#List String) {
    (#map mirrors \(m: String) String {(#concat (#concat m "/") tarballName)})
}
