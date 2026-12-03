build = (#import "build")
host  = (#import "host")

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
/// order. A share is a read-only snapshot of an FS, the run's output
/// directory (`size` is the intended capacity in bytes, advisory today), a
/// fresh host-disk-backed scratch directory (`size` advisory), or a named
/// persistent cache directory shared across runs.
.FSDev = (#TaggedUnion {
	.snapshot = build.FS
	.output   = FSOutput
	.drive    = B64
	.cache    = String
	.root     = build.FS
})

/// NetworkConfig brings up one guest interface backed by a vhost-user-net
/// device, mirroring linux's NetworkConfig: `name` is the guest interface
/// name, `backend` selects what it is connected to (see host.NetBackend).
.NetworkConfig = (#Struct {
	.name    = String
	.backend = host.NetBackend
})

/// AMD64Task is the input to every vm.<arch> operator: the kernel to boot, its
/// command line, an optional initrd, the block devices, the virtio-fs
/// shares, and the network interfaces. The guest architecture is the op name;
/// the task shape is the same for amd64, arm64, and riscv64. The field order
/// mirrors the host's AMD64Task exactly.
.AMD64Task = (#Struct {
	.kernel  = build.FS
	.kargs   = (#List String)
	.initrd  = (#Sum Unit build.FS)
	.block   = (#List BlockDev)
	.fs      = (#List FSDev)
	.network = (#List NetworkConfig)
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

/// VmResult is a successful run: the VMM's status and the output the task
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

/// driveShare is a fresh, empty, host-disk-backed scratch directory shared
/// over virtio-fs and removed when the run ends. Use it for scratch too large
/// for guest RAM; `size` is advisory.
.driveShare = \(size: B64) FSDev {
	{.drive = size}
}

/// cacheShare is a named cache directory under the executor's state dir,
/// shared over virtio-fs and reused across runs. A task with a cache share is
/// not hermetic, so the build system never caches its result; the name must be
/// a simple name (letters, digits, `_`, `.`, `-`).
.cacheShare = \(name: String) FSDev {
	{.cache = name}
}

/// rootShare is a writable copy of `tree` shared with the guest and tagged
/// `root` (not fsN). A guest mounts it at / and chroots, so its own root is a
/// real mount under the rootfs rather than the initramfs rootfs itself; only
/// then can a container in it pivot_root, which is what a nested user
/// namespace needs. Writes are discarded when the run ends.
.rootShare = \(tree: build.FS) FSDev {
	{.root = tree}
}

/// Pinned Alpine 3.23.2 netboot inputs, audited against the bytes fetched.
/// The versioned netboot-3.23.2/ directory is immutable; the unversioned
/// netboot/ path moves with each point release and must not be pinned. The
/// kernel and initramfs are the same release, so the initramfs's kernel
/// modules match the kernel. Both are used to boot a guest whose /init is
/// supplied by the caller (see initrd).
kernelURL     = "https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/netboot-3.23.2/vmlinuz-virt"
kernelHash    = (B256 @ce9459a6b89faa1030ddd7e364c9d4d4a8cbe3a113e832538defad9bcf82eec8)
initramfsURL  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/netboot-3.23.2/initramfs-virt"
initramfsHash = (B256 @009d84748e9b52d58da2707b0157c6d4214089d7cd44af54407fc28727adf9c2)

/// kernel downloads the pinned Alpine netboot kernel.
.kernel = \(jc: build.JobCtx) build.FS {
	(build.downloadFile jc {
		.urls        = [kernelURL]
		.hash        = kernelHash
		.algo        = build.HashAlgo.SHA256
		.compression = build.CompressionFormat.NONE
	})
}

/// initrd assembles the guest initramfs from the pinned Alpine netboot image:
/// the download decompresses it to an uncompressed newc CPIO archive,
/// build.uncpio expands it to a tree, `overlay` is merged over it, and
/// build.cpio re-serializes it. `overlay` is a tree laid over the root (later
/// wins), typically holding /init (the prelude or a script) and any binary it
/// execs. The result is what AMD64Task.initrd takes. No host container is
/// involved.
.initrd = \(jc: build.JobCtx, overlay: build.FS) build.FS {
	initram = (build.downloadFile jc {
		.urls        = [initramfsURL]
		.hash        = initramfsHash
		.algo        = build.HashAlgo.SHA256
		.compression = build.CompressionFormat.GZIP
	})
	base    = (build.uncpio jc initram)
	tree    = (build.merge jc [base, overlay])

	(build.cpio jc tree)
}

/// amd64 boots the VM described by task through the vm.amd64 executor and
/// returns its VmResult. `budget` is the VM job's resource ceiling: the guest
/// gets it directly, so a caller that knows its container needs less than the
/// build's ceiling passes a smaller one instead of handing over the machine.
.amd64 = \(jc: build.JobCtx, budget: build.Cost, task: AMD64Task) VmResult {
	(#unwrap VmResult (build.await
		jc
		(build.spawn jc budget (build.SmallString "vm.amd64") (#anyValue task))
		))
}

/// arm64 boots the VM described by task through the vm.arm64 executor. The
/// kernel is an arm64 Image, and the guest runs under KVM on an arm64 host or
/// QEMU's TCG emulation everywhere else.
.arm64 = \(jc: build.JobCtx, budget: build.Cost, task: AMD64Task) VmResult {
	(#unwrap VmResult (build.await
		jc
		(build.spawn jc budget (build.SmallString "vm.arm64") (#anyValue task))
		))
}

/// riscv64 boots the VM described by task through the vm.riscv64 executor. The
/// kernel is a riscv64 Image, and the guest runs under KVM on a riscv64 host
/// or QEMU's TCG emulation everywhere else.
.riscv64 = \(jc: build.JobCtx, budget: build.Cost, task: AMD64Task) VmResult {
	(#unwrap VmResult (build.await
		jc
		(build.spawn jc budget (build.SmallString "vm.riscv64") (#anyValue task))
		))
}

/// netInternet builds a NetworkConfig backed by an internet capability port,
/// so the guest's interface is proxied onto the host network.
.netInternet = \(name: String, cap: (#Port Unit Unit)) NetworkConfig {
	{.name = name .backend = {.internet = cap}}
}

/// outputTree unwraps a VmResult's virtio-fs output (the share the guest
/// wrote). It faults for a run that produced nothing or a block device.
/// VmResult is (exit_code, output), so field 1 is the Output union.
.outputTree = \(r: VmResult) build.FS {
	out = (r 1)

	(out 2)
}

/// MountKind names the service a mounted queue speaks.
.MountKind = (#TaggedUnion {
	.fs  = Unit
	.net = Unit
})

/// Mount is one service queue the host maps into the guest at `addr` for `len`
/// bytes. An `.fs` mount also carries the read-only tree it serves.
.Mount = (#Struct {
	.addr  = B64
	.len   = B64
	.kind  = MountKind
	.lower = (#Sum Unit build.FS)
})

/// AMD64UTask and RISCV64UTask are the vm.<arch>_u inputs: an ELF to run as the
/// dnu root process, an opaque config blob for that ELF, and the service queues
/// to map into it. The host never interprets the config.
.AMD64UTask = (#Struct {
	.program = build.FS
	.config  = String
	.mounts  = (#List Mount)
})

.RISCV64UTask = (#Struct {
	.program = build.FS
	.config  = String
	.mounts  = (#List Mount)
})

/// amd64_u boots the ELF named by `task` as the dnu root process under QEMU,
/// serves the task's queues from the want process, and returns its VmResult.
.amd64_u = \(jc: build.JobCtx, budget: build.Cost, task: AMD64UTask) VmResult {
	(#unwrap VmResult (build.await
		jc
		(build.spawn jc budget (build.SmallString "vm.amd64_u") (#anyValue task))
		))
}

/// riscv64_u is the riscv64 twin of amd64_u.
.riscv64_u = \(jc: build.JobCtx, budget: build.Cost, task: RISCV64UTask) VmResult {
	(#unwrap VmResult (build.await
		jc
		(build.spawn jc budget (build.SmallString "vm.riscv64_u") (#anyValue task))
		))
}
