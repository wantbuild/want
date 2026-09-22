ns = (#import "ns")

/// FS is the type of a filesystem in want: a wantfs.Root marshalled with the
/// myccanon Struct annotations every marshaller now applies. The field and
/// case order mirrors wantfs.Root's Zig types exactly, so a value produced by
/// a host op (download.oci_image, want.pick, ...) round-trips unchanged
/// through spore.
Extent = (#List Byte)
Info   = (#Struct {.mode = B32})
Value  = (#TaggedUnion {
    .info   = Info
    .extent = Extent
})

MKey   = (#Struct {
    .append       = String
    .backup       = B16
    .padding      = B16
    .end_at_delta = B32
})
MEntry = (#Struct {
    .key   = MKey
    .value = Value
})

MIndex = (#Struct {
    .entries    = (#List MEntry)
    .first      = MKey
    .item_count = B32
    .byte_count = B32
})
.FS    = (#Struct {.idx = MIndex})

/// PickTask is the input to the want.pick operator: the FS to pick from
/// and the path whose file (or directory subtree) becomes the new root. The
/// field order mirrors wantfs.PickTask.
PickTask = (#Struct {
    .root = FS
    .path = String
})

/// mkPickTask builds a pick task from a root and a path.
mkPickTask = \(root: FS, path: String) PickTask {
    {.root = root .path = path}
}

/// pick selects a single path out of an FS and re-roots it through the host
/// want.pick op: the file at path becomes the root of a fresh single-file
/// FS (the shape linux.cspawn's executable wants), or a directory's subtree
/// becomes the new root.
.pick = \(ctx: Ctx, root: FS, path: String) FS {
    (#unwrapAnyValue FS (await ctx (spawn ctx "want.pick"
        (#anyValue (mkPickTask root path)))))
}

/// fileAt picks the single file at path out of an FS, returning it as a flat
/// single-file FS.
.fileAt = \(ctx: Ctx, root: FS, path: String) FS {
    (pick ctx root path)
}
