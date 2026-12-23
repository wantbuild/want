b   = (#import "build")
dnu = (#import "os/dnu")
vm  = (#import "vm")
str = (#import "core:strings")

/// release.sp uploads a directory of artifacts to an existing GitHub release.
/// The release is selected by its tag; every top-level file in the asset tree
/// becomes one release asset, and an asset whose name already exists on the
/// release is replaced.
///
/// The upload runs as the dnu guest in this package: uploadRelease assembles
/// the embedded sources into a tree, builds bin/github with the pinned Zig
/// toolchain, then boots the guest under vm.amd64_u with the assets (and the
/// /request file) on an fs mount and the context's HTTP client on an http
/// mount. A request failure exits the guest non-zero, which fails the VM job
/// and so the build.

/// UploadOpts groups the release selection: the owner and repository that
/// hold the release, and the tag that names it.
.UploadOpts = (#Struct {
	.owner = String
	.repo  = String
	.tag   = String
})

appendLine = \(s: String, line: String) String {
	(str.appendByte (#concat s line) (Byte 10))
}

joinLinesFrom = \(lines: (#List String), i: B32, acc: String) String {
	(#match (#listlen lines) {
		i => acc,
		_ => (#apply self ((#Product (#List String) B32 String) {lines, (#add i 1), (appendLine acc (lines i))})),
	})
}

/// mkRequest is the guest's /request file: the API base, owner, repo, and tag,
/// each on its own line, then one line per asset name. The guest splits on
/// newlines, so no value may contain one.
mkRequest = \(opts: UploadOpts, names: (#List String)) String {
	head = (appendLine (appendLine (appendLine (appendLine "" apiBase) opts.owner) opts.repo) opts.tag)

	(joinLinesFrom names 0 head)
}

/// someHttp is the Some case of the `.http` optional in dnu.Sandbox. `vm.some`
/// is the FS-typed optional, so the port optional needs its own constructor.
someHttp = \(p: (#Port Unit Unit)) (#Sum Unit (#Port Unit Unit)) {
	((#Sum Unit (#Port Unit Unit)) 1: p)
}

/// uploadRelease uploads every top-level file in `assets` as a release asset
/// on the existing release named by `opts`. An asset whose name already
/// exists on the release is deleted and re-uploaded, so a repeat run leaves
/// the release carrying exactly the tree's files. The result is the guest's
/// usermode outcome; its output tree is the writable upper, holding the
/// guest's /result.json (and /error.txt on a failure).
.uploadRelease = \(ctx: Ctx, opts: UploadOpts, assets: b.FS) vm.AMD64UResult {
	jc    = ctx.jobs
	prog  = (buildGuest jc)
	names = (b.ls jc assets "")
	req   = (mkRequest opts names)
	reqfs = (b.fsAssemble jc [(b.ent "request" (b.file jc req 0o100644))])
	lower = (b.merge jc [reqfs (b.place jc assets "assets/")])
	sb    = (dnu.Sandbox {
		.program = prog
		.lower   = (vm.some lower)
		.http    = (someHttp ctx.http)
	})

	(dnu.runAmd64Checked jc (b.budget jc) sb)
}
