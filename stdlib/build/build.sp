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
