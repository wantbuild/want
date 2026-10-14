/// oci.sp is the OCI package of the build library: the pull and push tasks
/// for container images. Both work on OCI image layouts: index.json,
/// oci-layout, and content-addressed blobs under blobs/ at the root of an FS.
///
/// The pull task was split out of download.sp, which keeps the generic
/// download.file and download.tree tasks.

/// OCIImageTask pulls a container image from a registry and writes it into a
/// wantfs filesystem, returning the resulting root tree. `url` is the
/// registry base URL including its /v2/ API path; `repo` is the repository
/// path. The field order mirrors download.OCIImageTask.
.OCIImageTask = (#Struct {
    .url  = String
    .repo = String
    .algo = String
    .hash = B256
})

/// downloadOciImage pulls the OCI image described by the task and returns it
/// as a read-only OCI layout FS.
.downloadOciImage = \(jc: JobCtx, task: OCIImageTask) FS {
    (#unwrapAnyValue FS (await jc (spawn jc (limits jc) (SmallString "download.oci_image") (#anyValue task))))
}

/// PushOCIImageTask is the input to the io.push_oci_image operator: the
/// registry repository to push to, the tags to attach, the OCI image layout
/// to push, and the credentials port. `url` is the registry base URL
/// including its /v2/ API path; `repo` is the repository path; `image` is a
/// layout (index.json, oci-layout, and blobs/ at its root), the shape
/// downloadOciImage and docker.pull produce. The field order mirrors the
/// host's push_oci_image.PushOCIImageTask, which unwraps it.
.PushOCIImageTask = (#Struct {
    .url     = String
    .repo    = String
    .tags    = (#List String)
    .image   = FS
    .secrets = (#Port Unit Unit)
})

/// PushedOCIImage is the push op's result: the digest of the pushed image
/// (the layout's index.json) and the tags it was attached to.
.PushedOCIImage = (#Struct {
    .digest = String
    .tags   = (#List String)
})

/// pushOciImage pushes the OCI image layout `task.image` to the repository
/// named by `task.url` and `task.repo`, attaching every tag in `task.tags`.
/// The push is idempotent: blobs, manifests, and tags the registry already
/// holds are skipped, so pushing the same layout again performs only
/// existence checks. The registry credentials come from `task.secrets`, a
/// --secrets map carrying usernameKey and passwordKey; they never appear in a
/// task.
.pushOciImage = \(jc: JobCtx, task: PushOCIImageTask) PushedOCIImage {
    (#unwrapAnyValue PushedOCIImage (await jc (spawn jc (limits jc) (SmallString "io.push_oci_image") (#anyValue task))))
}

/// usernameKey is the secrets-map key holding the registry username. A
/// --secrets map supplies it as an export:
///
///   .OCI_USERNAME = "..."
///
/// The push op reads it from the credentials port; it never appears in a
/// task or a build context.
.usernameKey = "OCI_USERNAME"

/// passwordKey is the secrets-map key holding the registry password (or
/// access token) paired with usernameKey. A --secrets map supplies it as an
/// export:
///
///   .OCI_PASSWORD = "..."
///
/// The push op reads it from the credentials port alongside usernameKey.
.passwordKey = "OCI_PASSWORD"
