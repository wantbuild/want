// utask is the spore binding for the `vm.<arch>_u` usermode task shape: the
// mirror of the host's `exec/vm/utasks.zig` (`UTask`, `Mount`, and their
// nested types). It is separate from `vm.sp` while the callers migrate from
// the old `program`/`config` task to the `thread`/`mounts` model.
build = (#import "build")

/// MemPrefix names a guest region by a power-of-two size and its 64-byte base,
/// matching the host's `utasks.MemPrefix`.
.MemPrefix = (#Struct {
	.log_size = (#Array #Bit 6)
	.addr     = (#Array #Bit 58)
})

/// Overlay is a writable upper over a read-only lower.
.Overlay = (#Struct {
	.write = B64
	.read  = build.FS
})

/// MountFS is the filesystem behind a virtio-fs mount.
.MountFS = (#TaggedUnion {
	.scratch  = B64
	.snapshot = build.FS
	.overlay  = Overlay
})

/// MountBackend is what fills a guest region, matching the host's
/// `utasks.Mount.Backend`.
.MountBackend = (#TaggedUnion {
	.undef     = Unit
	.memset    = B8
	.bytes_ro  = String
	.virtiofs  = MountFS
	.file      = build.FS
	.port_http = (#Port Unit Unit)
})

/// Mount is one region the boot maps into the guest.
.Mount = (#Struct {
	.dst = MemPrefix
	.src = MountBackend
})

/// Check is the post-run check, matching the host's `utasks.Check`.
.Check = (#TaggedUnion {
	.none        = Unit
	.exitcode_in = String
})

/// ExtA and ExtF are the riscv64 atomic and floating-point state.
.ExtA = (#Struct {.reservation = B64})
.ExtF = (#Struct {.regs = (#Array B64 32) .fcsr = B32})

/// AMD64UThread and RISCV64UThread are the usermode CPU state a task starts
/// from, matching the host's `mach.<arch>.UThread`.
.AMD64UThread = (#Struct {
	.rip     = B64
	.rflags  = B64
	.regs    = (#Array B64 16)
	.fs_base = B64
})

.RISCV64UThread = (#Struct {
	.pc      = B64
	.regs    = (#Array B64 32)
	.cycle   = B64
	.instret = B64
	.ext_A   = ExtA
	.ext_F   = ExtF
})

/// LoadElfTask is the input to vm.loadELF: a static usermode ELF.
.LoadElfTask = (#Struct {.elf = build.FS})

/// LoadElfResult is the parsed image: its entry point and the mounts that
/// place its loadable segments.
.LoadElfResult = (#Struct {
	.entry  = B64
	.mounts = (#List Mount)
})

/// AMD64UTask and RISCV64UTask are the vm.<arch>_u inputs: the initial CPU
/// state, the regions to map, the post-run check, and the mounts to capture.
.AMD64UTask = (#Struct {
	.thread     = AMD64UThread
	.mounts     = (#List Mount)
	.check      = Check
	.collect_fs = (#List B32)
})

.RISCV64UTask = (#Struct {
	.thread     = RISCV64UThread
	.mounts     = (#List Mount)
	.check      = Check
	.collect_fs = (#List B32)
})

/// FSOutcome is one collected filesystem: the mount index and its tree.
.FSOutcome = (#Struct {
	.index = B32
	.fs    = build.FS
})

/// The boot's scenario/config window and the task stack: fixed guest addresses
/// the adapters share. `scenarioPrefix` maps a 4 KiB page at 0x6_0000_0000; the
/// stack is 8 MiB ending at 0x2_0000_0000.
.scenarioPrefix = (MemPrefix {.log_size = 12 .addr = 402653184})
.stackPrefix = (MemPrefix {.log_size = 23 .addr = 134086656})
.stackTop = (B64 8589934592)
.stackLen = (B64 8388608)

/// amd64Thread and riscv64Thread build the initial CPU state at `entry` with
/// stack pointer `sp`. The boot fills the config register with the
/// `InitConfig` address (`boot.userImage`), so the adapter sets only pc/sp.
.amd64Thread = \(entry: B64, sp: B64) AMD64UThread {
	regs = (((#Array B64 16) [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]) 4 sp)
	(AMD64UThread {.rip = entry .rflags = (B64 0) .regs = regs .fs_base = (B64 0)})
}

.riscv64Thread = \(entry: B64, sp: B64) RISCV64UThread {
	regs = (((#Array B64 32) [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]) 2 sp)
	fregs = ((#Array B64 32) [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
	(RISCV64UThread {.pc = entry .regs = regs .cycle = (B64 0) .instret = (B64 0) .ext_A = (ExtA {.reservation = (B64 0)}) .ext_F = (ExtF {.regs = fregs .fcsr = (B32 0)})})
}

/// loadELF parses a static usermode ELF into its entry point and the mounts
/// that place its loadable segments.
.loadELF = \(jc: build.JobCtx, budget: build.Cost, task: LoadElfTask) LoadElfResult {
	(#unwrap LoadElfResult (build.await
		jc
		(build.spawn jc budget (build.SmallString "vm.loadELF") (#anyValue task))
		))
}

/// AMD64UResult and RISCV64UResult are what `vm.<arch>_u` returns: the final
/// CPU state and the collected filesystems. They are exactly the host's
/// `utasks.UOutcome`: a myccanon Struct, so `#unwrap` exposes each field by
/// name.
.AMD64UResult = (#Struct {
	.thread = AMD64UThread
	.fs     = (#List FSOutcome)
})

.RISCV64UResult = (#Struct {
	.thread = RISCV64UThread
	.fs     = (#List FSOutcome)
})

/// amd64_u boots the task named by `task` as the dnu root process under QEMU,
/// serves the task's mounts from the want process, and returns its usermode
/// outcome (the final thread and the collected filesystems).
.amd64_u = \(jc: build.JobCtx, budget: build.Cost, task: AMD64UTask) AMD64UResult {
	(#unwrap AMD64UResult (build.await
		jc
		(build.spawn jc budget (build.SmallString "vm.amd64_u") (#anyValue task))
		))
}

/// riscv64_u is the riscv64 twin of amd64_u.
.riscv64_u = \(jc: build.JobCtx, budget: build.Cost, task: RISCV64UTask) RISCV64UResult {
	(#unwrap RISCV64UResult (build.await
		jc
		(build.spawn jc budget (build.SmallString "vm.riscv64_u") (#anyValue task))
		))
}
