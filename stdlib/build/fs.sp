(#import "ns")

/// FS is the type of a filesystem in want: a wantfs.Root marshalled as a
/// nested Product. The field and tag order mirrors wantfs.Root's mycelium
/// type exactly, so a value produced by a host op (download.oci_image,
/// want.pick, ...) round-trips unchanged through spore.
(#def Extent (#List Byte))
(#def Info (#Product B32))
(#def Value (#Sum Info Extent))
(#def MKey (#Product String B16 B16 B32))
(#def MEntry (#Product MKey Value))
(#def MIndex (#Product (#List MEntry) MKey B32 B32))
(#def FS (#Product MIndex))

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
