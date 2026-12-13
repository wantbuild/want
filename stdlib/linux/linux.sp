build = (#import "build")
ns    = (#import "core:ns")
host  = (#import "host")
vm    = (#import "vm")
str   = (#import "core:strings")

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

/// arm64KernelURL/arm64InitramfsURL pin the aarch64 Alpine netboot input, the
/// arm64 counterpart of kernelURL/initramfsURL. They are the same release, so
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

consoleInit = (String `#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null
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
		(build.ent "console-initramfs" (initrd jc (overlayOf jc consoleInit))),
		(build.ent "net-initramfs" (initrd jc (overlayOf jc netInit))),
		(build.ent "arm64-vmlinuz" (arm64Kernel jc)),
		(build.ent "arm64-initramfs" (arm64Initrd jc (overlayOf jc poweroffInit))),
		(build.ent "arm64-mmio-initramfs" (arm64Initrd jc (overlayOf jc mmioInit))),
	])
	env   = [
		(#concat "WANT_TEST_VM_KERNEL=" (#concat dir "/vmlinuz")),
		(#concat "WANT_TEST_VM_INITRD=" (#concat dir "/initramfs")),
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
		"shift 2>/dev/null || true\n",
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
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null
for m in virtio virtio_ring virtio_pci virtio_console virtio_net virtiofs fuse overlay; do modprobe $m 2>/dev/null; done
echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null
ip link set eth0 up 2>/dev/null
ip addr add 10.0.2.15/24 dev eth0 2>/dev/null
ip route add default via 10.0.2.2 2>/dev/null
stdin_dev=; stdout_dev=; stderr_dev=
for a in 1 2 3 4 5 6 7 8 9 10; do
  for p in /sys/class/virtio-ports/*; do [ -e "$p/name" ] || continue; n=$(cat "$p/name" 2>/dev/null) || continue; case "$n" in stdin) stdin_dev="/dev/${p##*/}";; stdout) stdout_dev="/dev/${p##*/}";; stderr) stderr_dev="/dev/${p##*/}";; esac; done
  [ -n "$stdout_dev" ] && [ -n "$stderr_dev" ] && break; sleep 0.1
done
[ -n "$stdin_dev" ] && exec 0<"$stdin_dev"
[ -n "$stdout_dev" ] && exec 1>"$stdout_dev"
[ -n "$stderr_dev" ] && exec 2>"$stderr_dev"
mkdir -p /newroot
mount -t virtiofs -o writeback root /newroot 2>/dev/null || mount -t virtiofs root /newroot || echo "prelude: root mount FAILED"
mkdir -p /newroot/proc /newroot/sys /newroot/dev /newroot/dev/pts /newroot/tmp /newroot/run
mount --move /proc /newroot/proc 2>/dev/null
mount --move /sys /newroot/sys 2>/dev/null
mount --bind /dev /newroot/dev 2>/dev/null
mount -t devpts devpts /newroot/dev/pts 2>/dev/null
mount -t tmpfs tmpfs /newroot/tmp 2>/dev/null
mount -t tmpfs tmpfs /newroot/run 2>/dev/null
if [ -f /newroot/init.bin ]; then cp /newroot/init.bin /newroot/tmp/.want-init 2>/dev/null; chmod 755 /newroot/tmp/.want-init 2>/dev/null; fi
mkdir -p /newroot/etc 2>/dev/null
rm -f /newroot/etc/resolv.conf 2>/dev/null
printf 'nameserver 1.1.1.1\n' > /newroot/etc/resolv.conf 2>/dev/null
cd /newroot
chroot . /run.sh
status=$?
if [ "$status" = "0" ]; then
	sync
	poweroff -f
fi
exit "$status"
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

vmNet = \(n: NetworkConfig) vm.NetworkConfig {
	(#cast vm.NetworkConfig n)
}

vmNetDevices = \(net: (#List NetworkConfig)) (#List vm.DeviceMount) {
	(#map net \(n: NetworkConfig) vm.DeviceMount {(vm.netDevice (vmNet n))})
}

vmResultRoot = \(cspec: CSpec, vres: vm.VmResult) OutputRoot {
	outs = (#filter cspec.mounts \(m: Mount) #Bit {
		src = m.src

		(#match (#which src) {1 => 1, _ => 0})
	})

	(#match (#listlen outs) {
		0 => {.none = {}},
		_ => {.root = (vm.outputTree vres)},
	})
}

vmStdioIn = \(i: Input) vm.StdioIn {
	(#match (#which i) {
		0 => {.closed = {}},
		1 => {.port = (i 1)},
		2 => {.port = (i 2)},
		3 => {.empty = {}},
	})
}

vmStdioOut = \(o: Output) vm.StdioOut {
	(#match (#which o) {
		0 => {.none = {}},
		1 => {.log = {}},
		2 => {.port = (o 2)},
	})
}

vmStdio = \(cspec: CSpec) vm.Stdio {
	(#cast vm.Stdio {.stdin = (vmStdioIn cspec.stdin) .stdout = (vmStdioOut cspec.stdout) .stderr = (vmStdioOut cspec.stderr)})
}

vmTask = \(jc: build.JobCtx, cspec: CSpec) vm.AMD64Task {
	{.kernel = (kernel jc) .kargs = [] .initrd = (vm.some (initrd jc (build.fsAssemble jc [(build.ent "init" (build.file jc vmPrelude 0o100755))]))) .devices = (#concat [(vm.fsDevice (#concat [(vm.mount "/" (vm.drive (vm.some (build.merge jc [(rootFS jc cspec), (specTree jc cspec)])) (B64 0)))] (vmDiskMounts jc cspec.mounts)))] (vmNetDevices cspec.network)) .stdio = (vmStdio cspec)}
}

/// amd64_cspawn runs an amd64 container through the legacy linux.cspawn
/// executor. The op and task ABI are unchanged; this explicit name separates
/// it from the machine-mode VM backend.
.amd64_cspawn = \(jc: build.JobCtx, budget: build.Cost, cspec: CSpec) CSpawnResult {
	(#unwrap CSpawnResult (build.await
		jc
		(build.spawn jc budget
		(build.SmallString "linux.cspawn")
		(#anyValue cspec)
		)
	))
}

/// amd64_cspawn_tree returns only the legacy container's output tree. It is
/// intended for download.checked, whose content audit is the acceptance test.
.amd64_cspawn_tree = \(jc: build.JobCtx, budget: build.Cost, cspec: CSpec) build.FS {
	res = (#unwrap CSpawnResult (build.await
		jc
		(build.spawn jc budget
		(build.SmallString "linux.cspawn")
		(#anyValue cspec)
		)
	))
	((res 1) 1)
}

/// amd64 runs an amd64 container through the machine-mode VM executor.
.amd64 = \(jc: build.JobCtx, budget: build.Cost, cspec: CSpec) CSpawnResult {
	vres = (vm.amd64 jc budget (vmTask jc cspec))

	{.exit_code = (vres 0) .output = (vmResultRoot cspec vres)}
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
	(#match (#listlen parts) {
		i => acc,
		_ => (#apply self ((#Product (#List String) B32 String) {parts, (#add i 1), (str.appendByte (#concat acc (parts i)) (Byte 0))})),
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
