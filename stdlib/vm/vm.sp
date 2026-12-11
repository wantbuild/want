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

/// FSSource is the backing for one filesystem mount, matching the host's
/// FSSource: a read-only snapshot, an output whose upper is captured, a fresh
/// scratch drive, a persistent cache, or a host directory (port). Every
/// non-snapshot source is an overlay of `lower` and a local upper.
.FSSource = (#TaggedUnion {
	.snapshot = build.FS
	.output   = OverlaySrc
	.drive    = OverlaySrc
	.cache    = CacheSrc
	.port     = PortSrc
})

/// OverlaySrc is the lower (optional) plus the advisory size for output and
/// drive mounts.
.OverlaySrc = (#Struct {
	.lower = (#Sum Unit build.FS)
	.size  = B64
})

/// CacheSrc is a persistent cache: an optional lower plus a name shared across
/// runs.
.CacheSrc = (#Struct {
	.lower = (#Sum Unit build.FS)
	.name  = String
})

/// PortSrc is a host directory behind a capability port, served with
/// permission mapping. The executor resolves the token to a host_ro or
/// host_rw path.
.PortSrc = (#Port Unit Unit)

/// FSMount pins a guest-absolute path to a filesystem source.
.FSMount = (#Struct {
	.dst = String
	.src = FSSource
})

/// FSBackend is the machine's filesystem: one virtio-fs device serving a mount
/// table. The entry at "/" is the root.
.FSBackend = (#Struct {
	.mounts = (#List FSMount)
})

/// ShmRegion is a shared-memory region device.
.ShmRegion = (#Struct {.size = B64})

/// DeviceBackend is one kind of device attached to a machine.
.DeviceBackend = (#TaggedUnion {
	.fs    = FSBackend
	.net   = NetworkConfig
	.block = BlockDev
	.shm   = ShmRegion
})

/// DeviceMount is one device in a machine's device list.
.DeviceMount = (#Struct {.backend = DeviceBackend})

/// NetworkConfig brings up one guest interface backed by a vhost-user-net
/// device, mirroring linux's NetworkConfig: `name` is the guest interface
/// name, `backend` selects what it is connected to (see host.NetBackend).
.NetworkConfig = (#Struct {
	.name    = String
	.backend = host.NetBackend
})

/// StdioIn is where the guest process's stdin comes from.
.StdioIn = (#TaggedUnion {
	.closed = Unit
	.empty  = Unit
	.port   = (#Port Unit Unit)
})

/// StdioOut is where a guest process stream goes.
.StdioOut = (#TaggedUnion {
	.none = Unit
	.log  = Unit
	.port = (#Port Unit Unit)
})

/// Stdio wires the guest process's standard streams.
.Stdio = (#Struct {
	.stdin  = StdioIn
	.stdout = StdioOut
	.stderr = StdioOut
})

/// stdioLog is the default stdio: closed stdin, both outputs to the job log.
.stdioLog = \() Stdio {
	{.stdin = {.closed = {}} .stdout = {.log = {}} .stderr = {.log = {}}}
}

/// AMD64Task is the input to every vm.<arch> operator: the kernel to boot, its
/// command line, an optional initrd, and the device list. The guest
/// architecture is the op name; the task shape is the same for amd64, arm64,
/// and riscv64. The field order mirrors the host's MachineTask exactly.
.AMD64Task = (#Struct {
	.kernel  = build.FS
	.kargs   = (#List String)
	.initrd  = (#Sum Unit build.FS)
	.devices = (#List DeviceMount)
	.stdio   = Stdio
})

/// some wraps an FS as an optional's Some case: optionals marshal as a
/// two-variant sum, None (void) first and Some second.
.some = \(root: build.FS) (#Sum Unit build.FS) {
	((#Sum Unit build.FS) 1: root)
}

/// none is the empty optional FS.
.none = \() (#Sum Unit build.FS) {
	((#Sum Unit build.FS) 0: {})
}

/// mount pins a source to a guest path.
.mount = \(dst: String, src: FSSource) FSMount {
	{.dst = dst .src = src}
}

/// snapshot is a read-only stored tree.
.snapshot = \(root: build.FS) FSSource {
	{.snapshot = root}
}

/// output is a mount whose local upper is captured as the run's output; `lower`
/// is its read-only base (use `none` for an empty base).
.output = \(lower: (#Sum Unit build.FS), size: B64) FSSource {
	{.output = {.lower = lower .size = size}}
}

/// drive is a fresh, host-disk-backed scratch upper removed when the run ends.
.drive = \(lower: (#Sum Unit build.FS), size: B64) FSSource {
	{.drive = {.lower = lower .size = size}}
}

/// cache is a persistent upper under the executor's state dir, shared by name.
.cache = \(lower: (#Sum Unit build.FS), name: String) FSSource {
	{.cache = {.lower = lower .name = name}}
}

/// port serves the host directory behind `p` (read-only or writable).
.port = \(p: (#Port Unit Unit)) FSSource {
	{.port = p}
}

/// fsDevice builds the filesystem device from a mount table.
.fsDevice = \(mounts: (#List FSMount)) DeviceMount {
	(#cast DeviceMount {.backend = (#cast DeviceBackend {.fs = (#cast FSBackend {.mounts = mounts})})})
}

/// netDevice wraps one network interface as a device.
.netDevice = \(n: NetworkConfig) DeviceMount {
	{.backend = {.net = n}}
}

/// blockDevice wraps one block device as a device.
.blockDevice = \(b: BlockDev) DeviceMount {
	{.backend = {.block = b}}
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

/// initramfsTree unpacks the pinned Alpine netboot initramfs to a tree: the
/// minimal busybox userland a task with no root mount falls back on.
.initramfsTree = \(jc: build.JobCtx) build.FS {
	initram = (build.downloadFile jc {
		.urls        = [initramfsURL]
		.hash        = initramfsHash
		.algo        = build.HashAlgo.SHA256
		.compression = build.CompressionFormat.GZIP
	})

	(build.uncpio jc initram)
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

/// MountKind names the service a mounted queue speaks. `.http` carries the
/// host-granted HTTP capability the device performs through; the other kinds
/// carry no payload.
.MountKind = (#TaggedUnion {
	.fs   = Unit
	.net  = Unit
	.http = (#Port Unit Unit)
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
