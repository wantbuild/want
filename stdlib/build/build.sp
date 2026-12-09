ns   = (#import "core:ns")
http = (#import "http")

/// Ctx is the build context: a Struct handed to every build task. A build is
/// hermetic, so the context carries only the build's job port (`jobs`, used to
/// spawn sub-jobs), the target's filtered `input` tree, the `secrets` granted
/// to the target's planning file (empty unless the build publishes), and the
/// build's `metadata` namespace — no host streams, working directory, or
/// devices. The metadata namespace is empty for a workspace build and carries
/// a "git" GitInfo entry for `build-git`. By convention the jobs port comes
/// first, matching download.DownloadCtx. The jobs port and its operators live
/// in this package's job module (build/job.sp).
.Ctx = (#Struct {
	.jobs     = JobCtx
	.input    = FS
	.secrets  = (#List (#Port Unit Unit))
	.metadata = ns.NS
})

/// withInput returns the context with its `input` field rebound to fs: the
/// build's captured output tree becomes the next build's input tree.
.withInput = \(ctx: Ctx, fs: FS) Ctx {
	{.jobs = ctx.jobs .input = fs .secrets = ctx.secrets .metadata = ctx.metadata}
}

/// GitInfo describes the Git revision a `build-git` build was sourced from,
/// bound in the context's metadata namespace under the key "git". It mirrors
/// want's models.GitInfo: the field order must match. A sha1 object ID
/// occupies the low 160 bits of commit_id (the trailing 12 bytes are zero);
/// a sha256 ID fills all 32. initial_ref is the revision argument build-git
/// was invoked with, after the default is applied ("HEAD" when omitted).
.GitInfo = (#Struct {
	.commit_id   = B256
	.refs        = (#List String)
	.tags        = (#List String)
	.initial_ref = String
})

/// SinkCtx is the context handed to a unit wantfile's .sink proc: the job port
/// it uses to spawn child jobs, the FS the .do proc produced, the internet
/// capability port it may grant network-capable child jobs, the host-pinned
/// HTTP ports it may request through (`http`, one per allowed base URL), the
/// `secrets` granted to the unit file (empty unless the build publishes), and
/// the build's metadata namespace. The field order mirrors build.SinkCtx.
.SinkCtx = (#Struct {
	.jobs     = JobCtx
	.input    = FS
	.internet = (#Port Unit Unit)
	.http     = http.Clients
	.secrets  = (#List (#Port Unit Unit))
	.metadata = ns.NS
})
