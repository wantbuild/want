// dnu is the spore binding for the guest-side layer: the `stdlib/dnu` Zig
// modules (a dnu kernel, its service layer, and the user library a guest
// program is built against) plus the executor interface for running a guest
// ELF as the dnu root process.
//
// The binding runs an ELF image under the vm.<arch>_u executor. The program is
// a dnu userspace program (built against `stdlib/dnu/user`), the `config` is
// the opaque scenario blob the program reads, and each mount is a service queue
// the host maps into guest RAM: `.fs` for a virtio-fs tree, `.http` for the
// request/response HTTP device backed by a granted `sys.http.HTTPClient`.
build = (#import "build")
vm    = (#import "vm")
str   = (#import "core:strings")

/// HttpLayout mirrors `stdlib/dnu/svc/http.zig`'s `Layout`: the shared region
/// one `.http` mount needs. The control block sits first, then the request
/// buffer, then the response buffer. The two constants must move together with
/// the Zig `Layout`.
.httpCtrlLen = (B64 4096)
.httpReqLen  = (B64 1048576)
.httpRespLen = (B64 1048576)
// httpLen is the sum of the three: 4096 + 1048576 + 1048576. Spore's #add is
// B32-only, so the total is spelled as a literal that must move with the parts.
.httpLen     = (B64 2101248)

/// Image is a dnu guest image: the ELF that becomes PID 1, the opaque scenario
/// config it reads, and the service queues the host maps into its address
/// space. The field order matches the host's `vm.AMD64UTask`.
.Image = (#Struct {
	.program = build.FS
	.config  = String
	.mounts  = (#List vm.Mount)
})

/// fsMount is one `.fs` service queue: a read-only lower plus a writable upper
/// the host captures as the run's output.
.fsMount = \(addr: B64, len: B64, lower: build.FS) vm.Mount {
	{.addr = addr .len = len .kind = {.fs = {}} .lower = (vm.some lower)}
}

/// fsMountEmpty is one `.fs` service queue with no lower: a fresh root the run
/// captures as its output.
.fsMountEmpty = \(addr: B64, len: B64) vm.Mount {
	{.addr = addr .len = len .kind = {.fs = {}} .lower = (vm.none)}
}

/// httpMount is one `.http` service queue, served through the host capability
/// `cap` and laid out as `HttpLayout` describes.
.httpMount = \(addr: B64, cap: (#Port Unit Unit)) vm.Mount {
	{.addr = addr .len = httpLen .kind = {.http = cap} .lower = (vm.none)}
}

/// AMD64 and RISCV64UTask alias the host's usermode task shape, so a builder
/// reads the types from one place.
.AMD64UTask   = vm.AMD64UTask
.RISCV64UTask = vm.RISCV64UTask

/// amd64 runs `img` as the dnu root process on amd64 under QEMU and returns its
/// VmResult.
.amd64 = \(jc: build.JobCtx, budget: build.Cost, img: Image) vm.VmResult {
	(vm.amd64_u jc budget (#cast vm.AMD64UTask img))
}

/// riscv64 is the riscv64 twin of amd64.
.riscv64 = \(jc: build.JobCtx, budget: build.Cost, img: Image) vm.VmResult {
	(vm.riscv64_u jc budget (#cast vm.RISCV64UTask img))
}

// Sandbox region layout. The guest reads the same offsets from `sandbox.Config`
// (`stdlib/dnu/user/sandbox.zig`), and the fs length is the executor's
// virtiofs `Layout.total` (the value `stdlib/linux` uses). Keep the four in
// step.
.fsOff       = (B32 1048576)
.fsLen       = (B32 2107024)
.httpOff     = (B32 3155600)
.httpCfgLen  = (B32 2101248)
.configMagic = (B32 1313961032) // "HDUN"
.configVer   = (B32 1)

// The mount addresses are the scenario base plus the offsets. Spore's #add is
// B32-only, so they are spelled as B64 literals: amd64 0x0300_0000 and riscv64
// 0x8110_0000, matching the boot's scenario_addr.
.fsAddrAmd64    = (B64 51380224)
.httpAddrAmd64  = (B64 53487248)
.fsAddrRiscv64  = (B64 2166358016)
.httpAddrRiscv64 = (B64 2168465040)

/// Sandbox is one run of a dnu guest program: the ELF, an optional read-only
/// lower for the fs mount, and an optional HTTP capability. The runner always
/// exposes the fs mount (an empty root when there is no lower) so the run has
/// an output to capture.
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

/// sandboxImage assembles the config and mounts for `sb`: one fs mount at
/// `fs_addr` (always) and one http mount at `http_addr` (when granted).
.sandboxImage = \(sb: Sandbox, fs_addr: B64, http_addr: B64) Image {
	lower  = sb.lower
	http   = sb.http
	fs_mount = (vm.Mount {
		.addr  = fs_addr
		.len   = (B64 2107024)
		.kind  = {.fs = {}}
		.lower = lower
	})
	http_mounts = (#match (#which http) {
		1 => (#cast (#List vm.Mount) [(httpMount http_addr (http 1))]),
		_ => (#cast (#List vm.Mount) []),
	})
	mounts = (#concat [fs_mount] http_mounts)

	{.program = sb.program .config = (mkConfig fsOff fsLen httpOff httpCfgLen) .mounts = mounts}
}

/// sandboxAmd64 is `sandboxImage` for the amd64 scenario layout.
.sandboxAmd64 = \(sb: Sandbox) Image {
	(sandboxImage sb fsAddrAmd64 httpAddrAmd64)
}

/// sandboxRiscv64 is `sandboxImage` for the riscv64 scenario layout.
.sandboxRiscv64 = \(sb: Sandbox) Image {
	(sandboxImage sb fsAddrRiscv64 httpAddrRiscv64)
}

/// runAmd64 runs `sb` as the dnu root process on amd64 and returns its
/// VmResult. The run's output is the fs upper: `(vm.outputTree result)`.
.runAmd64 = \(jc: build.JobCtx, budget: build.Cost, sb: Sandbox) vm.VmResult {
	(amd64 jc budget (sandboxAmd64 sb))
}

/// runRiscv64 is the riscv64 twin of runAmd64.
.runRiscv64 = \(jc: build.JobCtx, budget: build.Cost, sb: Sandbox) vm.VmResult {
	(riscv64 jc budget (sandboxRiscv64 sb))
}

/// outputTree unwraps a run's captured output tree.
.outputTree = \(r: vm.VmResult) build.FS {
	(vm.outputTree r)
}
