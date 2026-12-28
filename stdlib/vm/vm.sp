build = (#import "build")
host  = (#import "host")

/// FSOverlay is a writable upper over a read-only lower, matching the host's
/// `root.FS.Overlay`. Both layers are recursive FS specs, boxed as Refs to
/// the FS Tree; the layers may themselves be overlays.
.FSOverlay = (#Struct {
	.write = (#Ref FS)
	.read  = (#Ref FS)
})

/// FSCache is a persistent upper under the executor's state dir, named by
/// the cache capability port obtained from the System port.
.FSCache = (#Struct {
	.port     = (#Port Unit Unit)
	.max_size = B64
})

/// FS is the unified filesystem spec, matching the host's `root.zig` `FS`: a
/// tagged union of the modes a share can be backed by.
.FS = (#TaggedUnion {
	.scratch  = B64
	.snapshot = build.FS
	.overlay  = FSOverlay
	.port     = (#Port Unit Unit)
	.cache    = FSCache
})

/// some builds the two-variant optional sum the FS helpers accept.
.some = \(root: build.FS) (#Sum Unit build.FS) {
	((#Sum Unit build.FS) 1: root)
}

/// none is the empty optional FS.
.none = \() (#Sum Unit build.FS) {
	((#Sum Unit build.FS) 0: {})
}

/// snapshotFS is a read-only snapshot of `root`.
.snapshotFS = \(root: build.FS) FS {
	{.snapshot = root}
}

/// scratchFS is a fresh, discarded writable upper of `size` bytes.
.scratchFS = \(size: B64) FS {
	{.scratch = size}
}

/// overlayFS is a recursive overlay whose writable upper is `write` and
/// whose read-only lower is `read`.
.overlayFS = \(read: FS, write: FS) FS {
	{.overlay = (FSOverlay {.write = (#post write) .read = (#post read)})}
}

/// cacheFS is a persistent upper backed by the cache capability port `port`.
.cacheFS = \(port: (#Port Unit Unit), max_size: B64) FS {
	{.cache = (FSCache {.port = port .max_size = max_size})}
}

/// portFS serves the host directory behind `p`.
.portFS = \(p: (#Port Unit Unit)) FS {
	{.port = p}
}

/// VirtioFS is one virtio-fs share: `name` is the guest path and `fs` its
/// backing. It is the old FSMount under the new device model.
.VirtioFS = (#Struct {
	.name = String
	.fs   = FS
})

/// FSMount is the name `linux` uses for one share.
.FSMount = VirtioFS

/// mount pins an FS to a guest path.
.mount = \(dst: String, fs: FS) FSMount {
	(VirtioFS {.name = dst .fs = fs})
}

/// snapshot is a read-only stored tree.
.snapshot = \(root: build.FS) FS {
	(snapshotFS root)
}

/// output is a mount whose local upper is captured as the run's output. It is
/// a scratch when there is no lower, an overlay otherwise.
.output = \(lower: (#Sum Unit build.FS), size: B64) FS {
	(#match (#which lower) {
		1 => (overlayFS (snapshotFS (lower 1)) (scratchFS size)),
		_ => (scratchFS size),
	})
}

/// drive is a fresh scratch upper removed when the run ends.
.drive = \(lower: (#Sum Unit build.FS), size: B64) FS {
	(#match (#which lower) {
		1 => (overlayFS (snapshotFS (lower 1)) (scratchFS size)),
		_ => (scratchFS size),
	})
}

/// cache is a persistent upper under the executor's state dir, shared by the
/// cache capability port.
.cache = \(lower: (#Sum Unit build.FS), port: (#Port Unit Unit)) FS {
	_ = lower
	(cacheFS port (B64 0))
}

/// port serves the host directory behind `p`.
.port = \(p: (#Port Unit Unit)) FS {
	(portFS p)
}

/// Network brings up one guest interface backed by a vhost-user-net device.
.Network = (#Struct {
	.name    = String
	.backend = host.NetBackend
})

/// CoW is a copy-on-write block device.
.CoW = (#Struct {
	.read  = build.FS
	.write = B64
})

/// BlockBackend is the tagged union of block device sources.
.BlockBackend = (#TaggedUnion {
	.snapshot_raw   = build.FS
	.snapshot_qcow2 = build.FS
	.scratch        = B64
	.cow            = CoW
})

/// Block is one block device: the guest sees them as vda, vdb, ... in order.
.Block = (#Struct {
	.name    = String
	.backend = BlockBackend
})

/// ShmRegion is a shared-memory region device.
.ShmRegion = (#Struct {.size = B64})

/// CharDeviceBackend is where one guest-visible character device is connected.
/// The VM layer assigns no process meaning to the backend; the guest decides
/// what to do with the port.
.CharDeviceBackend = (#TaggedUnion {
	.discard = Unit
	.log     = String
	.port    = (#Port Unit Unit)
})

/// CharDevice is one guest-visible character device (a virtio-serial port).
.CharDevice = (#Struct {
	.name    = String
	.backend = CharDeviceBackend
})

/// Device is one kind of device attached to a machine.
.Device = (#TaggedUnion {
	.virtiofs = VirtioFS
	.net      = Network
	.block    = Block
	.shm      = ShmRegion
	.chardev  = CharDevice
})

/// DeviceMount is one device in a machine's device list.
.DeviceMount = (#Struct {.backend = Device})

/// LogSink is where one of QEMU's own log streams goes.
.LogSink = (#TaggedUnion {
	.discard = Unit
	.port    = (#Port Unit Unit)
	.log     = String
})

/// Output is one device the task asks the executor to capture.
.Output = (#Struct {.index = B32})

/// VmOutput is what a captured output device produced: a disk image (a flat
/// Segment) or a share directory (a tree Segment).
.VmOutput = (#TaggedUnion {
	.block    = build.FS
	.virtiofs = build.FS
})

/// AMD64Task is the input to every vm.<arch> operator. The guest
/// architecture is the op name; the task shape is the same for amd64, arm64,
/// and riscv64. The field order mirrors the host's MachineTask exactly.
.AMD64Task = (#Struct {
	.kernel      = build.FS
	.kargs       = (#List String)
	.initrd      = (#Sum Unit build.FS)
	.devices     = (#List DeviceMount)
	.qemu_stdout = LogSink
	.qemu_stderr = LogSink
	.outputs     = (#List Output)
})

/// VmResult is a successful run: the VMM's status and the outputs captured.
.VmResult = (#Struct {
	.exit_code = B8
	.outputs   = (#List VmOutput)
})

/// amd64 boots the VM described by task through the vm.amd64 executor.
.amd64 = \(jc: build.JobCtx, budget: build.Cost, task: AMD64Task) VmResult {
	(#unwrap VmResult (build.await
		jc
		(build.spawn jc budget (build.SmallString "vm.amd64") (#anyValue task))
		))
}

/// arm64 boots the VM described by task through the vm.arm64 executor.
.arm64 = \(jc: build.JobCtx, budget: build.Cost, task: AMD64Task) VmResult {
	(#unwrap VmResult (build.await
		jc
		(build.spawn jc budget (build.SmallString "vm.arm64") (#anyValue task))
		))
}

/// riscv64 boots the VM described by task through the vm.riscv64 executor.
.riscv64 = \(jc: build.JobCtx, budget: build.Cost, task: AMD64Task) VmResult {
	(#unwrap VmResult (build.await
		jc
		(build.spawn jc budget (build.SmallString "vm.riscv64") (#anyValue task))
		))
}

/// netDevice wraps one network interface as a device.
.netDevice = \(n: Network) DeviceMount {
	(DeviceMount {.backend = (Device {.net = n})})
}

/// fsDevice builds the filesystem devices from a share list. Every share
/// becomes one virtiofs device; the executor serves them from one backend.
.fsDevice = \(mounts: (#List FSMount)) (#List DeviceMount) {
	(#map mounts \(m: FSMount) DeviceMount {(DeviceMount {.backend = (Device {.virtiofs = m})})})
}

/// charDevice wraps one guest-visible character device as a device.
.charDevice = \(name: String, backend: CharDeviceBackend) DeviceMount {
	(DeviceMount {.backend = (Device {.chardev = (CharDevice {.name = name .backend = backend})})})
}

/// netInternet builds a Network backed by an internet capability port.
.netInternet = \(name: String, cap: (#Port Unit Unit)) Network {
	{.name = name .backend = {.internet = cap}}
}

/// outputTree unwraps the `i`th captured output as a virtio-fs tree. It
/// faults for a run that produced nothing or a block device. VmResult is
/// (exit_code, outputs), so field 1 is the output list; each VmOutput is
/// (block, virtiofs), so variant 1 is the tree.
.outputTree = \(r: VmResult, i: B32) build.FS {
	(((r 1) i) 1)
}
