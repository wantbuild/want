b = (#import "build")

/// release.sp uploads a directory of artifacts to an existing GitHub release
/// through the io.push_github_release op. The release is selected by its tag;
/// every top-level file in the asset tree becomes one release asset, and an
/// asset whose name already exists on the release is replaced.

/// UploadOpts groups the release selection: the owner and repository that
/// hold the release, and the tag that names it.
.UploadOpts = (#Struct {
    .owner = String
    .repo  = String
    .tag   = String
})

/// UploadTask is the io.push_github_release op's input: the release selection,
/// the asset tree, and the credential port. The field order mirrors the
/// host's github.ReleaseUploadTask, which unwraps it.
.UploadTask = (#Struct {
    .owner   = String
    .repo    = String
    .tag     = String
    .assets  = b.FS
    .secrets = (#Port Unit Unit)
})

/// mkUploadTask builds an op task from the GitHub context, the release
/// options, and the asset tree.
mkUploadTask = \(ctx: Ctx, opts: UploadOpts, assets: b.FS) UploadTask {
    {.owner = opts.owner .repo = opts.repo .tag = opts.tag .assets = assets .secrets = ctx.secrets}
}

/// Asset is one uploaded release asset, as GitHub reports it.
.Asset = (#Struct {
    .id                   = B64
    .name                 = String
    .size                 = B64
    .content_type         = String
    .browser_download_url = String
})

/// ReleaseUpload is the op's result: the release and the assets it now
/// carries.
.ReleaseUpload = (#Struct {
    .owner      = String
    .repo       = String
    .tag        = String
    .release_id = B64
    .assets     = (#List Asset)
})

/// uploadRelease uploads every top-level file in `assets` as a release asset
/// on the existing release named by `opts`. An asset whose name already
/// exists on the release is deleted and re-uploaded, so a repeat run leaves
/// the release carrying exactly the tree's files.
.uploadRelease = \(ctx: Ctx, opts: UploadOpts, assets: b.FS) ReleaseUpload {
    task = (mkUploadTask ctx opts assets)

    (#unwrapAnyValue ReleaseUpload (b.await ctx.jobs (b.spawn ctx.jobs (b.limits ctx.jobs) (b.SmallString "io.push_github_release") (#anyValue task))))
}
