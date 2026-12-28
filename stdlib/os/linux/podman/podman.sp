build = (#import "build")
vm    = (#import "vm")
str   = (#import "core:strings")

/// podman runs podman directly in an Alpine VM guest. The guest boots the
/// pinned Alpine netboot kernel and initramfs, mounts an Alpine minirootfs
/// overlaid with the pinned podman package closure via virtiofs, and runs the
/// podman launcher script as real root. The VM task is passed explicitly to
/// vm.amd64; nothing from the linux package is used.
///
/// Podman's storage lives on a guest tmpfs mounted at /var/lib/containers so
/// image extraction and container rootfs writes have a full POSIX filesystem
/// (symlinks, hard links, device nodes). The rootfs itself is a virtiofs
/// overlay, and images/context/output are separate virtiofs shares. Logs and
/// the exit status marker go out over the guest's /dev/console character
/// device, which QEMU writes to the job's console log.

// ---- pinned Alpine boot + rootfs inputs ------------------------------------

/// Pinned Alpine 3.23.2 netboot kernel/initramfs. The versioned release
/// directory is immutable and the initramfs's modules match the kernel.
kernelURL     = "https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/netboot-3.23.2/vmlinuz-virt"
kernelHash    = (B256 @ce9459a6b89faa1030ddd7e364c9d4d4a8cbe3a113e832538defad9bcf82eec8)
initramfsURL  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/netboot-3.23.2/initramfs-virt"
initramfsHash = (B256 @009d84748e9b52d58da2707b0157c6d4214089d7cd44af54407fc28727adf9c2)

/// Pinned Alpine minirootfs supplying busybox, musl, and the base skeleton.
minirootfsURL  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-minirootfs-3.23.4-x86_64.tar.gz"
minirootfsHash = (B256 @85498865362aa7ebececa0d725a2f2e4db7ac4e4b2850b8df21645afa0d03ee3)

/// kernel downloads the pinned Alpine netboot kernel.
kernel = \(jc: build.JobCtx) build.FS {
	(build.downloadFile jc {
		.urls        = [kernelURL]
		.hash        = kernelHash
		.algo        = build.HashAlgo.SHA256
		.compression = build.CompressionFormat.NONE
	})
}

/// initrd assembles the guest initramfs: the Alpine netboot image expanded,
/// overlaid with the caller's tree (the init script), and reserialized as a
/// newc CPIO archive.
initrd = \(jc: build.JobCtx, overlay: build.FS) build.FS {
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

/// alpineBase expands the pinned Alpine minirootfs.
alpineBase = \(jc: build.JobCtx) build.FS {
	(build.downloadTree jc {
		.urls        = [minirootfsURL]
		.hash        = minirootfsHash
		.algo        = build.HashAlgo.SHA256
		.format      = build.ArchiveFormat.TAR
		.compression = build.CompressionFormat.GZIP
	})
}

/// packageTree downloads and expands one pinned Alpine package.
packageTree = \(jc: build.JobCtx, p: Package) build.FS {
	(build.downloadTree jc {
		.urls        = [p.url]
		.hash        = p.hash
		.algo        = build.HashAlgo.SHA256
		.format      = build.ArchiveFormat.APK
		.compression = build.CompressionFormat.NONE
	})
}

/// toolchain materializes the Alpine podman userland: the minirootfs with the
/// pinned podman package closure merged
/// on top. Cached by the build system as one content-addressed tree.
.toolchain = \(jc: build.JobCtx) build.FS {
	base = (alpineBase jc)
	pkgs = (#map packages \(p: Package) build.FS {(packageTree jc p)})

	(build.merge jc (#concat [base] pkgs))
}

// ---- public types ----------------------------------------------------------

/// Mount is one read-only input filesystem mounted into the container at
/// `dst`. The source FS is exposed to the guest via virtiofs and bind-mounted
/// read-only by podman.
.Mount = (#Struct {
	.src = build.FS
	.dst = String
})

/// RunArgs is a container run. `image` is an OCI image layout directory (as
/// produced by podman.pull); `args` is the container command line. `env` holds
/// KEY=VALUE entries, `wd` the container working directory ("" means "/"),
/// `mounts` read-only input mounts, and `output` a container directory path:
/// when non-empty, a writable virtiofs share is bind-mounted there and its
/// contents are returned in RunResult.output.
.RunArgs = (#Struct {
	.image  = build.FS
	.args   = (#List String)
	.env    = (#List String)
	.wd     = String
	.mounts = (#List Mount)
	.output = String
})

/// RunResult is the outcome of podman.run: the container's exit status, the
/// captured output share (empty when RunArgs.output is ""), and the guest
/// console log.
.RunResult = (#Struct {
	.exit_code = B32
	.output    = build.FS
	.console   = String
})

/// BuildSpec is a Dockerfile build: `context` is `/context`, `dockerfile` is
/// its path inside the context, and `base` is the OCI image the Dockerfile
/// should name as localhost/base:latest.
.BuildSpec = (#Struct {
	.context    = build.FS
	.dockerfile = String
	.base       = build.FS
})

// ---- string / script helpers ----------------------------------------------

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

envFlag = \(e: String) String {
	(#flatten (#list [" -e ", (shellQuote e)]))
}

// numStr names an index 0..15 with one hex digit; mount paths use it so the
// guest and script agree on /want/in-<digit>.
numStr = \(n: B32) String {
	digit = (#match n {
		0 => (Byte 48), 1 => (Byte 49), 2 => (Byte 50), 3 => (Byte 51),
		4 => (Byte 52), 5 => (Byte 53), 6 => (Byte 54), 7 => (Byte 55),
		8 => (Byte 56), 9 => (Byte 57), 10 => (Byte 97), 11 => (Byte 98),
		12 => (Byte 99), 13 => (Byte 100), 14 => (Byte 101), 15 => (Byte 102),
		_ => (Byte 63),
	})
	(str.appendByte "" digit)
}

// Input mount helpers. Each input is a virtiofs snapshot at /want/in-<index>
// and a read-only podman bind mount into the container at Mount.dst.
inputFsMounts = \(ms: (#List Mount), i: B32, n: B32, acc: (#List vm.FSMount)) (#List vm.FSMount) {
	(#match i {
		n => acc,
		_ => {
			m    = (ms i)
			path = (#concat "/want/in-" (numStr i))
			next = (#concat acc [(vm.mount path (vm.snapshot m.src))])
			(#apply self ((#Product (#List Mount) B32 B32 (#List vm.FSMount)) {ms, (#add i 1), n, next}))
		},
	})
}

inputFlags = \(ms: (#List Mount), i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => {
			m    = (ms i)
			spec = (#concat "/want/in-" (#concat (numStr i) (#concat ":" (#concat m.dst ":ro"))))
			next = (#concat acc (#concat " -v " (shellQuote spec)))
			(#apply self ((#Product (#List Mount) B32 B32 String) {ms, (#add i 1), n, next}))
		},
	})
}

mkInputMounts = \(ms: (#List Mount)) (#List vm.FSMount) {
	(inputFsMounts ms 0 (#listlen ms) [])
}

inputDirs = \(ms: (#List Mount), i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => {
			next = (#concat acc (#concat " /want/in-" (numStr i)))
			(#apply self ((#Product (#List Mount) B32 B32 String) {ms, (#add i 1), n, next}))
		},
	})
}

// ---- exit status parsing from the guest console ---------------------------

mul10 = \(x: B32) B32 {
	x2 = (#add x x)
	x4 = (#add x2 x2)
	x8 = (#add x4 x4)
	(#add x8 x2)
}

digitOf = \(b: Byte) B32 {
	(#match b {
		48 => 0,
		49 => 1,
		50 => 2,
		51 => 3,
		52 => 4,
		53 => 5,
		54 => 6,
		55 => 7,
		56 => 8,
		57 => 9,
		_  => 255,
	})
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

parseExit = \(s: String) B32 {
	marker = "WANT-EXIT:"
	idx    = (str.index s marker)
	(#match (#which idx) {
		1 => {
			start = (#add (idx 1) (str.len marker))
			(parseDigits s start (str.len s) 0)
		},
		_ => (B32 1),
	})
}

// failOn faults the running Spore job with `av`. It is applied from a taken
// #match arm so the VM's effect scheduler guards the panic.
failOn = \(av: AnyValue) Unit {
	(#panic av)
}

/// failFs faults the job while returning build.FS, for use as the failing arm
/// of a tail #match whose other arm is the result.
.failFs = \(av: AnyValue) build.FS {
	(#panic av)
}

/// checkExit faults unless the reported exit status equals `want`. It is a
/// proc so its #match is the tail expression; a discarded match at a call site
/// would be evaluated for effects in both arms.
.checkExit = \(got: B32, want: B32) Unit {
	(#match got {
		want => {},
		_ => (#apply failOn (#anyValue got)),
	})
}

// ---- guest scripts ---------------------------------------------------------

podmanSetup = (String `P='podman --root=/var/lib/containers/storage --runroot=/run/containers/storage --storage-driver=vfs --storage-opt vfs.ignore_chown_errors=true --events-backend=file --cgroup-manager=cgroupfs'
mkdir -p /var/lib/containers/storage /run/containers/storage /want/out
tar -C /images/base -cf /tmp/image.tar .
loadout=$($P load -i /tmp/image.tar 2>&1)
loadstatus=$?
r=$(printf '%s\n' "$loadout" | sed -n 's/^Loaded image: //p' | tail -1)
if [ "$loadstatus" -eq 0 ] && [ -n "$r" ]; then
	$P tag "$r" localhost/want:latest
	$P tag "$r" localhost/base:latest
else
	echo "PODMAN-LOAD-FAILED: $loadout" > /dev/console
fi
rm -f /tmp/image.tar
`)
runScript = \(args: RunArgs) String {
	envLines = (#flatten (#map args.env \(e: String) String {(shellEnvLine e)}))
	envFlags = (#flatten (#map args.env \(e: String) String {(envFlag e)}))
	argWords = (#flatten (#map args.args \(a: String) String {(#flatten (#list [" ", (shellQuote a)]))}))
	flags    = (inputFlags args.mounts 0 (#listlen args.mounts) "")
	outFlag  = (#match (#eq args.output "") {
		1 => "",
		_ => (#flatten (#list [" -v ", (shellQuote (#concat "/want/out:" (#concat args.output ":rw")))] )),
	})
	wd = (#match (#eq args.wd "") {1 => "/", _ => args.wd})

	(#flatten (#list [
		"#!/bin/sh\n",
		"exec >/dev/console 2>&1\n",
		envLines,
		"export PATH=/usr/sbin:/usr/bin:/sbin:/bin\n",
		"export HOME=/root\n",
		"mkdir -p /want/out", (inputDirs args.mounts 0 (#listlen args.mounts) ""), "\n",
		podmanSetup,
		"set --", argWords, "\n",
		"$P run --rm --network=none --cgroups=disabled --tmpfs /dev/pts -w ", (shellQuote wd), envFlags, flags, outFlag, " localhost/want:latest \"$@\"\n",
		"status=$?\n",
		"printf 'WANT-EXIT:%s\\n' \"$status\" > /dev/console\n",
		"sync\n",
		"poweroff -f\n",
	]))
}

buildScript = \(spec: BuildSpec) String {
	df = (shellQuote (#concat "/context/" spec.dockerfile))

	(#flatten (#list [
		"#!/bin/sh\n",
		"exec >/dev/console 2>&1\n",
		"export PATH=/usr/sbin:/usr/bin:/sbin:/bin\n",
		"export HOME=/root\n",
		podmanSetup,
		"$P build --isolation=oci --network=host -t localhost/out:latest -f ", df, " /context\n",
		"status=$?\n",
		"if [ \"$status\" -eq 0 ]; then $P save --format oci-dir -o /want/out localhost/out:latest; status=$?; fi\n",
		"printf 'WANT-EXIT:%s\\n' \"$status\" > /dev/console\n",
		"sync\n",
		"poweroff -f\n",
	]))
}

// ---- guest init ------------------------------------------------------------

/// guestInit is the /init in the initramfs: it mounts the pseudo-filesystems,
/// loads the guest modules, mounts the virtiofs root, switches into it, mounts
/// the tmpfs podman storage, and runs the launcher script.
guestInit = (String `#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null
mkdir -p /dev/pts /dev/shm /sys/fs/cgroup
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t cgroup2 none /sys/fs/cgroup 2>/dev/null || true
for m in virtio virtio_ring virtio_pci virtiofs fuse overlay veth bridge br_netfilter nf_tables nf_conntrack nf_nat ip_tables iptable_filter iptable_nat loop dm_mod squashfs; do
	modprobe $m 2>/dev/null || true
done
mkdir -p /newroot
if ! mount -t virtiofs root /newroot; then
	echo "PODMAN-INIT: root mount FAILED" > /dev/console
	poweroff -f
fi
mkdir -p /newroot/proc /newroot/sys /newroot/dev /newroot/dev/pts /newroot/dev/shm /newroot/run /newroot/tmp /newroot/var/tmp /newroot/var/lib/containers /newroot/etc /newroot/want /newroot/want/out /newroot/images /newroot/images/base /newroot/context
printf 'nameserver 1.1.1.1\n' > /newroot/etc/resolv.conf
printf '127.0.0.1 localhost\n' > /newroot/etc/hosts
mount --move /proc /newroot/proc
mount --move /sys /newroot/sys
mount --move /dev /newroot/dev
mount -t devpts devpts /newroot/dev/pts 2>/dev/null || true
mount -t tmpfs tmpfs /newroot/dev/shm 2>/dev/null || true
mount -t tmpfs tmpfs /newroot/run 2>/dev/null || true
mount -t tmpfs tmpfs /newroot/tmp 2>/dev/null || true
mount -t tmpfs tmpfs /newroot/var/tmp 2>/dev/null || true
mount -t tmpfs tmpfs /newroot/var/lib/containers 2>/dev/null || true
mkdir -p /newroot/var/lib/containers/storage /newroot/run/containers/storage
exec switch_root /newroot /bin/sh -c '/bin/sh /want-podman.sh; status=$?; echo "PODMAN-INIT: launcher exited $status" > /dev/console; sync; poweroff -f'
`)

// ---- VM tasks --------------------------------------------------------------

runTask = \(jc: build.JobCtx, args: RunArgs) vm.AMD64Task {
	rootfs = (toolchain jc)
	script = (build.fsAssemble jc [
		(build.ent "want-podman.sh" (build.file jc (runScript args) 0o100755))
	])
	root = (build.merge jc [rootfs, script])
	initrdFs = (initrd jc (build.fsAssemble jc [
		(build.ent "init" (build.file jc guestInit 0o100755))
	]))
	inputMounts = (mkInputMounts args.mounts)
	n           = (#listlen args.mounts)
	outIndex    = (#add n (B32 2))
	fsMounts = (#concat
		(#concat
			[(vm.mount "/" (vm.overlayFS (vm.snapshotFS root) (vm.scratchFS (B64 4294967296))))]
			[(vm.mount "/images/base" (vm.snapshot args.image))])
		(#concat inputMounts [(vm.mount "/want/out" (vm.output (vm.none) (B64 2147483648)))]))
	devices = (vm.fsDevice fsMounts)

	{.kernel = (kernel jc) .kargs = [] .initrd = (vm.some initrdFs) .devices = devices
	 .qemu_stdout = {.log = "vmm"} .qemu_stderr = {.log = "vmm"}
	 .outputs = [(vm.Output {.index = outIndex})]}
}

buildTask = \(jc: build.JobCtx, spec: BuildSpec) vm.AMD64Task {
	rootfs = (toolchain jc)
	script = (build.fsAssemble jc [
		(build.ent "want-podman.sh" (build.file jc (buildScript spec) 0o100755))
	])
	root = (build.merge jc [rootfs, script])
	initrdFs = (initrd jc (build.fsAssemble jc [
		(build.ent "init" (build.file jc guestInit 0o100755))
	]))
	fsMounts = [
		(vm.mount "/" (vm.overlayFS (vm.snapshotFS root) (vm.scratchFS (B64 4294967296)))),
		(vm.mount "/images/base" (vm.snapshot spec.base)),
		(vm.mount "/context" (vm.snapshot spec.context)),
		(vm.mount "/want/out" (vm.output (vm.none) (B64 4294967296))),
	]
	devices = (vm.fsDevice fsMounts)
	outIndex = (B32 3)

	{.kernel = (kernel jc) .kargs = [] .initrd = (vm.some initrdFs) .devices = devices
	 .qemu_stdout = {.log = "vmm"} .qemu_stderr = {.log = "vmm"}
	 .outputs = [(vm.Output {.index = outIndex})]}
}

// ---- public entry points ---------------------------------------------------

/// run runs the container described by args and returns its exit status, the
/// captured output tree, and the guest console log.
.run = \(jc: build.JobCtx, args: RunArgs) RunResult {
	(runWith jc (build.budget jc) args)
}

/// runWith is run under an explicit VM job budget.
.runWith = \(jc: build.JobCtx, budget: build.Cost, args: RunArgs) RunResult {
	(waitRun jc (build.spawn jc budget (build.SmallString "vm.amd64") (#anyValue (runTask jc args))))
}

waitRun = \(jc: build.JobCtx, id: build.JobID) RunResult {
	(finishRun jc id (#unwrap vm.VmResult (build.await jc id)))
}

finishRun = \(jc: build.JobCtx, id: build.JobID, vres: vm.VmResult) RunResult {
	(resultFrom vres (build.collectJobLogs jc id (build.SmallString "console")))
}

resultFrom = \(vres: vm.VmResult, console: String) RunResult {
	code = (parseExit console)
	out  = (vm.outputTree vres 0)

	(RunResult {.exit_code = code .output = out .console = console})
}

/// buildImage runs `podman build` over spec and returns the resulting OCI
/// layout directory.
.buildImage = \(jc: build.JobCtx, spec: BuildSpec) build.FS {
	(buildImageWith jc (build.budget jc) spec)
}

/// buildImageWith is buildImage under an explicit VM job budget.
.buildImageWith = \(jc: build.JobCtx, budget: build.Cost, spec: BuildSpec) build.FS {
	(waitBuild jc (build.spawn jc budget (build.SmallString "vm.amd64") (#anyValue (buildTask jc spec))))
}

waitBuild = \(jc: build.JobCtx, id: build.JobID) build.FS {
	(finishBuild jc id (#unwrap vm.VmResult (build.await jc id)))
}

finishBuild = \(jc: build.JobCtx, id: build.JobID, vres: vm.VmResult) build.FS {
	(resultFromBuild vres (build.collectJobLogs jc id (build.SmallString "console")))
}

resultFromBuild = \(vres: vm.VmResult, console: String) build.FS {
	code = (parseExit console)
	ok   = (#match code {
		0 => (B32 1),
		_ => (B32 0),
	})

	(#match ok {
		0 => (#apply failFs (#anyValue code)),
		_ => (vm.outputTree vres 0),
	})
}
