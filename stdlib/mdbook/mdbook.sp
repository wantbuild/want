b      = (#import "build")
linux  = (#import "linux")
alpine = (#import "linux/dist/alpine")

/// mdbook.sp pins the mdbook release used to render books and encapsulates
/// running it inside a container, so callers only supply the book source and
/// its configuration.
///
/// The environment and the input are deliberately separate snapshot mounts:
/// the Alpine rootfs and the mdbook distribution are constant, so the linux
/// executor materializes each once and reuses it (keyed by the snapshot's
/// content hash), while the book source is the only snapshot that changes
/// between builds.
///
/// Moving the pin is an edit to this file: update `version`, `hash`, and
/// `url` together.

/// version is the pinned mdbook release.
.version = "0.4.43"

/// hash is the sha256 of the x86_64-linux musl tarball for `version`.
hash = (B256 @3058914071a6f22dbd1b8ea734a96d8e86489743ae0bc8d6bbd9e923f191b038)

/// url is the pinned release tarball. The tarball contains the `mdbook` binary
/// at its root, so the expanded tree can be mounted directly.
url = "https://github.com/rust-lang/mdBook/releases/download/v0.4.43/mdbook-v0.4.43-x86_64-unknown-linux-musl.tar.gz"

/// tool downloads and expands the pinned mdbook distribution. The result is a
/// tree whose root entry `mdbook` is the static musl binary.
.tool = \(jc: b.JobCtx) b.FS {
	(b.downloadTree jc {
		.urls        = [url]
		.hash        = hash
		.algo        = b.HashAlgo.SHA256
		.format      = b.ArchiveFormat.TAR
		.compression = b.CompressionFormat.GZIP
	})
}

/// script assembles the book and renders it. IFS= (empty) disables field
/// splitting so the multi-line $BOOK_TOML and $BOOK_SUMMARY are written
/// verbatim; set -f disables globbing for those expansions too (it is applied
/// only after the /src/*.md copy needs globbing). The script is a raw
/// backtick string, so the newlines and backslashes are literal.
script = (String `set -e
IFS=
mkdir -p /tmp/book/src
cp /src/*.md /tmp/book/src/
set -f
printf '%s' $BOOK_TOML > /tmp/book/book.toml
printf '%s' $BOOK_SUMMARY > /tmp/book/src/SUMMARY.md
/opt/mdbook/mdbook build /tmp/book -d /output
`)

/// mdbookFailed faults with `av`. It is only reached through an APPLY on a
/// taken #match arm, so an unselected arm cannot panic.
mdbookFailed = \(av: AnyValue) Unit {
	(#panic av)
}

/// checkExit faults unless `code` is zero.
checkExit = \(code: B8) Unit {
	(#match (#eq code (B8 0)) {
		0 => (#apply mdbookFailed (#anyValue (String "mdbook: exited with a non-zero status"))),
		1 => {},
	})
}

/// buildWith is build under an explicit ceiling: rendering a book is a
/// short-lived single-process step, so a caller can hand it less than the
/// whole build. See build.
.buildWith = \(jc: b.JobCtx, budget: b.Cost, src: b.FS, book_toml: String, summary: String) b.FS {
	rootfs = (alpine.rootfs jc)
	toolfs = (tool jc)
	res    = (linux.amd64_cspawn jc budget {
		.init    = (linux.initPath "/bin/sh")
		.args    = ["sh", "-c", script]
		.env     = ["PATH=/bin:/usr/bin", "HOME=/tmp", (#concat "BOOK_TOML=" book_toml), (#concat "BOOK_SUMMARY=" summary)]
		.wd      = "/"
		.mounts  = [
			(linux.mount "/" (linux.overlay (linux.snapshot rootfs) (linux.tmpfs 10000000))),
			(linux.mount "/opt/mdbook" (linux.snapshot toolfs)),
			(linux.mount "/src" (linux.snapshot src)),
			(linux.mount "/output" (linux.output)),
			(linux.mount "/tmp" (linux.tmpfs 4294967295)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/dev" (linux.emptyDir)),
			(linux.mount "/dev/null" (linux.devNull)),
		]
		.network = []
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})
	site   = ((res 1) 1)
	_ = (checkExit (res 0))
	_ = (b.fileAt jc site "index.html")

	site
}

/// build renders the markdown in `src` into a static site and returns it.
/// `book_toml` becomes the book's book.toml and `summary` becomes
/// src/SUMMARY.md. The Alpine rootfs and the mdbook tool are mounted from
/// constant snapshots; `src` is the only per-build snapshot. The build faults
/// if mdbook exits non-zero or does not produce index.html.
.build = \(jc: b.JobCtx, src: b.FS, book_toml: String, summary: String) b.FS {
	(buildWith jc (b.budget jc) src book_toml summary)
}
