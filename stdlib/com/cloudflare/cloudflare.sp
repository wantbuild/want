b     = (#import "build")
zig   = (#import "lang/zig")
spore = (#import "core:spore")

/// cloudflare.sp is the Cloudflare package: the general context every
/// Cloudflare operation takes, plus the API and credential conventions. It
/// currently covers only the Pages static-site product; Workers, R2, DNS, and
/// the rest of Cloudflare's offerings are out of scope.
///
/// The Pages deploy runs as a dnu usermode guest (see pages.sp): the spore side
/// embeds this package and the dnu sources, builds the guest with the pinned
/// Zig toolchain, and runs it with an fs mount (the request and assets) and an
/// http mount.

/// Ctx is the Cloudflare context: the build's job port and the HTTP capability
/// the guest's requests travel through. Credentials are resolved by the granted
/// HTTPClient; the account id is a host-resolved `{CLOUDFLARE_ACCOUNT_ID}`
/// placeholder, so neither enters the guest.
.Ctx = (#Struct {
	.jobs = b.JobCtx
	.http = (#Port Unit Unit)
})

/// new binds the file's granted HTTP client and job port into a Ctx.
.new = \(jc: b.JobCtx, http: (#Port Unit Unit)) Ctx {
	{.jobs = jc .http = http}
}

/// apiBase is the public Cloudflare API v4 base URL.
.apiBase = "https://api.cloudflare.com/client/v4"

/// accountKey is the URL placeholder the `--http` client's parameters replace:
/// the URL and allowed prefix write `{CLOUDFLARE_ACCOUNT_ID}`, and the
/// parameter's name is the bare `CLOUDFLARE_ACCOUNT_ID`. The account id is in
/// the spec, not in the guest.
///
/// The Pages API uses account-scoped URLs for upload-token and deployments
/// (with the API token header) and accountless `/pages/assets/...` URLs for the
/// asset calls (with the upload JWT), so a ClientSpec must allow both:
///   https://api.cloudflare.com/client/v4/accounts/{CLOUDFLARE_ACCOUNT_ID}/
///   https://api.cloudflare.com/client/v4/pages/assets/
.accountKey = "CLOUDFLARE_ACCOUNT_ID"

/// tokenKey is the conventional name for the API token the `--http` client
/// spec carries in its authorization header. The guest never reads it.
.tokenKey = "CLOUDFLARE_API_TOKEN"

/// embedEnts turns an `#embedFiles` listing into fsAssemble entries rooted at
/// `prefix`.
embedEnts = \(jc: b.JobCtx, files: spore.Files, prefix: String) (#List b.AssembleEnt) {
	(#map files \(path: String, contents: String) b.AssembleEnt {
		(b.ent (#concat prefix path) (b.file jc contents 0o100644))
	})
}

/// guestTree assembles this package plus os/dnu, mach, and os/faayn into one tree,
/// so the guest build file's `../../os/dnu` paths resolve.
guestTree = \(jc: b.JobCtx) b.FS {
	ents = (#concat
		(embedEnts jc (#embedFiles "want:com/cloudflare") "com/cloudflare/")
		(#concat
			(embedEnts jc (#embedFiles "want:os/dnu") "os/dnu/")
			(#concat
				(embedEnts jc (#embedFiles "want:mach") "mach/")
				(embedEnts jc (#embedFiles "want:os/faayn") "os/faayn/"))))

	(b.fsAssemble jc ents)
}

/// buildGuest builds bin/cloudflare from the embedded tree with the pinned Zig
/// toolchain and returns the installed ELF.
.buildGuest = \(jc: b.JobCtx) b.FS {
	zigctx = (zig.new jc (b.budget jc) zig.x86_64_linux zig.LATEST)
	tree   = (guestTree jc)
	res    = (zig.cmd zigctx tree [
		"/zig/zig"
		"build"
		"--build-file" "com/cloudflare/build.zig"
		"--prefix" "/out"
		"--cache-dir" "/cache/local"
	])
	_ = (zig.checkExit (res 0))

	(b.fileAt jc ((res 1) 1) "bin/cloudflare")
}
