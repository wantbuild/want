// dnu is the spore binding for the guest-side layer: the `stdlib/os/dnu` Zig
// modules (a dnu kernel, its service layer, and the user library a guest
// program is built against) plus the executor interface for running a guest
// ELF as the dnu root process.
//
// The binding runs an ELF under the vm.<arch>_u executor as the dnu root
// process. The program is a dnu userspace program (built against
// `stdlib/os/dnu/user`); the executor maps it and stacks it, the opaque scenario
// config is a `bytes_ro` mount at the fixed scenario address, and each service
// is a `.virtiofs` or `.port_http` mount at its fixed region.
build = (#import "build")
vm    = (#import "vm")
str   = (#import "core:strings")

/// HttpLayout mirrors `stdlib/os/dnu/svc/http.zig`'s `Layout`: the shared region
/// one `.http` mount needs. The control block sits first, then the request
/// buffer, then the response buffer. The two constants must move together with
/// the Zig `Layout`.
.httpCtrlLen = (B64 4096)
.httpReqLen  = (B64 1048576)
.httpRespLen = (B64 1048576)
// httpLen is the sum of the three: 4096 + 1048576 + 1048576. Spore's #add is
// B32-only, so the total is spelled as a literal that must move with the parts.
.httpLen     = (B64 2101248)

// Sandbox region layout. The guest reads the same offsets from `sandbox.Config`
// (`stdlib/os/dnu/user/sandbox.zig`), and the fs length is the executor's
// virtiofs `Layout.total`. Keep the four in step.
.fsOff       = (B32 1048576)
.fsLen       = (B32 2107024)
// httpOff is page-aligned (4 KiB) just past the fs region. The boot maps whole
// pages, so a region whose base is not page-aligned would appear at a physical
// base offset by its in-page offset, which the device does not share.
.httpOff     = (B32 3158016)
.httpCfgLen  = (B32 2101248)
.configMagic = (B32 1314210888) // "HDUN"
.configVer   = (B32 1)

// fsPrefix and httpPrefix are the service regions' guest addresses: the
// scenario base plus each offset, as power-of-two address prefixes.
.fsPrefix   = (vm.MemPrefix {.log_size = 22 .addr = 402669568})
.httpPrefix = (vm.MemPrefix {.log_size = 22 .addr = 402702528})

/// Sandbox is one run of a dnu guest program: the ELF, an optional read-only
/// lower for the fs mount, and an optional HTTP capability. The runner always
/// exposes the fs mount (a fresh scratch root when there is no lower) so the
/// run has an output to capture.
.Sandbox = (#Struct {
	.program = build.FS
	.lower   = (#Sum Unit build.FS)
	.http    = (#Sum Unit (#Port Unit Unit))
})

/// mkConfig is the sandbox config blob the guest reads: the magic, version,
/// and the four region offsets and lengths, little-endian.
mkConfig = \(fs_off: B32, fs_len: B32, http_off: B32, http_len: B32) String {
	(str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 "" configMagic) configVer) fs_off) fs_len) http_off) http_len)
}

/// Image is a dnu guest image: the ELF to run and the mounts (the config blob
/// and the service queues).
.Image = (#Struct {
	.program = build.FS
	.mounts  = (#List vm.Mount)
})

/// fsMount is one `.virtiofs` service region over the read-only `lower`.
.fsMount = \(dst: vm.MemPrefix, lower: build.FS) vm.Mount {
	(vm.Mount {.dst = dst .src = (vm.MountBackend {.virtiofs = (vm.snapshotFS lower)})})
}

/// fsMountEmpty is a `.virtiofs` service region with a fresh scratch root.
.fsMountEmpty = \(dst: vm.MemPrefix) vm.Mount {
	(vm.Mount {.dst = dst .src = (vm.MountBackend {.virtiofs = (vm.scratchFS (B64 67108864))})})
}

