paths = (#import "build/paths")

/// Segment is the wire form of a wantfs.Segment: an opaque, content-addressed
/// reference to a contiguous region of a filesystem. The host owns the
/// structure behind the ref; spore only passes it between ops. FS is the same
/// type under the name most of the stdlib uses.
.Segment = (#Ref Opaque)
.FS      = Segment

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
/// FS (the shape a single-file executable init wants), or a directory's subtree
/// becomes the new root.
.pick = \(jc: JobCtx, root: FS, path: String) FS {
	(#unwrap FS (await jc (spawn jc (budget jc) (SmallString "want.pick")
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
	(#unwrap FS (await jc (spawn jc (budget jc) (SmallString "want.place")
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
/// it can be a unit wantfile's whole do result. Pass the mode as an octal
/// literal, e.g. 0o100644 for a regular file.
.file = \(jc: JobCtx, data: String, mode: B32) FS {
	(#unwrap FS (await jc (spawn jc (budget jc) (SmallString "want.file")
		(#anyValue (mkFileTask data mode)))))
}

/// CpioTask is the input to the want.cpio operator: the tree-shaped FS to
/// serialize as a newc CPIO archive (the Linux initramfs format). The field
/// order mirrors the host want.CpioTask.
.CpioTask = (#Struct {.root = FS})

/// mkCpioTask builds a cpio task from its root tree.
mkCpioTask = \(root: FS) CpioTask {
	{.root = root}
}

/// cpio serializes a tree-shaped FS into an uncompressed newc CPIO archive,
/// the Linux initramfs format, through the host want.cpio op. The result is a
/// flat single-file FS holding the archive bytes. Parent directories missing
/// from the tree are synthesized with mode 0755, so the kernel's unpacker
/// always finds a file's directory.
.cpio = \(jc: JobCtx, root: FS) FS {
	(#unwrap FS (await jc (spawn jc (budget jc) (SmallString "want.cpio")
		(#anyValue (mkCpioTask root)))))
}

/// UncpioTask is the input to the want.uncpio operator: the flat single-file
/// FS holding a newc CPIO archive to expand. The field order mirrors the host
/// want.UncpioTask.
.UncpioTask = (#Struct {.root = FS})

/// mkUncpioTask builds an uncpio task from its archive file.
mkUncpioTask = \(root: FS) UncpioTask {
	{.root = root}
}

/// uncpio expands an uncompressed newc CPIO archive (the Linux initramfs
/// format) back into a tree-shaped FS through the host want.uncpio op. It is
/// the inverse of cpio and the way to fold an existing initramfs like Alpine's
/// netboot image (busybox and kernel modules) into a build tree without a
/// container.
.uncpio = \(jc: JobCtx, root: FS) FS {
	(#unwrap FS (await jc (spawn jc (budget jc) (SmallString "want.uncpio")
		(#anyValue (mkUncpioTask root)))))
}

/// MergeTask is the input to the want.merge operator: the tree-shaped FSes to
/// overlay, in order. The field order mirrors the host want.MergeTask.
.MergeTask = (#Struct {.roots = (#List FS)})

/// mkMergeTask builds a merge task from its roots.
mkMergeTask = \(roots: (#List FS)) MergeTask {
	{.roots = roots}
}

/// merge overlays tree-shaped FSes in order through the host want.merge op:
/// later roots win whole paths, so a later file cleanly replaces an earlier one
/// of the same name (its info and every extent) instead of splicing into it.
/// It is how a package patches a base image, e.g. swapping an initramfs's
/// /init for its own guest init.
.merge = \(jc: JobCtx, roots: (#List FS)) FS {
	(#unwrap FS (await jc (spawn jc (budget jc) (SmallString "want.merge")
		(#anyValue (mkMergeTask roots)))))
}

/// AsFSTask is the input to the want.as_fs operator: the AnyValue to turn into
/// a filesystem. The field order mirrors the host want_exec.AsFSTask.
.AsFSTask = (#Struct {.value = AnyValue})

/// mkAsFSTask builds an as_fs task from its value.
mkAsFSTask = \(value: AnyValue) AsFSTask {
	{.value = value}
}

/// as_fs turns an arbitrary AnyValue into an FS through the host want.as_fs
/// op. The value is never interpreted: its canonical bytes become the file
/// "0" and every blob it references becomes a "b/<hex-cid>" file, so the
/// result mirrors a volume's /0 and /b/<hex-cid> routes.
.as_fs = \(jc: JobCtx, value: AnyValue) FS {
	(#unwrap FS (await jc (spawn jc (budget jc) (SmallString "want.as_fs")
		(#anyValue (mkAsFSTask value)))))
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
	(#unwrap FS (await jc (spawn jc (budget jc) (SmallString "want.assemblefs")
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
	(#unwrap (#List String) (await jc (spawn jc (budget jc) (SmallString "want.ls")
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
	(#unwrap FS (await jc (spawn jc (budget jc) (SmallString "want.filterPaths")
		(#anyValue (mkFilterPathsTask root set)))))
}

/// emptyDir returns an empty filesystem tree through the want.emptyDir
/// operator. It is the value callers pass where a module cache is required but
/// the module has no dependencies.
.emptyDir = \(jc: JobCtx) FS {
	(#unwrap FS (await jc (spawn jc (budget jc) (SmallString "want.emptyDir")
		(#anyValue ((#Product) {})))))
}
