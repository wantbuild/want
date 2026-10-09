b = (#import "build")

/// cloudflare.sp is the Cloudflare package: the general context every
/// Cloudflare operation takes, plus the API and credential conventions. It
/// currently covers only the Pages static-site product; Workers, R2, DNS,
/// and the rest of Cloudflare's offerings are out of scope.
///
/// The Pages operations live in this package's pages module
/// (cloudflare/pages.sp); they share this namespace.

/// Ctx is the Cloudflare context: the credentials every Cloudflare operation
/// uses, plus the build's job port. It performs no API call; build it once
/// with `new`.
.Ctx = (#Struct {
    .jobs    = b.JobCtx
    .secrets = (#Port Unit Unit)
})

/// new binds the file's granted secrets port and job port into a Ctx.
/// `secrets` is the capability granted to the file by the WANT's .secrets: a
/// --secrets map carrying the credentials. A --secret port holds raw bytes
/// with nowhere to carry an account id, so Pages operations reject it.
.new = \(jc: b.JobCtx, secrets: (#Port Unit Unit)) Ctx {
    {.jobs = jc .secrets = secrets}
}

/// apiBase is the public Cloudflare API v4 base URL, including the client/v4
/// path component. The Pages deploy op targets it unless a test points the io
/// executor at a mock.
.apiBase = "https://api.cloudflare.com/client/v4"

/// accountKey is the secrets-map key holding the ID of the account that owns
/// the Pages project. A --secrets map supplies it as an export:
///
///   .CLOUDFLARE_ACCOUNT_ID = "..."
///
/// The Pages deploy op reads it from the credentials port; it never appears in
/// a task or a build context.
.accountKey = "CLOUDFLARE_ACCOUNT_ID"

/// tokenKey is the secrets-map key holding a Cloudflare API token with Pages
/// write access. A --secrets map supplies it as an export:
///
///   .CLOUDFLARE_API_TOKEN = "..."
///
/// The Pages deploy op reads it from the credentials port alongside accountKey.
.tokenKey = "CLOUDFLARE_API_TOKEN"
