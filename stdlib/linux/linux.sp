build = (#import "build")
ns    = (#import "core:ns")
host  = (#import "host")
vm    = (#import "vm")
str   = (#import "core:strings")

/// Overlay is the payload of an overlay mount: the read-only lower layer and
/// the writable upper layer, each itself a mount source. They are carried as
/// AnyValues so MountSrc can nest without a recursive type.
.Overlay = (#Struct {
	.rlayer = AnyValue
	.wlayer = AnyValue
})

/// MountSrc is the tagged union of mount sources, matching CSpawnTask's
/// Mount.Src: a snapshot of an existing FS, a writable output capture, a fresh
/// empty_dir/procfs/sysfs/cgroup2fs/devpts, a tmpfs, a host-disk-backed drive,
/// a named shared cache, or an overlay of two other mount sources.
.MountSrc = (#TaggedUnion {
	.snapshot  = build.FS
	.output    = Unit
	.port      = host.FSPort
	.empty_dir = Unit
	.procfs    = Unit
	.sysfs     = Unit
	.cgroup2fs = Unit
	.devpts    = Unit
	.tmpfs     = B32
	.devnull   = Unit
	.devnodes  = Unit
	.drive     = B64
	.cache     = String
	.overlay   = Overlay
})

/// Mount pins a container path to a source. It is a Struct (as is every
/// nested task type now) so its descriptor cid-matches linux.cspawn's
/// annotated CSpawnTask at the host's unwrapAnyValue.
.Mount = (#Struct {
	.dst = String
	.src = MountSrc
})

/// NetworkConfig brings up one interface in the container's network
/// namespace. `name` is its interface name; `backend` (see host.NetBackend)
/// selects what it is connected to.
.NetworkConfig = (#Struct {
	.name    = String
	.backend = host.NetBackend
})

/// net builds the network config for the interface `name` with `backend`.
.net = \(name: String, backend: host.NetBackend) NetworkConfig {
	{.name = name .backend = backend}
}

/// loopback brings up the container's loopback interface. The interface must
/// be named "lo"; no capability port is needed.
.loopback = \() host.NetBackend {
	{.loopback = {}}
}

/// private creates an isolated interface that forwards nothing. No capability
/// port is needed.
.private = \() host.NetBackend {
	{.private = {}}
}

/// internet connects the interface to the host network through an internet
/// capability port.
.internet = \(cap: (#Port Unit Unit)) host.NetBackend {
	{.internet = cap}
}

/// netLogged connects the interface to a stream that receives a summary line
/// per packet, forwarding nothing.
.netLogged = \(sink: (#Port Unit Unit)) host.NetBackend {
	{.log = sink}
}

/// Input is how a process's stdin is wired, matching CSpawnTask.Input: closed,
/// attached to a port, connected to a port, or an open empty (/dev/null) stream.
.Input = (#TaggedUnion {
	.closed = Unit
	.attach = (#Port Unit Unit)
	.port   = (#Port Unit Unit)
	.empty  = Unit
})

/// Output is how a process's stdout/stderr is captured, matching
/// CSpawnTask.Output: closed, the job log, or a port.
.Output = (#TaggedUnion {
	.closed = Unit
	.log    = Unit
	.port   = (#Port Unit Unit)
})

/// CSpec is everything needed to spawn one process inside a new container. It
/// marshals directly onto the host's CSpawnTask: the init descriptor, its
/// argv/env/working directory, its mounts, and its stdin/stdout/stderr
/// plumbing. The field order mirrors linux.cspawn's input struct.
.CSpec = (#Struct {
	.init    = Init
	.args    = (#List String)
	.env     = (#List String)
	.wd      = String
	.mounts  = (#List Mount)
	.network = (#List NetworkConfig)
	.stdin   = Input
	.stderr  = Output
	.stdout  = Output
})

/// Init is what the container's main process executes: either the
/// executable's bytes as a flat single-file FS (memfd — exec'd from an
/// anonymous memfd, the original behavior), or an absolute path of an
/// executable already within the container root (exec'd after chroot, so
/// /proc/self/exe names a real, openable file — required by self re-execing
/// payloads like zig). The case order mirrors CSpawnTask.Init.
.Init = (#TaggedUnion {
	.memfd = build.FS
	.path  = String
})

/// initMemfd wraps a flat single-file FS as the container's init: the bytes
/// are copied into an anonymous memfd and exec'd.
.initMemfd = \(fs: build.FS) Init {
	{.memfd = fs}
}

/// initPath names an executable already within the container root as the
/// container's init.
.initPath = \(p: String) Init {
	{.path = p}
}

/// OutputRoot is the wantfs tree captured from the container's output mount,
/// or none when the task declared no output mount. The case order mirrors the
/// host's OutputRoot.
.OutputRoot = (#TaggedUnion {
	.none = Unit
	.root = build.FS
})

/// CSpawnResult is what a cspawn returns: the payload's exit code plus the
/// wantfs tree captured from the task's output mount, if any.
.CSpawnResult = (#Struct {
	.exit_code = B8
	.output    = OutputRoot
})

/// snapshot mounts an existing FS read-only, materialized into the container.
/// The materialization is cached by content, so constant snapshots are reused
/// across runs. To let a container write additions into a snapshot, compose an
/// overlay over it: `(linux.overlay (linux.snapshot base) upper)`.
.snapshot = \(root: build.FS) MountSrc {
	{.snapshot = root}
}

/// output mounts a fresh writable directory whose contents are captured back
/// into wantfs after the process exits.
.output = \() MountSrc {
	{.output = {}}
}

/// emptyDir mounts a fresh empty directory.
.emptyDir = \() MountSrc {
	{.empty_dir = {}}
}

/// tmpfs mounts a fresh tmpfs limited to `max_size` bytes. tmpfs is RAM, so
/// keep this for small, genuinely ephemeral state; use drive for real scratch.
.tmpfs = \(max_size: B32) MountSrc {
	{.tmpfs = max_size}
}

/// drive mounts a fresh empty directory backed by the host disk (created under
/// the job's runtime dir as `drive-<n>` and removed when the task ends). `size`
/// is the intended capacity in bytes (currently advisory). Unlike tmpfs, its
/// contents never occupy RAM, so large caches (e.g. a Zig build cache) live
/// here. A task may declare more than one drive; they are numbered in order.
.drive = \(size: B64) MountSrc {
	{.drive = size}
}

/// cache mounts the named shared cache volume. Whether it is hermetic (a fresh
/// empty directory each run) or persistent across runs is the host executor's
/// cache_mode, not the task's choice: name a cache when the program is willing
/// to reuse state across runs in exchange for speed. The name identifies the
/// volume and must be a simple name (letters, digits, `_`, `.`, `-`).
.cache = \(name: String) MountSrc {
	{.cache = name}
}

/// overlay mounts an overlayfs with `rlayer` as its read-only lower layer and
/// `wlayer` as its writable upper. It keeps the lower's snapshot caching while
/// sending additions to `wlayer`, which must be writable: a `drive` (host disk,
/// e.g. `(linux.drive 1073741824)`) or a `tmpfs` (small scratch). For example
/// `(linux.mount "/src" (linux.overlay (linux.snapshot src) (linux.drive 1073741824)))`.
/// `snapshot` may not be used as the upper, and `tmpfs` may not be used as the
/// lower.
.overlay = \(rlayer: MountSrc, wlayer: MountSrc) MountSrc {
	{.overlay = {.rlayer = (#anyValue rlayer) .wlayer = (#anyValue wlayer)}}
}

/// devNull binds the executor's /dev/null onto the container path: a null
/// device without a host path or port from the caller, so hermetic builds can
/// give their containers the /dev/null child processes require.
.devNull = \() MountSrc {
	{.devnull = {}}
}

/// procfs mounts a fresh procfs.
.procfs = \() MountSrc {
	{.procfs = {}}
}

/// sysfs mounts a fresh sysfs.
.sysfs = \() MountSrc {
	{.sysfs = {}}
}

/// cgroup2fs mounts a trimmed cgroup2 filesystem.
.cgroup2fs = \() MountSrc {
	{.cgroup2fs = {}}
}

/// devpts mounts a fresh devpts.
.devpts = \() MountSrc {
	{.devpts = {}}
}

/// devnodes binds the standard host device nodes (null, zero, full, random,
/// urandom) and mounts mqueue into dst (expected /dev); /dev/tty is bound to
/// /dev/null because the OCI default device set requires the path but the
/// host's controlling terminal must not leak into the container. A user
/// namespace cannot mknod device nodes or mount devtmpfs. See DESIGN.md.
.devnodes = \() MountSrc {
	{.devnodes = {}}
}

/// mount pins a source onto a container path.
.mount = \(dst: String, src: MountSrc) Mount {
	{.dst = dst .src = src}
}

/// portSrc binds a host directory behind a port (e.g. the "cwd" context
/// entry's host_rw port) as a mount source.
.portSrc = \(p: (#Port Unit Unit)) MountSrc {
	{.port = p}
}

/// mountPort binds the directory behind a host port onto a container path.
.mountPort = \(dst: String, p: (#Port Unit Unit)) Mount {
	(mount dst (portSrc p))
}

/// stdinClosed closes the process's stdin.
.stdinClosed = \() Input {
	{.closed = {}}
}

/// stdinNull gives the process an open, empty (/dev/null) stdin, for runtimes
/// that require standard descriptors to be open rather than closed.
.stdinNull = \() Input {
	{.empty = {}}
}

/// outputClosed closes a process output stream.
.outputClosed = \() Output {
	{.closed = {}}
}

/// outputLog captures a process output stream to the job log.
.outputLog = \() Output {
	{.log = {}}
}

/// stdin attaches a process's stdin to the system context's stdin port,
/// so the container inherits the host terminal's stdin.
.stdin = \(ctx: host.Ctx) Input {
	{.attach = (host.ctxPort ctx "stdin")}
}

/// stdout connects a process's stdout to the system context's stdout port.
.stdout = \(ctx: host.Ctx) Output {
	{.port = (host.ctxPort ctx "stdout")}
}

/// stderr connects a process's stderr to the system context's stderr port.
.stderr = \(ctx: host.Ctx) Output {
	{.port = (host.ctxPort ctx "stderr")}
}

/// run spawns the container described by cspec through the linux executor,
/// returning the CSpawnResult (exit code plus captured output). The spec is
/// sent as its annotated Struct: the host unwraps the matching CSpawnTask
/// Struct (its base Product is the same plain Product the spec would cast
/// to). Network interfaces come from the spec; `want run --net` additionally
/// attaches an observe-only interface at the executor.
.run = \(jc: build.JobCtx, cspec: CSpec) CSpawnResult {
	(runWith jc (build.budget jc) cspec)
}

/// runWith is run with an explicit resource ceiling for the container. The
/// wantfile's VM session runs under the build's full budget, so a caller that
/// knows the container needs less (a serial toolchain smoke, a rootfs unpack)
/// passes a smaller Cost here instead of handing the container the whole
/// machine.
.runWith = \(jc: build.JobCtx, budget: build.Cost, cspec: CSpec) CSpawnResult {
	(#unwrap CSpawnResult (build.await
		jc
		(build.spawn jc budget
		(build.SmallString "linux.cspawn")
		(#anyValue cspec)
		)
		))
}

/// fileAtPath pulls a single file out of a container FS/rootfs as a flat
/// single-file FS.
.fileAtPath = \(jc: build.JobCtx, root: build.FS, path: String) build.FS {
	(build.fileAt jc root path)
}

// -- usermode sandbox ------------------------------------------------------
//
// The usermode sandbox boots the linuxemu payload as PID 1 under dnu and serves
// one filesystem from want; linuxemu reads its guest through that filesystem
// and runs it. The config blob below carries the guest path, argv, and env; the
// service queue sits at a fixed page-aligned offset in the boot's scenario
// region.

// configMagic identifies the blob for linuxemu's main.zig, which checks it.
// It is the little-endian "SBNX" (0x584e4253) that main.zig's Config.magic
// spells; the two are a contract, so both must change together.
configMagic   = (B32 1481523795)
configVersion = (B32 1)
// queueOff and queueLen place and size the virtio-fs mount in the boot's
// scenario region (8 MiB). The offset is page aligned and well clear of the
// config text. The mount is the request ring followed by the request and
// response buffers, matching `dnu/svc.virtiofs.Layout` (which linuxemu reads
// and the sandbox host serves); 2107024 = 1680 ring + 2 * (1 MiB + 4096).
queueOff = (B32 1048576)
queueLen = (B32 2107024)
// queueLen64 is queueLen widened for the mount descriptor's length field.
queueLen64 = (B64 2107024)
// queueAddr<arch> is the queue's guest physical address: the arch's scenario
// base (0x0300_0000 on amd64, 0x8110_0000 on riscv64) plus queueOff.
queueAddrAmd64   = (B64 51380224)
queueAddrRiscv64 = (B64 2166358016)

nulJoinFrom = \(parts: (#List String), i: B32, acc: String) String {
	(#match (#eq i (#listlen parts)) {
		1 => acc,
		0 => (#apply self ((#Product (#List String) B32 String) {parts, (#add i 1), (str.appendByte (#concat acc (parts i)) (Byte 0))})),
	})
}

nulJoin = \(parts: (#List String)) String {
	(nulJoinFrom parts 0 "")
}

/// configHeader is the 48-byte little-endian linuxemu config header, built one
/// u32 at a time: magic, version, then guest path / argv / env offsets and
/// lengths, then the queue offset, length, and the (unused) net queue.
configHeader = \(guest_off: B32, guest_len: B32, argv_off: B32, argv_len: B32, env_off: B32, env_len: B32) String {
	z = (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 "" configMagic) configVersion) guest_off) guest_len) argv_off) argv_len) env_off) env_len) queueOff) queueLen) (B32 0)) (B32 0))

	z
}

