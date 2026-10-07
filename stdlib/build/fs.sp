paths = (#import "build/paths")

/// Segment is the wire form of a wantfs.Segment: a contiguous region of a
/// filesystem, marshalled with the myccanon Struct annotations every
/// marshaller now applies. The field and case order mirrors wantfs.Segment's
/// Zig types exactly, so a value produced by a host op (download.oci_image,
/// want.pick, ...) round-trips unchanged through spore. FS is the same type
/// under the name most of the stdlib uses.
Extent = (#List Byte)
Info   = (#Struct {.mode = B32})
Value  = (#TaggedUnion {
    .info   = Info
    .extent = Extent
})

/// KeyDelta is the difference between two keys
KeyDelta = (#Struct {
    .append       = String
    .backup       = B16
    .padding      = B16
    .end_at_delta = B32
})
/// WireEntry is a delta-encoded key an a Value
WireEntry = (#Struct {
    .key   = KeyDelta
    .value = Value
})

WireIndex = (#Struct {
    .entries    = (#List WireEntry)
    .first      = KeyDelta
    .last       = KeyDelta
    .item_count = B64
    .byte_count = B64
})
.Segment  = (#Struct {.idx = WireIndex})
.FS       = Segment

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
.pick = \(jc: JobCtx, root: FS, path: String) FS {
    (#unwrapAnyValue FS (await jc (spawn jc (limits jc) (SmallString "want.pick")
        (#anyValue (mkPickTask root path)))))
}

/// pickRoot re-roots the FS at a directory: the subtree below path becomes
/// the new root. It is the same host want.pick op as pick, named for the
/// pick-a-new-root use (e.g. stripping a distribution tarball's top-level
/// directory so the toolchain sits at the container root).
.pickRoot = \(jc: JobCtx, root: FS, path: String) FS {
    (pick jc root path)
}

/// fileAt picks the single file at path out of an FS, returning it as a flat
/// single-file FS.
.fileAt = \(jc: JobCtx, root: FS, path: String) FS {
    (pick jc root path)
}

/// FileTask is the input to the want.file operator: the bytes and mode of a
/// single-file filesystem. The field order mirrors want_exec.FileTask.
.FileTask = (#Struct {
    .data = String
    .mode = B32
})

/// mkFileTask builds a file task from its bytes and mode.
mkFileTask = \(data: String, mode: B32) FileTask {
    {.data = data .mode = mode}
}

/// file returns a flat single-file FS holding `data` with `mode`, through the
/// host want.file op. The result is the shape build.pick yields for a file, so
/// it can be a unit wantfile's whole do result. Spore numbers are decimal:
/// pass 33188 for a 0o100644 regular file.
.file = \(jc: JobCtx, data: String, mode: B32) FS {
    (#unwrapAnyValue FS (await jc (spawn jc (limits jc) (SmallString "want.file")
        (#anyValue (mkFileTask data mode)))))
}

/// input recovers the target's input tree from the build context: the
/// filtered view of the module source the target may read, bound at
/// `input` by the build's context assembly.
.input = \(ctx: Ctx) FS {
    ctx.input
}

/// PlaceEnt is one entry of a placement: a name and the single-file FS
/// mounted at it. The field order mirrors the want.place op's PlaceEnt wire
/// shape.
.PlaceEnt = (#Struct {
    .name = String
    .file = FS
})

/// ent constructs one placement entry: the file FS lands at `name`.
.ent = \(name: String, file: FS) PlaceEnt {
    {.name = name .file = file}
}

/// PlaceTask is the input to the want.place operator: the entries to mount,
/// in order. The field order mirrors the wire PlaceTask.
.PlaceTask = (#Struct {.ents = (#List PlaceEnt)})

/// mkPlaceTask builds a place task from its entries.
mkPlaceTask = \(ents: (#List PlaceEnt)) PlaceTask {
    {.ents = ents}
}

/// place mounts named single-file filesystems at their names through the host
/// want.place op: each entry's file becomes a file at its name. Mounting a
/// file adds the name to its index prefix, so no file data is copied.
.place = \(jc: JobCtx, ents: (#List PlaceEnt)) FS {
    (#unwrapAnyValue FS (await jc (spawn jc (limits jc) (SmallString "want.place")
        (#anyValue (mkPlaceTask ents)))))
}

/// LsTask is the input to the want.ls operator: the FS to list and the
/// directory path whose immediate children should be returned. The field
/// order mirrors the host's want.LsTask.
LsTask = (#Struct {
    .root = FS
    .path = String
})

/// mkLsTask builds an ls task from a root and a directory path.
mkLsTask = \(root: FS, path: String) LsTask {
    {.root = root .path = path}
}

/// ls returns the immediate children of the directory path within root, as a
/// list of names in ascending order. The path "" names the root of the tree.
/// The host faults if path is not an existing directory.
.ls = \(jc: JobCtx, root: FS, path: String) (#List String) {
    (#unwrapAnyValue (#List String) (await jc (spawn jc (limits jc) (SmallString "want.ls")
        (#anyValue (mkLsTask root path)))))
}

/// FilterPathsTask is the input to the want.filterPaths operator: the FS to
/// filter and the PathSet selecting the entries to keep. The field order
/// mirrors the host's want.FilterPathsTask.
.FilterPathsTask = (#Struct {
    .root  = FS
    .paths = paths.Set
})

/// mkFilterPathsTask builds a filterPaths task from an FS and its PathSet.
mkFilterPathsTask = \(root: FS, set: paths.Set) FilterPathsTask {
    {.root = root .paths = set}
}

/// filterPaths keeps only the entries of root whose path the set contains,
/// through the host want.filterPaths op. Entry paths are unchanged; the tree
/// is filtered, not re-rooted.
.filterPaths = \(jc: JobCtx, root: FS, set: paths.Set) FS {
    (#unwrapAnyValue FS (await jc (spawn jc (limits jc) (SmallString "want.filterPaths")
        (#anyValue (mkFilterPathsTask root set)))))
}

/// emptyDir returns an empty filesystem tree through the want.emptyDir
/// operator. It is the value callers pass where a module cache is required but
/// the module has no dependencies.
.emptyDir = \(jc: JobCtx) FS {
    (#unwrapAnyValue FS (await jc (spawn jc (limits jc) (SmallString "want.emptyDir")
        (#anyValue ((#Product) {})))))
}
