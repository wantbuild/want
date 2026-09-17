(#import "ns")

/// FS is the type of a filesystem in want: a wantfs.Root marshalled with the
/// myccanon Struct annotations every executor boundary now applies. The field
/// and case order mirrors wantfs.Root's Zig types exactly, so a value
/// produced by a host op (download.oci_image, want.pick, ...) round-trips
/// unchanged through spore.
(#def Extent (#List Byte))
(#def Info (#Product B32))
(#def Value (#Sum Info Extent))
/// MKey is the plain (unannotated) key shape embedded in an MEntry. MEntry is
/// a List element, so it stays a plain Product and keeps this plain key.
(#def MKey (#Product String B16 B16 B32))
(#def MEntry (#Product MKey Value))
/// MIndexKey is the annotated key carried directly by MIndex.first.
(#def MIndexKey (#Struct {
    append        : String,
    backup        : B16,
    padding       : B16,
    end_at_delta  : B32,
}))
(#def MIndex (#Struct {
    entries    : (#List MEntry),
    first      : MIndexKey,
    item_count : B32,
    byte_count : B32,
}))
(#def FS (#Struct {idx: MIndex}))

/// PickTask is the input to the want.pick operator: the FS to pick from
/// and the path whose file (or directory subtree) becomes the new root. The
/// field order mirrors wantfs.PickTask.
(#def PickTask (#Struct {
    root : FS,
    path : String,
}))

/// mkPickTask builds a pick task from a root and a path.
(#def mkPickTask \{root : FS, path : String} PickTask {
    {root : root, path : path}
})

/// pick selects a single path out of an FS and re-roots it through the host
/// want.pick op: the file at path becomes the root of a fresh single-file
/// FS (the shape linux.cspawn's executable wants), or a directory's subtree
/// becomes the new root.
(#def pick \{ctx : Ctx, root : FS, path : String} FS {
    (spawn ctx "want.pick"
        (mkPickTask root path))
})

/// fileAt picks the single file at path out of an FS, returning it as a flat
/// single-file FS.
(#def fileAt \{ctx : Ctx, root : FS, path : String} FS {
    (pick ctx root path)
})
