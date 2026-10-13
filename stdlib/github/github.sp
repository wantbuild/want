b = (#import "build")

/// github.sp is the GitHub package: the general context every GitHub
/// operation takes, plus the API and credential conventions. It currently
/// covers only release asset upload; issues, pull requests, and the rest of
/// GitHub's API are out of scope.
///
/// The release operations live in this package's release module
/// (github/release.sp); they share this namespace.

/// Ctx is the GitHub context: the credentials every GitHub operation uses,
/// plus the build's job port. It performs no API call; build it once with
/// `new`.
.Ctx = (#Struct {
    .jobs    = b.JobCtx
    .secrets = (#Port Unit Unit)
})

/// new binds the file's granted secrets port and job port into a Ctx.
/// `secrets` is the capability granted to the file by the WANT's .secrets: a
/// --secrets map carrying the credentials. A --secret port holds raw bytes
/// with nowhere to carry the map, so release operations reject it.
.new = \(jc: b.JobCtx, secrets: (#Port Unit Unit)) Ctx {
    {.jobs = jc .secrets = secrets}
}

/// apiBase is the public GitHub REST API base URL. The release upload op
/// targets it unless a test points the io executor at a mock.
.apiBase = "https://api.github.com"

/// tokenKey is the secrets-map key holding a token with write access to the
/// repository's releases (contents: write). The preferred way to supply it is
/// a spore file passed to --secrets:
///
///   // ~/.config/want/github.sp
///   .GITHUB_TOKEN = "..."
///
///   want build --publish --secrets github:~/.config/want/github.sp
///
/// The release upload op reads it from the credentials port; it never appears
/// in a task or a build context.
.tokenKey = "GITHUB_TOKEN"
