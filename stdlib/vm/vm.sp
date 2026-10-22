build = (#import "build")

/// BlockSrc is the tagged union of block device sources, matching the host's
/// BlockDev.Source: a stored image (raw or qcow2) or a fresh, empty output
/// disk of `size` bytes, captured when the guest stops.
.BlockSrc = (#TaggedUnion {
	.raw    = build.FS
	.qcow2  = build.FS
	.output = B64
})

/// BlockDev is one block device: the guest sees them as vda, vdb, ... in
/// order. A read-write input device is a fresh copy per run, so guest writes
/// to it are discarded; an output device is what a run produces.
.BlockDev = (#Struct {
	.read_only = #Bit
	.source    = BlockSrc
})

/// FSOutput is a fresh, empty output share: the intended capacity in bytes.
.FSOutput = (#Struct {.size = B64})

/// FSDev is one virtio-fs share: the guest sees them tagged fs0, fs1, ... in
/// order. A share is either a read-only snapshot of an FS or the run's output
/// directory (`size` is the intended capacity in bytes, advisory today).
.FSDev = (#TaggedUnion {
	.snapshot = build.FS
	.output   = FSOutput
})

/// AMD64Task is the input to the vm.amd64 operator: the kernel to boot, its
/// command line, an optional initrd, the block devices, and the virtio-fs
/// shares. The field order mirrors the host's AMD64Task exactly.
.AMD64Task = (#Struct {
	.kernel = build.FS
	.kargs  = (#List String)
	.initrd = (#Sum Unit build.FS)
	.block  = (#List BlockDev)
	.fs     = (#List FSDev)
})

/// some wraps an FS as an optional's Some case: optionals marshal as a
/// two-variant sum, None (void) first and Some second.
.some = \(root: build.FS) (#Sum Unit build.FS) {
	((#Sum Unit build.FS) 1: root)
}

/// Output is what a run produced, matching the host's Output: nothing, a disk
/// image the guest wrote (a flat single-file FS), or a directory the guest
/// wrote (a tree FS).
.Output = (#TaggedUnion {
	.none     = Unit
	.block    = build.FS
	.virtiofs = build.FS
})

/// VmResult is a successful run: crosvm's status and the output the task
/// declared. The status is always zero: any other status is a failure, so the
/// run faults instead of arriving here, and the build system never caches a
/// failure.
.VmResult = (#Struct {
	.exit_code = B8
	.output    = Output
})

/// snapshotShare is a read-only share of a stored tree.
.snapshotShare = \(root: build.FS) FSDev {
	{.snapshot = root}
}

/// outputShare is the fresh, empty directory a run writes its output into.
/// At most one output is allowed per task.
.outputShare = \(size: B64) FSDev {
	{.output = {.size = size}}
}

/// run boots the VM described by task through the vm.amd64 executor and
/// returns its VmResult.
.amd64 = \(jc: build.JobCtx, task: AMD64Task) VmResult {
	(#unwrapAnyValue VmResult (build.await
		jc
		(build.spawn jc (build.limits jc) (build.SmallString "vm.amd64") (#anyValue task))
		))
}
