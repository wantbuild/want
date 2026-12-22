b     = (#import "build")
zig   = (#import "lang/zig")
spore = (#import "core:spore")

/// github.sp is the GitHub package: the general context every GitHub
/// operation takes, plus the API and credential conventions. It currently
/// covers only release asset upload; issues, pull requests, and the rest of
/// GitHub's API are out of scope.
///
/// The release upload runs as a dnu usermode guest (see release.sp): the spore
/// side embeds this package and the dnu sources, builds the guest with the
/// pinned Zig toolchain, and runs it with an fs mount (the request and assets)
/// and an http mount.

/// Ctx is the GitHub context: the build's job port and the HTTP capability
/// the guest's requests travel through. Credentials are not part of the
/// context: the granted HTTPClient resolves them into headers host-side, so
/// the token never enters the guest or a task. Build it once with `new`.
.Ctx = (#Struct {
	.jobs = b.JobCtx
	.http = (#Port Unit Unit)
})

/// new binds the file's granted HTTP client and job port into a Ctx.
.new = \(jc: b.JobCtx, http: (#Port Unit Unit)) Ctx {
	{.jobs = jc .http = http}
}

/// apiBase is the public GitHub REST API base URL. The guest's session URL is
/// this base, which the granted HTTP client's allowed prefixes must cover (the
/// release's upload_url is on uploads.github.com, so a client that uploads
/// assets grants both).
.apiBase = "https://api.github.com"

/// tokenKey is the conventional name for the GitHub token the `--http` client
/// spec carries in its authorization header. The guest never reads it.
///
///   // ~/.config/want/http/github.sp
///   (http.ClientSpec {
///       ...
///       .headers = [{.key = "authorization" .value = "Bearer <token>"}]
///   })
///
///   want build --publish --http github:@github
.tokenKey = "GITHUB_TOKEN"

/// embedEnts turns an `#embedFiles` listing into fsAssemble entries rooted at
/// `prefix`, so the embedded package and dnu sources land at the paths their
/// relative imports and build file expect.
embedEnts = \(jc: b.JobCtx, files: spore.Files, prefix: String) (#List b.AssembleEnt) {
	(#map files \(path: String, contents: String) b.AssembleEnt {
		(b.ent (#concat prefix path) (b.file jc contents 0o100644))
	})
}

/// guestTree assembles the package plus the os/dnu, mach, and os/faayn sources
/// from the embedded stdlib into one tree. The guest's build.zig sits at
/// com/github/build.zig, so its `../../os/dnu` paths resolve inside this tree.
guestTree = \(jc: b.JobCtx) b.FS {
	ents = (#concat
		(embedEnts jc (#embedFiles "want:com/github") "com/github/")
		(#concat
			(embedEnts jc (#embedFiles "want:os/dnu") "os/dnu/")
			(#concat
				(embedEnts jc (#embedFiles "want:mach") "mach/")
				(embedEnts jc (#embedFiles "want:os/faayn") "os/faayn/"))))

	(b.fsAssemble jc ents)
}

/// buildGuest builds bin/github from the embedded tree with the pinned Zig
/// toolchain and returns the installed ELF. The build file is addressed from
/// the tree root; the build needs no package directory or network.
.buildGuest = \(jc: b.JobCtx) b.FS {
	zigctx = (zig.new jc (b.budget jc) zig.x86_64_linux zig.LATEST)
	tree   = (guestTree jc)
	res    = (zig.cmd zigctx tree [
		"/zig/zig"
		"build"
		"--build-file" "com/github/build.zig"
		"--prefix" "/out"
		"--cache-dir" "/cache/local"
	])
	_ = (zig.checkExit (res 0))

	(b.fileAt jc ((res 1) 1) "bin/github")
}