/// httpMount is one `.port_http` service region, served through `cap`.
.httpMount = \(dst: vm.MemPrefix, cap: (#Port Unit Unit)) vm.Mount {
	(vm.Mount {.dst = dst .src = (vm.MountBackend {.port_http = cap})})
}

/// sandboxImage assembles the config and service mounts for `sb`.
.sandboxImage = \(sb: Sandbox) Image {
	lower = sb.lower
	http  = sb.http
	cfg_mount = (vm.Mount {.dst = vm.scenarioPrefix .src = (vm.MountBackend {.bytes_ro = (mkConfig fsOff fsLen httpOff httpCfgLen)})})
	fs_mount = (#match (#which lower) {
		1 => (fsMount fsPrefix (lower 1)),
		_ => (fsMountEmpty fsPrefix),
	})
	http_mounts = (#match (#which http) {
		1 => (#cast (#List vm.Mount) [(httpMount httpPrefix (http 1))]),
		_ => (#cast (#List vm.Mount) []),
	})
	mounts = (#concat [cfg_mount, fs_mount] http_mounts)

	{.program = sb.program .mounts = mounts}
}

/// sandboxAmd64 and sandboxRiscv64 are `sandboxImage` for each guest
/// architecture (the guest addresses are the same for both).
.sandboxAmd64   = \(sb: Sandbox) Image { (sandboxImage sb) }
.sandboxRiscv64 = \(sb: Sandbox) Image { (sandboxImage sb) }

/// taskParts loads the ELF and returns its entry plus the task mounts: the
/// ELF's segments, the stack, and the image's own mounts.
taskParts = \(jc: build.JobCtx, budget: build.Cost, img: Image) (#Product B64 (#List vm.Mount) B32) {
	loaded = (vm.loadELF jc budget (vm.LoadElfTask {.elf = img.program}))
	stack_mount = (vm.Mount {.dst = vm.stackPrefix .src = (vm.MountBackend {.undef = {}})})
	loaded_mounts = ((#base loaded) 1)
	// The fs mount is the second of the image's mounts (config, fs, ...).
	fs_index = (#add (#add (#listlen loaded_mounts) 1) 1)
	{((#base loaded) 0), (#concat loaded_mounts (#concat [stack_mount] img.mounts)), fs_index}
}

amd64Task = \(jc: build.JobCtx, budget: build.Cost, img: Image, check: vm.Check) vm.AMD64UResult {
	parts = (taskParts jc budget img)
	task = (vm.AMD64UTask {
		.thread     = (vm.amd64Thread (parts 0) vm.stackTop)
		.mounts     = (parts 1)
		.check      = check
		.collect_fs = [(parts 2)]
	})
	(vm.amd64_u jc budget task)
}

/// amd64 runs `sb` as the dnu root process on amd64 under QEMU.
.amd64 = \(jc: build.JobCtx, budget: build.Cost, img: Image) vm.AMD64UResult {
	(amd64Task jc budget img {.none = {}})
}

/// amd64Checked runs `sb` like amd64, but fails the VM job unless the guest
/// exits with status 0.
.amd64Checked = \(jc: build.JobCtx, budget: build.Cost, img: Image) vm.AMD64UResult {
	(amd64Task jc budget img {.exitcode_in = "\0"})
}

riscv64Task = \(jc: build.JobCtx, budget: build.Cost, img: Image, check: vm.Check) vm.RISCV64UResult {
	parts = (taskParts jc budget img)
	task = (vm.RISCV64UTask {
		.thread     = (vm.riscv64Thread (parts 0) vm.stackTop)
		.mounts     = (parts 1)
		.check      = check
		.collect_fs = [(parts 2)]
	})
	(vm.riscv64_u jc budget task)
}

/// riscv64 is the riscv64 twin of amd64.
.riscv64 = \(jc: build.JobCtx, budget: build.Cost, img: Image) vm.RISCV64UResult {
	(riscv64Task jc budget img {.none = {}})
}

/// riscv64Checked is the riscv64 twin of amd64Checked.
.riscv64Checked = \(jc: build.JobCtx, budget: build.Cost, img: Image) vm.RISCV64UResult {
	(riscv64Task jc budget img {.exitcode_in = "\0"})
}

/// runAmd64 runs `sb` as the dnu root process on amd64 and returns its outcome.
.runAmd64 = \(jc: build.JobCtx, budget: build.Cost, sb: Sandbox) vm.AMD64UResult {
	(amd64 jc budget (sandboxAmd64 sb))
}

/// runAmd64Checked runs `sb` like runAmd64, but fails the VM job unless the
/// guest exits with status 0.
.runAmd64Checked = \(jc: build.JobCtx, budget: build.Cost, sb: Sandbox) vm.AMD64UResult {
	(amd64Checked jc budget (sandboxAmd64 sb))
}

/// runRiscv64 is the riscv64 twin of runAmd64.
.runRiscv64 = \(jc: build.JobCtx, budget: build.Cost, sb: Sandbox) vm.RISCV64UResult {
	(riscv64 jc budget (sandboxRiscv64 sb))
}

/// runRiscv64Checked is the riscv64 twin of runAmd64Checked.
.runRiscv64Checked = \(jc: build.JobCtx, budget: build.Cost, sb: Sandbox) vm.RISCV64UResult {
	(riscv64Checked jc budget (sandboxRiscv64 sb))
}

/// outputTree unwraps a run's captured output tree: the sandbox always
/// collects exactly one filesystem, mounted second (after the config blob).
.outputTree = \(r: vm.AMD64UResult) build.FS {
	fs_list = (r 1)
	first = (#listslot fs_list 0)
	(first 1)
}
