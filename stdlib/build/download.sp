ns = (#import "core:ns")

/// DownloadCtx is the context handed to a download.checked callback: the job
/// port it uses to spawn network-capable child jobs, and the internet
/// capability port it may grant them. By convention the jobs port comes first,
/// matching build.Ctx; the field order mirrors download.DownloadCtx.
.DownloadCtx = (#Struct {
    .jobs     = JobCtx
    .internet = (#Port Unit Unit)
})

/// CheckedTask is the input to the download.checked operator: a callback Proc,
/// the opaque input handed to it alongside the DownloadCtx, and the checksum
/// the callback's returned FS must fingerprint to. The callback input is
/// `(#Product DownloadCtx AnyValue)`; recover the opaque input with
/// `#unwrapAnyValue`. The field order mirrors download.CheckedTask.
.CheckedTask = (#Struct {
    .fs    = (#Proc (#Product DownloadCtx AnyValue) FS)
    .input = AnyValue
    .hash  = B256
})

/// downloadChecked runs `task.fs` with a fresh internet capability in its
/// DownloadCtx and returns the filesystem it produces, verified against
/// `task.hash`. On a checksum mismatch the job faults with a Failure naming
/// the actual checksum, so the caller can update the pinned value.
.downloadChecked = \(jc: JobCtx, task: CheckedTask) FS {
    (#unwrapAnyValue FS (await jc (spawn jc (limits jc) (SmallString "download.checked") (#anyValue task))))
}

/// CompressionFormat names the compression applied to a downloaded payload.
/// The names mirror the host's download.CompressionFormat enum (none = 0,
/// gzip = 1, xz = 2, zstd = 3); values are their positional indices, and
/// `none` is an uncompressed payload. An Enum serializes as its base value in
/// the declared width, so it is two bits here.
.CompressionFormat = (#enum 2 {none, gzip, xz, zstd})

/// DownloadFileTask is the input to the download.file operator: a set of URLs
/// to try in order, the content-address hash the downloaded bytes must match,
/// the hash algorithm, and the compression the downloaded payload is in. The
/// field order mirrors download.FileTask.
.DownloadFileTask = (#Struct {
    .urls        = (#List String)
    .hash        = B256
    .algo        = String
    .compression = CompressionFormat
})

/// downloadFile fetches a file from one of `task.urls` (verified against
/// `task.hash`) and returns it as an FS. The task is sent as an annotated
/// Struct so the host can address its fields by name.
.downloadFile = \(jc: JobCtx, task: DownloadFileTask) FS {
    (#unwrapAnyValue FS (await jc (spawn jc (limits jc) (SmallString "download.file") (#anyValue task))))
}

/// ArchiveFormat names the archive container download.tree expands. The names
/// mirror the host's download.ArchiveFormat enum (zip = 0, tar = 1, deb = 2);
/// values are their positional indices. A deb is a Debian binary package (an
/// ar archive around data.tar.*). An Enum serializes as its base value in the
/// declared width, so it is two bits here.
.ArchiveFormat = (#enum 2 {zip, tar, deb})

/// TreeTask is the input to the download.tree operator: a set of URLs to try
/// in order, the content-address hash the downloaded bytes must match, the
/// hash algorithm, the archive format, and the compression applied to the
/// archive payload (the outer archive for tar and zip, the data.tar member for
/// deb). The field order mirrors download.TreeTask.
.TreeTask = (#Struct {
    .urls        = (#List String)
    .hash        = B256
    .algo        = String
    .format      = ArchiveFormat
    .compression = CompressionFormat
})

/// downloadTree fetches an archive from one of the URLs (verified against
/// the hash), expands it into a wantfs tree, and returns the resulting FS.
.downloadTree = \(jc: JobCtx, task: TreeTask) FS {
    (#unwrapAnyValue FS (await jc (spawn jc (limits jc) (SmallString "download.tree") (#anyValue task))))
}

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
