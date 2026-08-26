/// Index names a stored tree in the want object store.
(def Index (List String))

/// FS is the type of a filesystem in want: a stored tree plus pending
/// outputs.
(def FS (Product {
    Index,
}))

/// ent wraps a single computed output as a one-file FS.
(def ent \{name : String, mode : String, src : AnyValue} FS {
    {name : name, mode : mode, src : src}
})

/// tree merges a list of filesystems into a single FS.
(def tree \{fs : (List FS)} FS {
    fs
})

/// pick selects a single file out of an FS.
(def pick \{fs : FS, path : String} FS {
    {fs : fs, path : path}
})