(import "ns")

/// FS is the type of a filesystem in want: a wantfs.Root marshalled as a
/// nested Product. The field and tag order mirrors wantfs.Root's mycelium
/// type exactly, so a value produced by a host op (download.oci_image,
/// wantfs.pick, ...) round-trips unchanged through spore.
(def Extent (List Byte))
(def Info (Product B32))
(def Value (Sum Info Extent))
(def MKey (Product String B16 B16 B32))
(def MEntry (Product MKey Value))
(def MIndex (Product (List MEntry) MKey B32 B32))
(def FS (Product MIndex))

/// Ctx is the build context: a namespace of resources handed to every build
/// task. It maps the well-known names "stdin", "stdout", "stderr" and "sys"
/// to the ports a task uses to talk to the host.
(def Ctx ns.NS)

/// Task is a well-defined unit of work handed to the host: the operator name
/// and the operator's input value. The field order mirrors sys.Task.
(def Task (Struct {
    op_name : String,
    input   : AnyValue,
}))

/// mkTask builds the task envelope a spawn sends through the sys port.
(def mkTask \{op : String, input : AnyValue} Task {
    {op_name : op, input : input}
})

/// spawn asks the host to run the operator op on input, marshalling the task
/// through the sys port in the context. The task is UNCRAFTed to its base
/// Product before the port operation: the host unmarshals the plain
/// Product[String, AnyValue] shape.
(def spawn \{ctx : Ctx, op : String, input : AnyValue} AnyValue {
    (let {m: (ns.get ctx "sys")}
        (match (which m) {
            0: (interact (unwrapAnyValue (Port Empty Empty) (field m 0))
                    (uncraft (mkTask op input))),
            1: (interact (unwrapAnyValue (Port Empty Empty) (field m 0))
                    (uncraft (mkTask op input))),
        }))
})

/// ctxPort recovers the raw port token a well-known context entry binds. A
/// context entry is an AnyValue wrapping a Port token; unwrapAnyValue derefs
/// the AnyValue back to the (Port Empty Empty) it carries. The named key must
/// be present in the context (the build context always binds sys/stdin/stdout/
/// stderr).
(def ctxPort \{ctx : Ctx, name : String} (Port Empty Empty) {
    (unwrapAnyValue (Port Empty Empty) (field (ns.get ctx name) 0))
})

/// PickTask is the input to the wantfs.pick operator: the FS to pick from
/// and the path whose file (or directory subtree) becomes the new root. The
/// field order mirrors wantfs.PickTask.
(def PickTask (Struct {
    root : FS,
    path : String,
}))

/// mkPickTask builds a pick task from a root and a path.
(def mkPickTask \{root : FS, path : String} PickTask {
    {root : root, path : path}
})

/// pick selects a single path out of an FS and re-roots it through the host
/// wantfs.pick op: the file at path becomes the root of a fresh single-file
/// FS (the shape linux.cspawn's executable wants), or a directory's subtree
/// becomes the new root.
(def pick \{ctx : Ctx, root : FS, path : String} FS {
    (spawn ctx "wantfs.pick"
        (uncraft (mkPickTask root path)))
})

/// fileAt picks the single file at path out of an FS, returning it as a flat
/// single-file FS.
(def fileAt \{ctx : Ctx, root : FS, path : String} FS {
    (pick ctx root path)
})

/// FileTask is the input to the download.file operator: a set of URLs to try
/// in order, the content-address hash the downloaded bytes must match, and
/// the hash algorithm. The field order mirrors download.FileTask.
(def FileTask (Struct {
    urls : (List String),
    hash : B256,
    algo : String,
}))

/// downloadFile fetches a file from one of `task.urls` (verified against
/// `task.hash`) and returns it as an FS.
(def downloadFile \{ctx : Ctx, task : FileTask} FS {
    (spawn ctx "download.file" (uncraft task))
})

/// TreeTask is the input to the download.tree operator: a set of URLs to try
/// in order, the content-address hash the downloaded bytes must match, the
/// hash algorithm, and the archive format (0 = zip, 1 = tar). The field
/// order mirrors download.TreeTask.
(def TreeTask (Struct {
    urls   : (List String),
    hash   : B256,
    algo   : String,
    format : Bit,
}))

/// downloadTree fetches an archive from one of `task.urls` (verified against
/// `task.hash`), expands it into a wantfs tree, and returns the resulting FS.
(def downloadTree \{ctx : Ctx, task : TreeTask} FS {
    (spawn ctx "download.tree" (uncraft task))
})

/// OCIImageTask pulls a container image from a registry and writes it into a
/// wantfs filesystem, returning the resulting root tree. `url` is the
/// registry base URL including its /v2/ API path; `repo` is the repository
/// path. The field order mirrors download.OCIImageTask.
(def OCIImageTask (Struct {
    url  : String,
    repo : String,
    algo : String,
    hash : B256,
}))

/// downloadOciImage pulls the OCI image described by `task` and returns it
/// as a read-only OCI layout FS.
(def downloadOciImage \{ctx : Ctx, task : OCIImageTask} FS {
    (spawn ctx "download.oci_image" (uncraft task))
})