/// sandboxConfig builds the linuxemu sandbox config: the header, then the guest
/// path, argv, and env.
.sandboxConfig = \(guest: String, argv: (#List String), env: (#List String)) String {
	guest_b   = guest
	argv_b    = (nulJoin argv)
	env_b     = (nulJoin env)
	guest_off = (B32 48)
	argv_off  = (#add guest_off (str.len guest_b))
	env_off   = (#add argv_off (str.len argv_b))

	(#concat (configHeader guest_off (str.len guest_b) argv_off (str.len argv_b) env_off (str.len env_b)) (#concat (#concat guest_b argv_b) env_b))
}

/// sandboxFS assembles the vm.<arch>_u task from a whole rootfs: the prebuilt
/// `payload` as PID 1, the config blob naming `guest`, and one filesystem
/// whose read-only tree is `rootfs`. The guest path is absolute inside that
/// tree, so a caller that mounts a toolchain and a source tree can name any
/// executable in it, not just a single file. `queue_addr` is the queue's guest
/// physical address.
.sandboxFS = \(jc: build.JobCtx, arch: String, queue_addr: B64, payload: build.FS, rootfs: build.FS, guest: String, argv: (#List String), env: (#List String)) AnyValue {
	prog = (build.fileAt jc payload (#concat "bin/linuxemu-" arch))
	cfg  = (sandboxConfig guest argv env)
	task = (#cast vm.AMD64UTask {
		.program = prog
		.config  = cfg
		.mounts  = [
			{.addr = queue_addr .len = queueLen64 .kind = {.fs = {}} .lower = (vm.some rootfs)},
		]
	})

	(#anyValue task)
}

/// sandbox assembles the vm.<arch>_u task: the prebuilt `payload` as PID 1, the
/// config blob, and one filesystem whose read-only tree holds the guest ELF at
/// `/app`. `queue_addr` is the queue's guest physical address.
.sandbox = \(jc: build.JobCtx, arch: String, queue_addr: B64, payload: build.FS, guest: String, elf: build.FS, argv: (#List String), env: (#List String)) AnyValue {
	(sandboxFS jc arch queue_addr payload (build.fsAssemble jc [(build.ent "app" elf)]) guest argv env)
}

/// amd64_u runs the usermode sandbox for an amd64 guest.
.amd64_u = \(jc: build.JobCtx, budget: build.Cost, payload: build.FS, guest: String, elf: build.FS, argv: (#List String), env: (#List String)) vm.VmResult {
	(vm.amd64_u jc budget (sandbox jc "amd64" queueAddrAmd64 payload guest elf argv env))
}

/// riscv64_u runs the usermode sandbox for a riscv64 guest.
.riscv64_u = \(jc: build.JobCtx, budget: build.Cost, payload: build.FS, guest: String, elf: build.FS, argv: (#List String), env: (#List String)) vm.VmResult {
	(vm.riscv64_u jc budget (sandbox jc "riscv64" queueAddrRiscv64 payload guest elf argv env))
}

/// amd64_u_fs runs the usermode sandbox for an amd64 guest named by an
/// absolute path in a whole `rootfs`.
.amd64_u_fs = \(jc: build.JobCtx, budget: build.Cost, payload: build.FS, rootfs: build.FS, guest: String, argv: (#List String), env: (#List String)) vm.VmResult {
	(vm.amd64_u jc budget (sandboxFS jc "amd64" queueAddrAmd64 payload rootfs guest argv env))
}

/// riscv64_u_fs runs the usermode sandbox for a riscv64 guest named by an
/// absolute path in a whole `rootfs`.
.riscv64_u_fs = \(jc: build.JobCtx, budget: build.Cost, payload: build.FS, rootfs: build.FS, guest: String, argv: (#List String), env: (#List String)) vm.VmResult {
	(vm.riscv64_u jc budget (sandboxFS jc "riscv64" queueAddrRiscv64 payload rootfs guest argv env))
}
