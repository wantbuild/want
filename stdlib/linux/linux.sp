build = (#import "build")
ns    = (#import "core:ns")
host  = (#import "host")
vm    = (#import "vm")
str   = (#import "core:strings")

/// Pinned Alpine 3.23.2 netboot initramfs, audited against the bytes fetched.
/// The versioned netboot-3.23.2/ directory is immutable; the unversioned
/// netboot/ path moves with each point release and must not be pinned. initrd
/// keeps using this base for callers that pin their own Alpine kernel (for
/// example the network smoke); machine-mode tasks boot the tuned kernel below
/// with the much smaller minimalInitrd.
alpineInitramfsURL  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/netboot-3.23.2/initramfs-virt"
alpineInitramfsHash = (B256 @009d84748e9b52d58da2707b0157c6d4214089d7cd44af54407fc28727adf9c2)

/// Tuned amd64 guest kernel: Cloud Hypervisor's released x86_64 vmlinux, a
/// Linux kernel built specifically for virtualization with virtio-pci,
/// virtio-fs (FUSE), virtio-blk, virtio-net, virtio-console, ext4, tmpfs, and
/// the 8250 serial console built in. Booting this kernel with a tiny busybox
/// initramfs reaches /init in about a second under KVM, versus roughly five
/// seconds for Alpine's generic netboot kernel and full initramfs. The ELF
/// image is pinned by hash and fetched by download.file; no host container is
/// involved. (The upstream project publishes this artifact at
/// https://github.com/cloud-hypervisor/linux.)
kernelURL  = "https://github.com/cloud-hypervisor/linux/releases/download/ch-release-v7.2.8-20261209/vmlinux-x86_64"
kernelHash = (B256 @d85f99f955785774eb3630523011ea625e12f07f90bffa0cdbf2fe14f3bbd090)

/// kernel downloads the pinned tuned amd64 guest kernel as a flat single-file
/// FS.
.kernel = \(jc: build.JobCtx) build.FS {
	(build.downloadFile jc {
		.urls        = [kernelURL]
		.hash        = kernelHash
		.algo        = build.HashAlgo.SHA256
		.compression = build.CompressionFormat.NONE
	})
}

/// busyboxStaticURL/busyboxStaticHash pin the statically linked Alpine
/// busybox package used for both the guest initramfs and the minimal guest
/// root. busybox supplies sh and the utilities an init script needs without a
/// libc or the rest of a distribution rootfs.
busyboxStaticURL  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/busybox-static-1.37.0-r33.apk"
busyboxStaticHash = (B256 @f853c33a50f117a2f60ea40eb5cb3c9b55b2e85e2cb415202deeec953bd26be2)

/// busybox returns the static busybox executable as a flat single-file FS.
.busybox = \(jc: build.JobCtx) build.FS {
	pkg = (build.downloadTree jc {
		.urls        = [busyboxStaticURL]
		.hash        = busyboxStaticHash
		.algo        = build.HashAlgo.SHA256
		.format      = build.ArchiveFormat.APK
		.compression = build.CompressionFormat.NONE
	})

	(build.fileAt jc pkg "bin/busybox.static")
}

/// busyboxTree is the minimal shell tree shared by every machine-mode guest:
/// /bin/busybox and /bin/sh both carry the static busybox binary. Lay this
/// under a per-task /init or /run.sh tree, or mount it as the root's lower.
.busyboxTree = \(jc: build.JobCtx) build.FS {
	bb = (busybox jc)

	(build.fsAssemble jc [
		(build.ent "bin/busybox" bb),
		(build.ent "bin/sh" bb),
	])
}

/// minimalInitrd assembles a minimal guest initramfs for the tuned kernel: the
/// static busybox tree with `overlay` merged over it (later wins), typically
/// holding /init and any script it runs, serialized as an uncompressed newc
/// CPIO archive. The tuned kernel has its drivers built in, so no modules are
/// needed. No host container is involved.
.minimalInitrd = \(jc: build.JobCtx, overlay: build.FS) build.FS {
	base = (busyboxTree jc)
	tree = (build.merge jc [base, overlay])

	(build.cpio jc tree)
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
		.urls        = [alpineInitramfsURL]
		.hash        = alpineInitramfsHash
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
		.urls        = [alpineInitramfsURL]
		.hash        = alpineInitramfsHash
		.algo        = build.HashAlgo.SHA256
		.compression = build.CompressionFormat.GZIP
	})

	(build.uncpio jc initram)
}

/// arm64KernelURL/arm64InitramfsURL pin the aarch64 Alpine netboot input, the
/// arm64 counterpart of the x86 netboot inputs. They are the same release, so
/// the initramfs's modules match the kernel.
arm64KernelURL     = "https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/aarch64/netboot-3.23.2/vmlinuz-virt"
arm64KernelHash    = (B256 @7bb44b5d23d22f371564a7cf97726748a38290f5dae18cc8f97045b09405081e)
arm64InitramfsURL  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/aarch64/netboot-3.23.2/initramfs-virt"
arm64InitramfsHash = (B256 @9b2ec07c261668fcdadfd93ffbf768d495ade20a565ae49b94bb72868f41aad9)

/// arm64Kernel downloads the pinned aarch64 Alpine netboot kernel.
.arm64Kernel = \(jc: build.JobCtx) build.FS {
	(build.downloadFile jc {
		.urls        = [arm64KernelURL]
		.hash        = arm64KernelHash
		.algo        = build.HashAlgo.SHA256
		.compression = build.CompressionFormat.NONE
	})
}

/// arm64Initrd is `initrd` over the aarch64 netboot base.
.arm64Initrd = \(jc: build.JobCtx, overlay: build.FS) build.FS {
	initram = (build.downloadFile jc {
		.urls        = [arm64InitramfsURL]
		.hash        = arm64InitramfsHash
		.algo        = build.HashAlgo.SHA256
		.compression = build.CompressionFormat.GZIP
	})
	base    = (build.uncpio jc initram)
	tree    = (build.merge jc [base, overlay])

	(build.cpio jc tree)
}

// ---- guest test fixtures ------------------------------------------------
//
// The vm executor's guest tests read a kernel and initramfs from the
// WANT_TEST_VM_* variables and skip when any is unset. These procs supply the
// pinned Alpine netboot images plus small /init overlays that drive the
// behavior each test looks for, as a tree a caller mounts and an env list it
// appends. They live here, next to kernel/initrd, so a test target names one
// proc instead of carrying the fixtures itself.

/// GuestTests is the tree `testGuests` returns and the WANT_TEST_VM_*
/// environment that names each file under the caller's mount point.
.GuestTests = (#Struct {
	.files = build.FS
	.env   = (#List String)
})

poweroffInit = (String `#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null
poweroff -f
`)

holdInit = (String `#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null
echo "want-hold-ready" > /dev/console 2>/dev/null || echo "want-hold-ready"
exec sleep 3600
`)

consoleInit = (String `#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null
mkdir -p /dev/pts /dev/shm /dev/mqueue 2>/dev/null
for m in virtio virtio_ring virtio_pci virtio_console; do modprobe $m 2>/dev/null; done
stdin_dev=; stdout_dev=; stderr_dev=
for a in 1 2 3 4 5 6 7 8 9 10; do
  for p in /sys/class/virtio-ports/*; do
    [ -e "$p/name" ] || continue
    n=$(cat "$p/name" 2>/dev/null) || continue
    case "$n" in
      stdin) stdin_dev="/dev/${p##*/}";;
      stdout) stdout_dev="/dev/${p##*/}";;
      stderr) stderr_dev="/dev/${p##*/}";;
    esac
  done
  [ -n "$stdout_dev" ] && [ -n "$stderr_dev" ] && break
  sleep 0.1
done
[ -n "$stdout_dev" ] && echo "stdout-line" > "$stdout_dev"
[ -n "$stderr_dev" ] && echo "stderr-line" > "$stderr_dev"
poweroff -f
`)

netInit = (String `#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null
for m in virtio virtio_ring virtio_pci virtio_net; do modprobe $m 2>/dev/null; done
ip link set eth0 up 2>/dev/null
ip addr add 10.0.2.15/24 dev eth0 2>/dev/null
sleep 1
poweroff -f
`)

// mmioInit mounts the fs share the arm64 virtio-mmio test declares and writes
// its result, then powers off. The Alpine kernels reject the writeback option,
// so it tries it and falls back.
mmioInit = (String `#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null
modprobe virtio_mmio 2>/dev/null
modprobe fuse 2>/dev/null
modprobe virtiofs 2>/dev/null
mkdir -p /mnt
if mount -t virtiofs -o writeback root /mnt 2>/dev/null || mount -t virtiofs root /mnt; then
  if [ -f /mnt/in/hello.txt ]; then
    echo "mmio result" > /mnt/out/result.txt
  fi
  sync
fi
poweroff -f
`)

/// overlayOf assembles a one-entry overlay tree holding `/init` = `script`.
overlayOf = \(jc: build.JobCtx, script: String) build.FS {
	(build.fsAssemble jc [
		(build.ent "init" (build.file jc script 0o100755)),
	])
}

/// testGuests builds the kernel/initramfs tree the guest tests read and the
/// WANT_TEST_VM_* environment that names each file under `dir`.
.testGuests = \(jc: build.JobCtx, dir: String) GuestTests {
	files = (build.fsAssemble jc [
		(build.ent "vmlinuz" (kernel jc)),
		(build.ent "initramfs" (initrd jc (overlayOf jc poweroffInit))),
		(build.ent "hold-initramfs" (initrd jc (overlayOf jc holdInit))),
		(build.ent "console-initramfs" (initrd jc (overlayOf jc consoleInit))),
		(build.ent "net-initramfs" (initrd jc (overlayOf jc netInit))),
		(build.ent "arm64-vmlinuz" (arm64Kernel jc)),
		(build.ent "arm64-initramfs" (arm64Initrd jc (overlayOf jc poweroffInit))),
		(build.ent "arm64-mmio-initramfs" (arm64Initrd jc (overlayOf jc mmioInit))),
	])
	env   = [
		(#concat "WANT_TEST_VM_KERNEL=" (#concat dir "/vmlinuz")),
		(#concat "WANT_TEST_VM_INITRD=" (#concat dir "/initramfs")),
		(#concat "WANT_TEST_VM_HOLD_INITRD=" (#concat dir "/hold-initramfs")),
		(#concat "WANT_TEST_VM_CONSOLE_INITRD=" (#concat dir "/console-initramfs")),
		(#concat "WANT_TEST_VM_NET_INITRD=" (#concat dir "/net-initramfs")),
		(#concat "WANT_TEST_VM_ARM64_KERNEL=" (#concat dir "/arm64-vmlinuz")),
		(#concat "WANT_TEST_VM_ARM64_INITRD=" (#concat dir "/arm64-initramfs")),
		(#concat "WANT_TEST_VM_ARM64_MMIO_INITRD=" (#concat dir "/arm64-mmio-initramfs")),
	]

	(GuestTests {
		.files = files
		.env   = env
	})
}

/// Overlay is the payload of an overlay mount: the read-only lower layer and
/// the writable upper layer, each itself a mount source. They are carried as
/// AnyValues so MountSrc can nest without a recursive type.
.Overlay = (#Struct {
	.rlayer = AnyValue
	.wlayer = AnyValue
})

/// MountSrc is the tagged union of mount sources the VM mapping reads:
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

/// Mount pins a container path to a source.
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

/// Input is how a process's stdin is wired: closed,
/// attached to a port, connected to a port, or an open empty (/dev/null) stream.
.Input = (#TaggedUnion {
	.closed = Unit
	.attach = (#Port Unit Unit)
	.port   = (#Port Unit Unit)
	.empty  = Unit
})

/// Output is how a process's stdout/stderr is captured: closed, the job log,
/// or a port.
.Output = (#TaggedUnion {
	.closed = Unit
	.log    = Unit
	.port   = (#Port Unit Unit)
})

/// CSpec is everything needed to run one process in a container: the init
/// descriptor, its argv/env/working directory, its mounts, and its
/// stdin/stdout/stderr plumbing. The VM mapping turns it into a vm.AMD64Task.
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
/// payloads like zig).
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

/// CSpawnResult is what a run returns: the payload's exit code plus the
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

// -- machine-mode VM backend -----------------------------------------------

sq1 = (str.appendByte "" (Byte 39))
quotEscape = (str.appendByte (str.appendByte (str.appendByte (str.appendByte "" (Byte 39)) (Byte 92)) (Byte 39)) (Byte 39))

shellEscapeFrom = \(s: String, i: B32, n: B32, acc: String) String {
	rest = (#match (s i) {
		39 => (#concat acc quotEscape),
		_  => (str.appendByte acc (s i)),
	})

	(#match i {
		n => acc,
		_ => (#apply self ((#Product String B32 B32 String) {s, (#add i 1), n, rest})),
	})
}

shellQuote = \(s: String) String {
	inner = (shellEscapeFrom s 0 (str.len s) "")

	(#concat sq1 (#concat inner sq1))
}

shellEnvLine = \(e: String) String {
	(#flatten (#list ["export ", (shellQuote e), "\n"]))
}

runScript = \(cspec: CSpec) String {
	init = (cspec 0)
	arg0 = (#match (#which init) {
		0 => "/tmp/.want-init",
		1 => (init 1),
	})
	prep = (#match (#which init) {
		0 => "",
		1 => "",
	})
	args = (#flatten (#map cspec.args \(a: String) String {(#flatten (#list [" ", (shellQuote a)]))}))
	env  = (#flatten (#map cspec.env \(e: String) String {(shellEnvLine e)}))

	(#flatten (#list [
		"#!/bin/sh\n",
		"cd ", (shellQuote cspec.wd), "\n",
		env,
		prep,
		"set --", args, "\n",
		"shift 1 2>/dev/null || true\n",
		"exec ", (shellQuote arg0), " \"$@\"\n",
	]))
}

specTree = \(jc: build.JobCtx, cspec: CSpec) build.FS {
	init = (cspec 0)

	(#match (#which init) {
		0 => (build.fsAssemble jc [(build.ent "run.sh" (build.file jc (runScript cspec) 0o100755)) (build.ent "init.bin" (#cast build.FS (init 0)))]),
		1 => (build.fsAssemble jc [(build.ent "run.sh" (build.file jc (runScript cspec) 0o100755))]),
	})
}

snapshotFS = \(src: MountSrc) (#Sum Unit build.FS) {
	(#match (#which src) {
		0 => (vm.some (src 0)),
		_ => (vm.none),
	})
}

overlayLower = \(o: Overlay) (#Sum Unit build.FS) {
	r = (#unwrap MountSrc o.rlayer)

	(snapshotFS r)
}

srcFS = \(src: MountSrc) (#Sum Unit build.FS) {
	(#match (#which src) {
		0 => (vm.some (src 0)),
		13 => (overlayLower (src 13)),
		_ => (vm.none),
	})
}

isRootMount = \(m: Mount) #Bit {
	(#eq m.dst "/")
}

filterFirst = \(xs: (#List Mount), dflt: Mount) Mount {
	(#match (#listlen xs) {
		0 => dflt,
		_ => (xs 0),
	})
}

rootFS = \(jc: build.JobCtx, cspec: CSpec) build.FS {
	roots = (#filter cspec.mounts isRootMount)
	root  = (filterFirst roots (mount "/" (emptyDir)))
	lower = (srcFS root.src)

	(#match (#which lower) {
		1 => (lower 1),
		0 => (initramfsTree jc),
	})
}

vmPrelude = (String `#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mkdir -p /proc /sys /dev /tmp /run
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null
for m in virtio virtio_ring virtio_pci virtio_console virtio_net virtiofs fuse overlay; do modprobe $m 2>/dev/null; done
{ echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6; } 2>/dev/null
ip link set lo up 2>/dev/null
ip link set eth0 up 2>/dev/null
ip addr add 10.0.2.15/24 dev eth0 2>/dev/null
ip route add default via 10.0.2.2 2>/dev/null
stdin_dev=; stdout_dev=; stderr_dev=
for a in 1 2 3 4 5 6 7 8 9 10; do
  for p in /sys/class/virtio-ports/*; do [ -e "$p/name" ] || continue; n=$(cat "$p/name" 2>/dev/null) || continue; case "$n" in stdin) stdin_dev="/dev/${p##*/}";; stdout) stdout_dev="/dev/${p##*/}";; stderr) stderr_dev="/dev/${p##*/}";; esac; done
  [ -n "$stdout_dev" ] && [ -n "$stderr_dev" ] && break; sleep 0.1
done
if [ -n "$stdin_dev" ]; then exec 0<"$stdin_dev"; else exec 0</dev/null; fi
if [ -n "$stdout_dev" ]; then exec 1>"$stdout_dev"; else exec 1>/dev/null; fi
if [ -n "$stderr_dev" ]; then exec 2>"$stderr_dev"; else exec 2>/dev/null; fi
mkdir -p /newroot
if ! mount -t virtiofs -o writeback root /newroot 2>/dev/null; then
  if ! mount -t virtiofs root /newroot 2>/dev/null; then
    printf 'WANT-EXIT:125\n' > /dev/console 2>/dev/null || printf 'WANT-EXIT:125\n' > /dev/ttyS0
    sync
    poweroff -f
  fi
fi
mkdir -p /newroot/proc /newroot/sys /newroot/dev /newroot/dev/pts /newroot/dev/shm /newroot/dev/mqueue /newroot/tmp /newroot/run /newroot/etc /newroot/sys/fs/cgroup /newroot/.oldroot
mount --bind /proc /newroot/proc 2>/dev/null
mount --bind /sys /newroot/sys 2>/dev/null
mount --bind /dev /newroot/dev 2>/dev/null
mount -t devpts devpts /newroot/dev/pts 2>/dev/null
mount -t tmpfs tmpfs /newroot/dev/shm 2>/dev/null
mount -t cgroup2 none /newroot/sys/fs/cgroup 2>/dev/null
mount -t mqueue mqueue /newroot/dev/mqueue 2>/dev/null
if [ -f /newroot/init.bin ]; then cp /newroot/init.bin /newroot/tmp/.want-init 2>/dev/null; chmod 755 /newroot/tmp/.want-init 2>/dev/null; fi
rm -f /newroot/etc/resolv.conf 2>/dev/null
printf 'nameserver 1.1.1.1\n' > /newroot/etc/resolv.conf 2>/dev/null
# Keep the initramfs busybox reachable for sync/poweroff, then pivot_root
# rather than chroot: a chrooted root cannot unshare a user namespace, which
# breaks nested containers (nnc spawn, podman-in-container).
exec 8< /
mount --make-rprivate / 2>/dev/null
cd /newroot
pivot_root . .oldroot
umount -l /.oldroot 2>/dev/null
rmdir /.oldroot 2>/dev/null
BB=/proc/self/fd/8/bin/busybox
/bin/sh /run.sh &
child=$!
wait "$child"
status=$?
printf 'WANT-EXIT:%s\n' "$status" > /dev/console 2>/dev/null || printf 'WANT-EXIT:%s\n' "$status" > /dev/ttyS0
$BB sync 2>/dev/null || sync 2>/dev/null
$BB poweroff -f 2>/dev/null || poweroff -f
`)

isGuestMount = \(m: Mount) #Bit {
	src = m.src

	(#match (#which src) {
		3 => 1, 4 => 1, 5 => 1, 6 => 1, 7 => 1, 8 => 1, 9 => 1, 10 => 1,
		_ => 0,
	})
}

fsMountOf = \(jc: build.JobCtx, m: Mount) (#List vm.FSMount) {
	src = m.src

	(#match (#which src) {
		0  => [(vm.mount m.dst (vm.snapshot (src 0)))],
		1  => [(vm.mount m.dst (vm.output (vm.none) (B64 8589934592)))],
		2  => [(vm.mount m.dst (vm.port (src 2)))],
		3  => [(vm.mount m.dst (vm.drive (vm.none) (B64 0)))],
		8  => [(vm.mount m.dst (vm.drive (vm.none) (B64 4294967296)))],
		11 => [(vm.mount m.dst (vm.drive (vm.none) (src 11)))],
		12 => [(vm.mount m.dst (vm.cache (vm.none) (src 12)))],
		13 => [(vm.mount m.dst (vm.drive (srcFS (#unwrap MountSrc ((src 13) 0))) (B64 8589934592)))],
		_  => [(vm.mount m.dst (vm.snapshot (build.emptyDir jc)))],
	})
}

vmDiskMounts = \(jc: build.JobCtx, mounts: (#List Mount)) (#List vm.FSMount) {
	disk = (#filter mounts \(m: Mount) #Bit {
		(#match (isRootMount m) {
			1 => 0,
			0 => (#match (isGuestMount m) {1 => 0, 0 => 1}),
		})
	})

	(#flatten (#map disk \(m: Mount) (#List vm.FSMount) {(fsMountOf jc m)}))
}

vmNet = \(n: NetworkConfig) vm.Network {
	(#cast vm.Network n)
}

vmNetDevices = \(net: (#List NetworkConfig)) (#List vm.DeviceMount) {
	(#map net \(n: NetworkConfig) vm.DeviceMount {(vm.netDevice (vmNet n))})
}

vmCharIn = \(i: Input) (#List vm.DeviceMount) {
	(#match (#which i) {
		1 => [(vm.charDevice "stdin" {.port = (i 1)})],
		2 => [(vm.charDevice "stdin" {.port = (i 2)})],
		_ => [],
	})
}

vmCharOut = \(name: String, o: Output) (#List vm.DeviceMount) {
	(#match (#which o) {
		1 => [(vm.charDevice name {.log = name})],
		2 => [(vm.charDevice name {.port = (o 2)})],
		_ => [],
	})
}

vmCharDevices = \(cspec: CSpec) (#List vm.DeviceMount) {
	(#concat
		(vmCharIn cspec.stdin)
		(#concat
			(vmCharOut "stdout" cspec.stdout)
			(vmCharOut "stderr" cspec.stderr)))
}

digitOf = \(b: Byte) B32 {
	(#match b {
		48 => 0, 49 => 1, 50 => 2, 51 => 3, 52 => 4,
		53 => 5, 54 => 6, 55 => 7, 56 => 8, 57 => 9,
		_  => 255,
	})
}

mul10 = \(x: B32) B32 {
	x2 = (#add x x)
	x4 = (#add x2 x2)
	x8 = (#add x4 x4)
	(#add x8 x2)
}

parseDigits = \(s: String, i: B32, n: B32, acc: B32) B32 {
	(#match i {
		n => acc,
		_ => {
			d = (digitOf (s i))
			(#match d {
				255 => acc,
				_ => (#apply self ((#Product String B32 B32 B32) {s, (#add i 1), n, (#add (mul10 acc) d)})),
			})
		},
	})
}

parseExit = \(s: String) B8 {
	marker = "WANT-EXIT:"
	idx    = (str.index s marker)
	code   = (#match (#which idx) {
		1 => {
			start = (#add (idx 1) (str.len marker))
			(parseDigits s start (str.len s) 0)
		},
		_ => (B32 1),
	})
	(#match code {
		0 => (B8 0),
		_ => (B8 1),
	})
}

vmResultRoot = \(cspec: CSpec, vres: vm.VmResult) OutputRoot {
	outs = (#filter cspec.mounts \(m: Mount) #Bit {
		src = m.src

		(#match (#which src) {1 => 1, _ => 0})
	})

	(#match (#listlen outs) {
		0 => (OutputRoot {.none = {}}),
		_ => (OutputRoot {.root = (vm.outputTree vres 0)}),
	})
}

/// outputSelFrom scans the container's mounts, collecting the device index of
/// every output mount. Device 0 is the merged root; each non-root,
/// non-guest mount follows in order, so `dev` starts at 1 and counts only
/// those.
outputSelFrom = \(mounts: (#List Mount), i: B32, dev: B32, acc: (#List vm.Output)) (#List vm.Output) {
	n = (#listlen mounts)
	(#match i {
		n => acc,
		_ => {
			m = (mounts i)
			is_disk = (#match (isRootMount m) {
				1 => (B32 0),
				0 => (#match (isGuestMount m) {1 => (B32 0), 0 => (B32 1)}),
			})
			next = (#match is_disk {
				1 => (#match (#which m.src) {
					1 => (#concat acc (#list [(vm.Output {.index = dev})])),
					_ => acc,
				}),
				_ => acc,
			})
			(#apply self ((#Product (#List Mount) B32 B32 (#List vm.Output)) {mounts, (#add i 1), (#add dev is_disk), next}))
		},
	})
}

vmOutputs = \(mounts: (#List Mount)) (#List vm.Output) {
	(outputSelFrom mounts 0 1 [])
}

vmTask = \(jc: build.JobCtx, cspec: CSpec) vm.AMD64Task {
	devs = (#concat
		(#concat
			(vm.fsDevice (#concat [(vm.mount "/" (vm.drive (vm.some (build.merge jc [(rootFS jc cspec), (specTree jc cspec)])) (B64 0)))] (vmDiskMounts jc cspec.mounts)))
			(vmNetDevices cspec.network))
		(vmCharDevices cspec))
	{.kernel = (kernel jc) .kargs = [] .initrd = (vm.some (minimalInitrd jc (build.fsAssemble jc [(build.ent "init" (build.file jc vmPrelude 0o100755))]))) .devices = devs .qemu_stdout = {.log = "vmm"} .qemu_stderr = {.log = "vmm"} .outputs = (vmOutputs cspec.mounts)}
}

/// amd64Task builds the machine-mode VM task for cspec, for callers that need
/// to spawn it directly (for example to collect its job logs).
.amd64Task = \(jc: build.JobCtx, cspec: CSpec) vm.AMD64Task {
	(vmTask jc cspec)
}

/// amd64 runs an amd64 container through the machine-mode VM executor.
.amd64 = \(jc: build.JobCtx, budget: build.Cost, cspec: CSpec) CSpawnResult {
	task    = (vmTask jc cspec)
	id      = (build.spawn jc budget (build.SmallString "vm.amd64") (#anyValue task))
	vres    = (#unwrap vm.VmResult (build.await jc id))
	// Force the await before reading the job's console: Spore bindings are
	// lazy, and the result fields are evaluated in declaration order.
	_ = vres
	console = (build.collectJobLogs jc id (build.SmallString "console"))

	(CSpawnResult {
		.exit_code = (parseExit console)
		.output    = (vmResultRoot cspec vres)
	})
}

/// amd64_cspawn is the legacy name for amd64, kept as an alias.
.amd64_cspawn = \(jc: build.JobCtx, budget: build.Cost, cspec: CSpec) CSpawnResult {
	(amd64 jc budget cspec)
}

/// amd64_cspawn_tree is the legacy output-tree-only name for amd64.
.amd64_cspawn_tree = \(jc: build.JobCtx, budget: build.Cost, cspec: CSpec) build.FS {
	res = (amd64 jc budget cspec)
	((res 1) 1)
}

/// fileAtPath pulls a single file out of a container FS/rootfs as a flat
/// single-file FS.
.fileAtPath = \(jc: build.JobCtx, root: build.FS, path: String) build.FS {
	(build.fileAt jc root path)

}
