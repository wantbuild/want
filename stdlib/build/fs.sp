paths = (#import "build/paths")

/// Segment is the wire form of a wantfs.Segment: an opaque, content-addressed
/// reference to a contiguous region of a filesystem. The host owns the
/// structure behind the ref; spore only passes it between ops. FS is the same
/// type under the name most of the stdlib uses.
.Segment  = (#Ref Opaque)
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

/// PlaceTask is the input to the want.place operator: the segment to mount and
/// the path to mount it at, the inverse of PickTask. The field order mirrors
/// the host's want.PlaceTask.
.PlaceTask = (#Struct {
	.segment = FS
	.path    = String
})

/// mkPlaceTask builds a place task from a segment and a path.
mkPlaceTask = \(segment: FS, path: String) PlaceTask {
	{.segment = segment .path = path}
}

/// place mounts a segment at a path through the host want.place op: every
/// entry's path gains the path prefix, so a flat single-file FS becomes a file
/// at the path and a directory subtree lands under it. It is the inverse of
/// pick.
.place = \(jc: JobCtx, segment: FS, path: String) FS {
	(#unwrapAnyValue FS (await jc (spawn jc (limits jc) (SmallString "want.place")
		(#anyValue (mkPlaceTask segment path)))))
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

/// AssembleEnt is one entry of an AssembleFSTask: a name and the single-file
/// FS mounted at it. The field order mirrors the want.assemblefs op's
/// AssembleEnt wire shape.
.AssembleEnt = (#Struct {
	.name = String
	.file = FS
})

/// ent constructs one entry: the file FS lands at `name`.
.ent = \(name: String, file: FS) AssembleEnt {
	{.name = name .file = file}
}

/// AssembleFSTask is the input to the want.assemblefs operator: the entries to
/// mount, in order. The field order mirrors the wire AssembleFSTask.
.AssembleFSTask = (#Struct {.ents = (#List AssembleEnt)})

/// mkAssembleFSTask builds an assemblefs task from its entries.
mkAssembleFSTask = \(ents: (#List AssembleEnt)) AssembleFSTask {
	{.ents = ents}
}

/// fsAssemble mounts named single-file filesystems at their names through the
/// host want.assemblefs op: each entry's file becomes a file at its name.
/// Mounting a file adds the name to its index prefix, so no file data is
/// copied.
.fsAssemble = \(jc: JobCtx, ents: (#List AssembleEnt)) FS {
	(#unwrapAnyValue FS (await jc (spawn jc (limits jc) (SmallString "want.assemblefs")
		(#anyValue (mkAssembleFSTask ents)))))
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
