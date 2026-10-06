b = (#import "build")

/// DlCommitTreeTask is the input to the download.git_commit_tree operator: a
/// repository URL to fetch from and the commit whose tree to import, carried
/// as a B256. A sha1 object ID occupies the leading 20 bytes with the
/// trailing 12 bytes zero; a sha256 ID fills all 32. The field order mirrors
/// download.GitCommitTreeTask.
.DlCommitTreeTask = (#Struct {
    .url    = String
    .commit = B256
})

/// dlCommitTree fetches `task.commit` from the repository at `task.url` (any
/// URL the git binary accepts: https, ssh, file, or a local path) and imports
/// the commit's tree, returning the resulting FS. The repository is fetched
/// shallowly into a bare repository, so only the requested commit's objects
/// are transferred.
.dlCommitTree = \(jc: b.JobCtx, task: DlCommitTreeTask) b.FS {
    (#unwrapAnyValue b.FS (b.await jc (b.spawn jc (b.limits jc) (b.SmallString "download.git_commit_tree") (#anyValue task))))
}
