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
/// the callback's returned FS must match. The checksum is a dirhash/BLAKE3
/// over the filesystem's file names and contents, not the wantfs
/// serialization, so the fingerprint is stable across wantfs format changes.
/// The callback input is `(#Product DownloadCtx AnyValue)`; recover the opaque
/// input with `#unwrap`. The field order mirrors download.CheckedTask.
.CheckedTask = (#Struct {
	.fs    = (#Proc (#Product DownloadCtx AnyValue) FS)
	.input = AnyValue
	.hash  = B256
})

/// downloadChecked runs `task.fs` with a fresh internet capability in its
/// DownloadCtx and returns the filesystem it produces, verified against
/// `task.hash`. On a checksum mismatch the job faults with a Failure naming
/// the actual checksum, so the caller can update the pinned value. The fetch
/// runs under the caller's ceiling; a caller that wants a narrower one passes
/// it to downloadCheckedWith.
.downloadChecked = \(jc: JobCtx, task: CheckedTask) FS {
	(downloadCheckedWith jc (budget jc) task)
}

/// downloadCheckedWith is downloadChecked under an explicit ceiling: the
/// callback runs as a child job with `budget`, so the containers it spawns
/// inherit `budget` instead of the whole machine. A caller that knows the fetch
/// needs less (a serial toolchain smoke) passes a smaller Cost.
.downloadCheckedWith = \(jc: JobCtx, budget: Cost, task: CheckedTask) FS {
	(#unwrap FS (await jc (spawn jc budget (SmallString "download.checked") (#anyValue task))))
}

/// CompressionFormat names the compression applied to a downloaded payload.
/// It mirrors the host's download.CompressionFormat enum: the same names in
/// the same positions (NONE = 0, GZIP = 1, XZ = 2, ZSTD = 3), with NONE an
/// uncompressed payload. The names are part of the enum's content-addressed
/// mark, so the Spore and host spellings must match exactly. An Enum
/// serializes as its base value in the declared width, so it is two bits
/// here.
.CompressionFormat = (#Enum 2 {NONE, GZIP, XZ, ZSTD})

/// HashAlgo names the hash algorithm a task's content-address is computed
/// with. It mirrors the host's download.HashAlgo enum: the same names in the
/// same positions (SHA1 = 0, SHA256 = 1, BLAKE3 = 2). A SHA1 digest occupies
/// the leading 20 bytes of the 32-byte hash with a zero trailing 12. The
/// names are part of the enum's content-addressed mark, so the Spore and host
/// spellings must match exactly.
.HashAlgo = (#Enum 2 {SHA1, SHA256, BLAKE3})

/// DownloadFileTask is the input to the download.file operator: a set of URLs
/// to try in order, the content-address hash the downloaded bytes must match,
/// the hash algorithm the hash is computed with, and the compression the
/// downloaded payload is in. The field order mirrors download.FileTask.
.DownloadFileTask = (#Struct {
	.urls        = (#List String)
	.hash        = B256
	.algo        = HashAlgo
	.compression = CompressionFormat
})

/// downloadFile fetches a file from one of `task.urls` (verified against
/// `task.hash`) and returns it as an FS. The task is sent as an annotated
/// Struct so the host can address its fields by name.
.downloadFile = \(jc: JobCtx, task: DownloadFileTask) FS {
	(#unwrap FS (await jc (spawn jc (budget jc) (SmallString "download.file") (#anyValue task))))
}

/// ArchiveFormat names the archive container download.tree expands. It
/// mirrors the host's download.ArchiveFormat enum: the same names in the
/// same positions (ZIP = 0, TAR = 1, DEB = 2, APK = 3). A DEB is a Debian
/// binary package (an ar archive around data.tar.*); an APK is an Alpine
/// package (concatenated gzip tar segments whose root control metadata is
/// skipped). The names are part of the enum's content-addressed mark, so the
/// Spore and host spellings must match exactly. An Enum serializes as its base
/// value in the declared width, so it is two bits here.
.ArchiveFormat = (#Enum 2 {ZIP, TAR, DEB, APK})

/// TreeTask is the input to the download.tree operator: a set of URLs to try
/// in order, the content-address hash the downloaded bytes must match, the
/// hash algorithm the hash is computed with, the archive format, and the
/// compression applied to the archive payload (the outer archive for TAR and
/// ZIP, the data.tar member for DEB). The field order mirrors
/// download.TreeTask.
.TreeTask = (#Struct {
	.urls        = (#List String)
	.hash        = B256
	.algo        = HashAlgo
	.format      = ArchiveFormat
	.compression = CompressionFormat
})

/// downloadTree fetches an archive from one of the URLs (verified against
/// the hash), expands it into a wantfs tree, and returns the resulting FS.
.downloadTree = \(jc: JobCtx, task: TreeTask) FS {
	(#unwrap FS (await jc (spawn jc (budget jc) (SmallString "download.tree") (#anyValue task))))
}
