b = (#import "build")

/// pages.sp deploys a static site to a Cloudflare Pages project through the
/// Pages Direct Upload API. It is part of the cloudflare package: `Ctx` and
/// `new` live in cloudflare.sp. A deploy from here is always a *preview*
/// deployment: the op refuses the project's production branch, so making a
/// deployment live stays an explicit step in the Cloudflare dashboard.

/// DeployOpts groups the Pages deployment information: the existing project
/// to deploy to, its account, the preview branch, and a commit message ("" for
/// none).
.DeployOpts = (#Struct {
    .account        = String
    .project        = String
    .branch         = String
    .commit_message = String
})

/// DeployTask is the upload.cloudflare_pages_deploy op's input: the account
/// and project, the preview branch, the commit message, the asset tree, and
/// the credential port. The field order mirrors the host's
/// cloudflare.PagesDeployTask, which unwraps it.
.DeployTask = (#Struct {
    .account        = String
    .project        = String
    .branch         = String
    .commit_message = String
    .assets         = b.FS
    .secrets        = (#Port Unit Unit)
})

/// mkDeployTask builds an op task from the Cloudflare context and the
/// deployment options.
mkDeployTask = \(ctx: Ctx, opts: DeployOpts, assets: b.FS) DeployTask {
    {.account = opts.account .project = opts.project .branch = opts.branch .commit_message = opts.commit_message .assets = assets .secrets = ctx.secrets}
}

/// Deployment is a created deployment. `environment` is always "preview", and
/// `url` is the deployment-specific URL to review before promoting it in the
/// Cloudflare dashboard.
.Deployment = (#Struct {
    .id           = String
    .url          = String
    .environment  = String
    .short_id     = String
    .project_name = String
})

/// deployPreview uploads `assets` to the existing project in `opts` and
/// creates a preview deployment on `opts.branch`. The branch is required and
/// must not be the project's production branch. The deployment becomes
/// visible at its own URL and as the branch alias, and is promoted to
/// production from the dashboard.
.deployPreview = \(ctx: Ctx, opts: DeployOpts, assets: b.FS) Deployment {
    task = (mkDeployTask ctx opts assets)

    (#unwrapAnyValue Deployment (b.await ctx.jobs (b.spawn ctx.jobs (b.limits ctx.jobs) (b.SmallString "upload.cloudflare_pages_deploy") (#anyValue task))))
}
