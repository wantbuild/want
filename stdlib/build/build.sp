/// Ctx is the build context: a Struct handed to every build task. A build is
/// hermetic, so the context carries only the build's job port (`jobs`, used to
/// spawn sub-jobs) and the target's filtered `input` tree — no host streams,
/// working directory, or devices. By convention the jobs port comes first,
/// matching download.DownloadCtx. The jobs port and its operators live in
/// this package's job module (build/job.sp).
.Ctx = (#Struct {
    .jobs  = JobCtx
    .input = FS
})

/// withInput returns the context with its `input` field rebound to fs: the
/// build's captured output tree becomes the next build's input tree.
.withInput = \(ctx: Ctx, fs: FS) Ctx {
    {.jobs = ctx.jobs .input = fs}
}

/// SinkCtx is the context handed to a unit wantfile's .sink proc: the job port
/// it uses to spawn child jobs, the FS the .do proc produced, and the internet
/// capability port it may grant network-capable child jobs. The field order
/// mirrors build.SinkCtx.
.SinkCtx = (#Struct {
    .jobs     = JobCtx
    .input    = FS
    .internet = (#Port Unit Unit)
})
