b = (#import "build")

/// pages.sp deploys a static site to a Cloudflare Pages project through the
/// Pages Direct Upload API. It is part of the cloudflare package: `Ctx` and
/// `new` live in cloudflare.sp. The deployment's account id and API token come
/// from the credentials map behind the context's secrets port
/// (cloudflare.accountKey and cloudflare.tokenKey); they never appear in a
/// task. An empty branch deploys to the project's production branch, so the
/// site goes live on the project's custom domains; any other branch creates a
/// preview deployment.

/// DeployOpts groups the Pages deployment information: the existing project
/// to deploy to, the branch to deploy as ("" for the project's production
/// branch), and a commit message ("" for none).
.DeployOpts = (#Struct {
    .project        = String
    .branch         = String
    .commit_message = String
})

/// DeployTask is the upload.cloudflare_pages_deploy op's input: the project,
/// the branch, the commit message, the asset tree, and the credential port.
/// The field order mirrors the host's cloudflare.PagesDeployTask, which
/// unwraps it.
.DeployTask = (#Struct {
    .project        = String
    .branch         = String
    .commit_message = String
    .assets         = b.FS
    .secrets        = (#Port Unit Unit)
})

/// mkDeployTask builds an op task from the Cloudflare context and the
/// deployment options.
mkDeployTask = \(ctx: Ctx, opts: DeployOpts, assets: b.FS) DeployTask {
    {.project = opts.project .branch = opts.branch .commit_message = opts.commit_message .assets = assets .secrets = ctx.secrets}
}

/// Deployment is a created deployment. `environment` is "production" when the
/// branch was the project's production branch (or empty), "preview"
/// otherwise; `url` is the deployment-specific URL to review before promoting
/// a preview in the Cloudflare dashboard.
.Deployment = (#Struct {
    .id           = String
    .url          = String
    .environment  = String
    .short_id     = String
    .project_name = String
})

/// deployPreview uploads `assets` to the existing project in `opts` and
/// creates a deployment on `opts.branch`: empty deploys to the project's
/// production branch, any other branch creates a preview. The deployment
/// becomes visible at its own URL and, for a preview, as the branch alias.
.deployPreview = \(ctx: Ctx, opts: DeployOpts, assets: b.FS) Deployment {
    task = (mkDeployTask ctx opts assets)

    (#unwrapAnyValue Deployment (b.await ctx.jobs (b.spawn ctx.jobs (b.limits ctx.jobs) (b.SmallString "upload.cloudflare_pages_deploy") (#anyValue task))))
}
