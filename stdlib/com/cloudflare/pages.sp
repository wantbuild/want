b   = (#import "build")
dnu = (#import "os/dnu")
vm  = (#import "vm")
str = (#import "core:strings")

/// pages.sp deploys a static site to a Cloudflare Pages project through the
/// Pages Direct Upload API. It is part of the cloudflare package: `Ctx` and
/// `new` live in cloudflare.sp. The account id is a host-resolved placeholder
/// and the API token is a host-injected header, so neither enters the guest.
/// An empty branch deploys to the project's production branch, so the site
/// goes live on the project's custom domains; any other branch creates a
/// preview deployment.
///
/// The deploy runs as the dnu guest in this package: deployPreview assembles
/// the embedded sources into a tree, builds bin/cloudflare with the pinned Zig
/// toolchain, then boots the guest under vm.amd64_u with the assets and the
/// /request file on an fs mount and the context's HTTP client on an http
/// mount. An API failure exits the guest non-zero, which fails the VM job.

/// DeployOpts groups the Pages deployment information: the existing project
/// to deploy to, the branch to deploy as ("" for the project's production
/// branch), and a commit message ("" for none).
.DeployOpts = (#Struct {
	.project        = String
	.branch         = String
	.commit_message = String
})

appendLine = \(s: String, line: String) String {
	(str.appendByte (#concat s line) (Byte 10))
}

/// mkRequest is the guest's /request file: the API base, project, branch, and
/// commit message, one per line. The guest splits on newlines.
mkRequest = \(opts: DeployOpts) String {
	(appendLine (appendLine (appendLine (appendLine "" apiBase) opts.project) opts.branch) opts.commit_message)
}

/// someHttp is the Some case of the `.http` optional in dnu.Sandbox.
someHttp = \(p: (#Port Unit Unit)) (#Sum Unit (#Port Unit Unit)) {
	((#Sum Unit (#Port Unit Unit)) 1: p)
}

/// deployPreview uploads `assets` to the existing project in `opts` and
/// creates a deployment on `opts.branch`: empty deploys to the project's
/// production branch, any other branch creates a preview. The result is the
/// guest's usermode outcome; its output tree is the writable upper, holding
/// /result.json (and /error.txt on a failure).
.deployPreview = \(ctx: Ctx, opts: DeployOpts, assets: b.FS) vm.AMD64UResult {
	jc    = ctx.jobs
	prog  = (buildGuest jc)
	req   = (mkRequest opts)
	reqfs = (b.fsAssemble jc [(b.ent "request" (b.file jc req 0o100644))])
	lower = (b.merge jc [reqfs (b.place jc assets "assets/")])
	sb    = (dnu.Sandbox {
		.program = prog
		.lower   = (vm.some lower)
		.http    = (someHttp ctx.http)
	})

	(dnu.runAmd64Checked jc (b.budget jc) sb)
}
