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

/// spawn asks the host to run the operator op on input, marshalling the task
/// through the sys port in the context.
(def spawn \{ctx : Ctx, op : String, input : AnyValue} AnyValue {
    (let {m: (ns.get ctx "sys")}
        (match (which m) {
            0: (interact (unwrapAnyValue (Port Empty Empty) (field m 0))
                    (#typed (Product {op_name : String, input : AnyValue}) {op_name : op, input : input})),
            1: (interact (unwrapAnyValue (Port Empty Empty) (field m 0))
                    (#typed (Product {op_name : String, input : AnyValue}) {op_name : op, input : input})),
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

/// pick selects a single path out of an FS and re-roots it through the host
/// wantfs.pick op: the file at path becomes the root of a fresh single-file
/// FS (the shape linux.cspawn's executable wants), or a directory's subtree
/// becomes the new root.
(def pick \{ctx : Ctx, root : FS, path : String} FS {
    (spawn ctx "wantfs.pick"
        (#typed (Product {root : FS, path : String}) {root : root, path : path}))
})

/// fileAt picks the single file at path out of an FS, returning it as a flat
/// single-file FS.
(def fileAt \{ctx : Ctx, root : FS, path : String} FS {
    (pick ctx root path)
})

/// TreeTask is the input to the download.tree operator: a set of URLs to try
/// in order, the content-address hash the downloaded bytes must match, the
/// hash algorithm, and the archive format (0 = zip, 1 = tar).
(def TreeTask (Product {
    urls   : (List String),
    hash   : B256,
    algo   : String,
    format : Bit,
}))

/// downloadTree fetches an archive from one of `task.urls` (verified against
/// `task.hash`), expands it into a wantfs tree, and returns the resulting FS.
(def downloadTree \{ctx : Ctx, task : TreeTask} FS {
    (spawn ctx "download.tree" task)
})
