ns = (#import "ns")

/// DownloadCtx is the context handed to a download.checked callback: the job
/// port it uses to spawn network-capable child jobs, and the internet
/// capability port it may grant them. By convention the jobs port comes first,
/// matching build.Ctx; the field order mirrors download.DownloadCtx.
.DownloadCtx = (#Struct {
    .jobs     = JobCtx
    .internet = (#Port Unit Unit)
})

/// FileTask is the input to the download.file operator: a set of URLs to try
/// in order, the content-address hash the downloaded bytes must match, and
/// the hash algorithm. The field order mirrors download.FileTask.
.FileTask = (#Struct {
    .urls = (#List String)
    .hash = B256
    .algo = String
})

/// downloadFile fetches a file from one of `task.urls` (verified against
/// `task.hash`) and returns it as an FS. The task is sent as an annotated
/// Struct so the host can address its fields by name.
.downloadFile = \(jc: JobCtx, task: FileTask) FS {
    (#unwrapAnyValue FS (await jc (spawn jc "download.file" (#anyValue task))))
}

/// ArchiveFormat names the archive container download.tree expands. The names
/// mirror the host's download.ArchiveFormat enum (zip = 0, tar = 1); values
/// are their positional indices. An Enum serializes as its base value, so it
/// is a single bit here.
.ArchiveFormat = (#enum 1 {zip, tar})

/// TreeTask is the input to the download.tree operator: a set of URLs to try
/// in order, the content-address hash the downloaded bytes must match, the
/// hash algorithm, and the archive format. The field order mirrors
/// download.TreeTask.
.TreeTask = (#Struct {
    .urls   = (#List String)
    .hash   = B256
    .algo   = String
    .format = ArchiveFormat
})

/// downloadTree fetches an archive from one of the URLs (verified against
/// the hash), expands it into a wantfs tree, and returns the resulting FS.
.downloadTree = \(jc: JobCtx, task: TreeTask) FS {
    (#unwrapAnyValue FS (await jc (spawn jc "download.tree" (#anyValue task))))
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
    (#unwrapAnyValue FS (await jc (spawn jc "download.oci_image" (#anyValue task))))
}
