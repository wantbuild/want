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
.pick = \(jc: JobCtx, root: FS, path: String) FS {
    (#unwrapAnyValue FS (await jc (spawn jc "want.pick"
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

/// input recovers the target's input tree from the build context: the
/// filtered view of the module source the target may read, bound at
/// "input" by the build's context assembly.
.input = \(ctx: Ctx) FS {
    (#unwrapAnyValue FS ((ns.get ctx "input") 1))
}

/// Ent is one entry of a tree under construction: a name and the
/// single-file FS placed at it. The field order mirrors the want.tree op's
/// TreeEnt wire shape.
.Ent = (#Struct {
    .name = String
    .file = FS
})

/// ent constructs one tree entry: the file FS lands at `name`.
.ent = \(name: String, file: FS) Ent {
    {.name = name .file = file}
}

/// TreeSpec is the input to the want.tree operator: the entries to
/// assemble, in order. The name avoids download.sp's TreeTask (the
/// download.tree operator's task shape). The field order mirrors the wire
/// TreeTask.
TreeSpec = (#Struct {.ents = (#List Ent)})

/// mkTreeSpec builds a tree spec from its entries.
mkTreeSpec = \(ents: (#List Ent)) TreeSpec {
    {.ents = ents}
}

/// tree assembles named single-file filesystems into one tree through the
/// host want.tree op: each entry's file becomes a file at its name, in
/// entry order.
.tree = \(jc: JobCtx, ents: (#List Ent)) FS {
    (#unwrapAnyValue FS (await jc (spawn jc "want.tree"
        (#anyValue (mkTreeSpec ents)))))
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
    (#unwrapAnyValue (#List String) (await jc (spawn jc "want.ls"
        (#anyValue (mkLsTask root path)))))
}

/// emptyDir returns an empty filesystem tree through the want.emptyDir
/// operator. It is the value callers pass where a module cache is required but
/// the module has no dependencies.
.emptyDir = \(jc: JobCtx) FS {
    (#unwrapAnyValue FS (await jc (spawn jc "want.emptyDir"
        (#anyValue ((#Product) {})))))
}
