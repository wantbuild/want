b      = (#import "build")
linux  = (#import "os/linux")
alpine = (#import "os/linux/dist/alpine")
debian = (#import "os/linux/dist/debian")
vm     = (#import "vm")
str    = (#import "core:strings")

/// downloadBudget is the ceiling a fetch runs under: it is I/O-bound, so one
/// core and 1.5 GiB are enough. The enclosing target's timeout still bounds
/// the step.
downloadBudget = (b.Cost {
	.memory  = 1610612736
	.cpu     = 1000000
	.timeout = 0
})

/// diskBudget is the ceiling for preparing the Go toolchain block disk: it
/// runs one VM that extracts, prunes, and prewarms the toolchain into a tmpfs
/// and formats a block image directly from that tree, so four cores and 3 GiB
/// are enough.
diskBudget = (b.Cost {
	.memory  = 3221225472
	.cpu     = 4000000
	.timeout = 0
})

/// Ctx defines a Go environment: the job port commands spawn through, the
/// resource ceiling they run under, the platform and version of the toolchain
/// to use, the module cache builds read dependencies from, and a command-wide
/// environment. Callers set it up once with new and hand it to every go
/// command. Platform and version select the distribution (dist); the modcache
/// and env slots are rebound with withModcache and withEnv (or withTarget).
.Ctx = (#Struct {
	.jc       = b.JobCtx
	.budget   = b.Cost
	.platform = Platform
	.version  = Version
	.modcache = b.FS
	.env      = (#List String)
})

/// new creates a new Ctx. `platform` and `version` select the toolchain to
/// fetch (see dist); `jc` and `budget` are the job resources commands run
/// under. The module cache starts empty, so a module with no dependencies
/// builds as-is; point it at a fetched module cache with withModcache. `env`
/// starts empty; fill it with withEnv.
.new = \(jc: b.JobCtx, budget: b.Cost, platform: Platform, version: Version) Ctx {
	(Ctx {
		.jc       = jc
		.budget   = budget
		.platform = platform
		.version  = version
		.modcache = (b.emptyDir jc)
		.env      = []
	})
}

/// withModcache returns the context with its module cache rebound to
/// `modcache`: the tree pkg returned. Commands mount it at the guest's
/// GOMODCACHE, over a discarded writable upper.
.withModcache = \(ctx: Ctx, modcache: b.FS) Ctx {
	(Ctx {
		.jc       = ctx.jc
		.budget   = ctx.budget
		.platform = ctx.platform
		.version  = ctx.version
		.modcache = modcache
		.env      = ctx.env
	})
}

/// withEnv returns the context with its command-wide environment rebound to
/// `env`. The entries override the command's fixed environment (the first
/// entry for a variable in `env` wins, matching Go's os.Getenv): pass e.g.
/// ["GOFLAGS=-mod=mod"] or ["CGO_ENABLED=1"].
.withEnv = \(ctx: Ctx, env: (#List String)) Ctx {
	(Ctx {
		.jc       = ctx.jc
		.budget   = ctx.budget
		.platform = ctx.platform
		.version  = ctx.version
		.modcache = ctx.modcache
		.env      = env
	})
}

/// withTarget returns the context with GOOS and GOARCH for `target`
/// prepended to its environment, so commands build for that platform instead
/// of the toolchain's own. Because CGO is disabled, pure-Go builds
/// cross-compile to any GOOS/GOARCH the toolchain supports; the toolchain
/// itself still runs on ctx.platform. Cross-compiled test binaries cannot
/// run: use compile or build, or test on a native context.
.withTarget = \(ctx: Ctx, target: Platform) Ctx {
	(Ctx {
		.jc       = ctx.jc
		.budget   = ctx.budget
		.platform = ctx.platform
		.version  = ctx.version
		.modcache = ctx.modcache
		.env      = (#concat ((#List String) [(#concat "GOOS=" target.os), (#concat "GOARCH=" target.arch)]) ctx.env)
	})
}

// ---- shell script helpers ---------------------------------------------------

sq1        = (str.appendByte "" (Byte 39))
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

shellArgWords = \(argv: (#List String)) String {
	(#flatten (#map argv \(a: String) String {(#flatten (#list [" ", (shellQuote a)]))}))
}

/// runScript builds the root's /run.sh: change to /src, export the fixed
/// environment first and then the caller's overrides (later exports win in
/// sh), and execute the command script.
runScript = \(env: (#List String), command: String) String {
	envLines = (#flatten (#map env \(e: String) String {(shellEnvLine e)}))

	(#flatten (#list [
		"#!/bin/sh\n",
		"cd /src\n",
		envLines,
		command,
		"\n",
	]))
}

goCommand = \(argv: (#List String)) String {
	(#flatten (#list ["exec /usr/local/go/bin/go", (shellArgWords argv)]))
}

// ---- guest initramfs and VM task -------------------------------------------

/// guestInit is the /init in the minimal initramfs. It mounts the pseudo
/// filesystems, brings up loopback and the fixed usernet interface (a task
/// with no network device simply has no eth0, so those commands are best
/// effort), mounts the vhost-user-fs root tag at /newroot, moves the
/// pseudo-filesystems in, installs busybox applets in the writable root, and
/// runs /run.sh. The exit status is always reported on the serial console and
/// the guest powers off cleanly, so the vm.amd64 task succeeds and the caller
/// reads the real status from the console marker.
guestInit = (String `#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mkdir -p /proc /sys /dev /dev/pts /dev/shm /newroot
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev
mkdir -p /dev/pts /dev/shm
mount -t devpts devpts /dev/pts 2>/dev/null
mount -t tmpfs tmpfs /dev/shm 2>/dev/null
echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null
ip link set lo up 2>/dev/null
ip link set eth0 up 2>/dev/null
ip addr add 10.0.2.15/24 dev eth0 2>/dev/null
ip route add default via 10.0.2.2 2>/dev/null
mkdir -p /newroot
if ! mount -t virtiofs root /newroot; then
	echo "WANT-EXIT:125"
	poweroff -f
fi
mkdir -p /newroot/proc /newroot/sys /newroot/dev /newroot/dev/pts /newroot/dev/shm /newroot/tmp /newroot/run /newroot/etc /newroot/usr/local/go /newroot/mnt/goimg 2>/dev/null
mount --move /proc /newroot/proc 2>/dev/null
mount --move /sys /newroot/sys 2>/dev/null
mount --move /dev /newroot/dev 2>/dev/null
mkdir -p /newroot/dev/pts /newroot/dev/shm 2>/dev/null
mount -t devpts devpts /newroot/dev/pts 2>/dev/null
mount -t tmpfs tmpfs /newroot/dev/shm 2>/dev/null
mount -t tmpfs tmpfs /newroot/tmp 2>/dev/null
mount -t tmpfs tmpfs /newroot/run 2>/dev/null
printf 'nameserver 1.1.1.1\n' > /newroot/etc/resolv.conf 2>/dev/null
if [ ! -e /newroot/sbin/mke2fs ] && [ -b /newroot/dev/vda ]; then
	mount -t ext4 -o ro /newroot/dev/vda /newroot/mnt/goimg 2>/dev/null
	mount --bind /newroot/mnt/goimg/go /newroot/usr/local/go 2>/dev/null
	mkdir -p /newroot/tmp/gocache-upper /newroot/tmp/gocache-work /newroot/tmp/gocache 2>/dev/null
	mount -t overlay overlay -o lowerdir=/newroot/mnt/goimg/gocache,upperdir=/newroot/tmp/gocache-upper,workdir=/newroot/tmp/gocache-work /newroot/tmp/gocache 2>/dev/null
fi
chroot /newroot /bin/busybox --install -s /bin 2>/dev/null
chroot /newroot /bin/sh /run.sh
status=$?
echo "WANT-EXIT:$status"
sync
poweroff -f
`)

/// initrd builds the per-VM initramfs from the tuned kernel's static busybox
/// base plus guestInit.
guestInitrd = \(jc: b.JobCtx) b.FS {
	overlay = (b.fsAssemble jc [
		(b.ent "init" (b.file jc guestInit 0o100755)),
	])

	(linux.minimalInitrd jc overlay)
}

/// taskRoot merges the static busybox tree with the per-task /run.sh.
taskRoot = \(jc: b.JobCtx, script: String) b.FS {
	overlay = (b.fsAssemble jc [
		(b.ent "run.sh" (b.file jc script 0o100755)),
	])

	(b.merge jc [(linux.busyboxTree jc), overlay])
}

/// VmRun is one Go VM's outcome: the vm.amd64 result, the full serial console
/// (Go's stdout/stderr and kernel messages), and the parsed exit status.
VmRun = (#Struct {
	.result    = vm.VmResult
	.console   = String
	.exit_code = B8
})

/// parseDigits reads the decimal digits starting at i, stopping at the first
/// non-digit.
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
				_   => (#apply self ((#Product String B32 B32 B32) {s, (#add i 1), n, (#add (mul10 acc) d)})),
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

/// failFs faults the running job with `av`, used from a taken match arm.
failFs = \(av: AnyValue) b.FS {
	(#panic av)
}

/// waitVm spawns one machine-mode VM, awaits it, and collects its serial
/// console as well as the parsed exit marker.
waitVm = \(jc: b.JobCtx, budget: b.Cost, task: vm.AMD64Task) VmRun {
	id      = (b.spawn jc budget (b.SmallString "vm.amd64") (#anyValue task))
	vres    = (#unwrap vm.VmResult (b.await jc id))
	console = (b.collectJobLogs jc id (b.SmallString "console"))

	(VmRun {
		.result    = vres
		.console   = console
		.exit_code = (parseExit console)
	})
}

/// runCommand runs one Go command over modfs in a network-less machine-mode
/// VM and returns the VM result, console, and parsed exit status. Device
/// indices: root (0), source (1), module cache (2), captured /out (3), and the
/// read-only toolchain disk (4, mounted at /usr/local/go by guestInit).
runCommand = \(ctx: Ctx, modfs: b.FS, argv: (#List String)) VmRun {
	jc   = ctx.jc
	env  = (#concat (commandEnv) ctx.env)
	text = (runScript env (goCommand argv))
	root = (taskRoot jc text)
	disk = (goDistDisk ctx)
	init = (guestInitrd jc)
	devs = (#concat
		(vm.fsDevice [
		(vm.mount "/" (vm.overlayFS (vm.snapshotFS root) (vm.scratchFS (B64 0)))),
		(vm.mount "/src" (vm.snapshot modfs)),
		(vm.mount "/go/pkg/mod" (vm.overlayFS (vm.snapshotFS ctx.modcache) (vm.scratchFS (B64 0)))),
		(vm.mount "/out" (vm.output (vm.none) (B64 4294967296))),
	])
		[(blockSnapshot "go" disk)])
	task = (vm.AMD64Task {
		.kernel      = (linux.kernel jc)
		.kargs       = []
		.initrd      = (vm.some init)
		.devices     = devs
		.qemu_stdout = {.log = "vmm"}
		.qemu_stderr = {.log = "vmm"}
		.outputs     = [(vm.Output {.index = 3})]
	})

	(waitVm jc ctx.budget task)
}

/// commandEnv is the fixed environment for compile, build, and test. The
/// context's env is exported after it, so caller overrides win. GOPROXY=off
/// and GOTOOLCHAIN=local keep the network-less command hermetic; pure-Go
/// builds use CGO_ENABLED=0.
commandEnv = \() (#List String) {
	((#List String) [
		"PATH=/usr/local/go/bin:/bin:/usr/bin:/sbin:/usr/sbin",
		"GOROOT=/usr/local/go",
		"GOPATH=/go",
		"GOMODCACHE=/go/pkg/mod",
		"GOCACHE=/tmp/gocache",
		"GOTOOLCHAIN=local",
		"GOTELEMETRY=off",
		"GOPROXY=off",
		"CGO_ENABLED=0",
		"HOME=/tmp",
		"TMPDIR=/tmp",
	])
}

/// fetchEnv is the fixed environment for go mod download. It matches the
/// historical container fetch closely so the resulting GOMODCACHE tree keeps
/// its pinned content hash.
fetchEnv = \() (#List String) {
	((#List String) [
		"PATH=/usr/local/go/bin:/bin:/usr/bin:/sbin:/usr/sbin",
		"GOROOT=/usr/local/go",
		"GOPATH=/state/gopath",
		"GOMODCACHE=/out",
		"GOCACHE=/tmp/gocache",
		"GOTOOLCHAIN=local",
		"CGO_ENABLED=0",
		"HOME=/tmp",
		"TMPDIR=/tmp",
	])
}

// ---- toolchain block disk ---------------------------------------------------

/// E2fsPackage is one pinned Alpine package needed by the one-time toolchain
/// disk build (mke2fs and its shared libraries).
.E2fsPackage = (#Struct {
	.url  = String
	.hash = B256
})

/// e2fsPackages pin e2fsprogs and its runtime libraries. The prep VM boots the
/// Alpine minirootfs (which supplies musl) with these packages merged in and
/// uses mke2fs -d to write the Go toolchain tree straight into a raw ext4
/// image.
e2fsPackages = ((#List E2fsPackage) [
	(E2fsPackage {
		.url  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/e2fsprogs-1.47.3-r0.apk"
		.hash = (B256 @5fa751854da8d0c4f71602f682d3b4057b21a0751eb62b5ecfcfac6dff37f7ea)
	}),
	(E2fsPackage {
		.url  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/e2fsprogs-libs-1.47.3-r0.apk"
		.hash = (B256 @f7b1578a16dc3c10e8602fda46757eef28b0ccc463a39199fb31f541d69cb0cc)
	}),
	(E2fsPackage {
		.url  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libblkid-2.41.6-r1.apk"
		.hash = (B256 @e8c829016f4b82f34500b05023060d5f1eb8f06e5affadb0a4427cc26dbb58df)
	}),
	(E2fsPackage {
		.url  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libcom_err-1.47.3-r0.apk"
		.hash = (B256 @74f16d0f39b2568062ea46d0d05dbac696d8d50c007f320448d4d6e9831cb316)
	}),
	(E2fsPackage {
		.url  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libeconf-0.8.3-r0.apk"
		.hash = (B256 @9a6c216b9c2bf4077bfc1ffe6986e3e69df301594b23764ed55f8003b89d2784)
	}),
	(E2fsPackage {
		.url  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libuuid-2.41.6-r1.apk"
		.hash = (B256 @e428f43397e863243f17aa85c5b1c3a99adfcb9277d2300b1df7759502db4b6c)
	}),
])

e2fsTree = \(jc: b.JobCtx, p: E2fsPackage) b.FS {
	(b.downloadTree jc {
		.urls        = [p.url]
		.hash        = p.hash
		.algo        = b.HashAlgo.SHA256
		.format      = b.ArchiveFormat.APK
		.compression = b.CompressionFormat.NONE
	})
}

prepRoot = \(jc: b.JobCtx) b.FS {
	pkgs = (#map e2fsPackages \(p: E2fsPackage) b.FS {(e2fsTree jc p)})

	(b.merge jc (#concat [(alpine.rootfs jc)] pkgs))
}

/// prepScript prunes the Go distribution to what pure-Go build/test needs,
/// warms a GOCACHE with the standard library, and writes both into /dev/vdb as
/// an ext4 filesystem with mke2fs -d. The resulting read-only toolchain disk is
/// mounted at /usr/local/go in every Go task, avoiding virtio-fs metadata round
/// trips for the thousands of GOROOT source reads a cold build performs, and
/// its prewarmed cache is overlaid with a fresh tmpfs upper for each run.
prepScript = (String `#!/bin/sh
set -e
mkdir -p /tmp/diskroot/go /tmp/gocache /usr/local/go
tar -xf /dev/vda -C /tmp/diskroot/go --strip-components 1 \
	--exclude 'go/test' --exclude 'go/test/*' \
	--exclude 'go/doc' --exclude 'go/doc/*' \
	--exclude 'go/misc' --exclude 'go/misc/*' \
	--exclude 'go/src/cmd' --exclude 'go/src/cmd/*' \
	--exclude '*_test.go' --exclude '*/testdata' --exclude '*/testdata/*' \
	--exclude '*.syso' \
	--exclude 'go/bin/gofmt' \
	--exclude 'go/pkg/tool/linux_amd64/cgo' \
	--exclude 'go/pkg/tool/linux_amd64/cover' \
	--exclude 'go/pkg/tool/linux_amd64/fix' \
	--exclude 'go/pkg/tool/linux_amd64/preprofile'
rm -rf /tmp/diskroot/go/test /tmp/diskroot/go/doc /tmp/diskroot/go/misc /tmp/diskroot/go/src/cmd
rm -f /tmp/diskroot/go/bin/gofmt
find /tmp/diskroot/go -name '*_test.go' -delete
find /tmp/diskroot/go -type d -name testdata -prune -exec rm -rf {} +
find /tmp/diskroot/go -name '*.syso' -delete
rm -rf /tmp/diskroot/go/pkg/tool/linux_amd64/cgo /tmp/diskroot/go/pkg/tool/linux_amd64/cover /tmp/diskroot/go/pkg/tool/linux_amd64/fix /tmp/diskroot/go/pkg/tool/linux_amd64/preprofile
mount --bind /tmp/diskroot/go /usr/local/go
export GOROOT=/usr/local/go PATH=/usr/local/go/bin:/bin:/sbin:/usr/bin:/usr/sbin
export GOCACHE=/tmp/gocache GOMODCACHE=/tmp/gomodcache GOPATH=/tmp/gopath
export GOTOOLCHAIN=local GOTELEMETRY=off GOPROXY=off CGO_ENABLED=0
export HOME=/tmp TMPDIR=/tmp
cd /tmp
go build -trimpath -buildvcs=false std
mv /tmp/gocache /tmp/diskroot/gocache
sync
/sbin/mke2fs -q -t ext4 -F -m 0 -O ^has_journal -d /tmp/diskroot /dev/vdb
sync
`)

blockScratch = \(name: String, size: B64) vm.DeviceMount {
	{.backend = {.block = {.name = name .backend = {.scratch = size}}}}
}

blockSnapshot = \(name: String, disk: b.FS) vm.DeviceMount {
	{.backend = {.block = {.name = name .backend = {.snapshot_raw = disk}}}}
}

/// goDistArchive is the pinned Go distribution tarball decompressed to a flat
/// single-file tar FS. The prep VM attaches it as a raw read-only block device
/// and extracts it sequentially, which is far faster than copying a
/// pre-expanded tree file by file over virtio-fs.
goDistArchive = \(ctx: Ctx) b.FS {
	jc = ctx.jc

	(b.downloadFile jc {
		.urls        = (mkurls (tarballName ctx.platform ctx.version))
		.hash        = ctx.version.hash
		.algo        = b.HashAlgo.SHA256
		.compression = b.CompressionFormat.GZIP
	})
}

/// goDistDisk builds the cached read-only ext4 disk carrying the pruned Go
/// toolchain. It is prepared in one machine-mode VM from the fetched
/// distribution and reused by every compile/build/test/fetch VM through the
/// read-only block device.
goDistDisk = \(ctx: Ctx) b.FS {
	jc      = ctx.jc
	archive = (goDistArchive ctx)
	root    = (taskRoot jc prepScript)
	prep    = (prepRoot jc)
	lower   = (b.merge jc [prep, root])
	init    = (guestInitrd jc)
	devs    = (#concat
		(vm.fsDevice [
		(vm.mount "/" (vm.overlayFS (vm.snapshotFS lower) (vm.scratchFS (B64 0)))),
	])
		(#concat
		[(blockSnapshot "go-tar" archive)]
		[(blockScratch "go" (B64 402653184))]))
	task    = (vm.AMD64Task {
		.kernel      = (linux.kernel jc)
		.kargs       = []
		.initrd      = (vm.some init)
		.devices     = devs
		.qemu_stdout = {.log = "vmm"}
		.qemu_stderr = {.log = "vmm"}
		.outputs     = [(vm.Output {.index = 2})]
	})
	run     = (waitVm jc diskBudget task)

	(#match (run 2) {
		0 => ((((run 0) 1) 0) 0),
		_ => (#apply failFs (#anyValue (run 1))),
	})
}

// ---- module fetch -----------------------------------------------------------

/// Pin is the download.checked input behind pkg: the module source tree (the
/// go.mod/go.sum pair driving the fetch, plus every local directory a replace
/// directive or a go.work workspace names), the tuned kernel, initramfs, and
/// minimal root the fetch VM boots, the CA roots it trusts for TLS, and the
/// read-only Go toolchain disk it mounts at /usr/local/go. The pieces are built
/// by pkg before the checked download, so the fetch job itself only boots one
/// VM and runs the download. The callback must be a plain Proc with no
/// captures, so these ride in the pin.
Pin = (#Struct {
	.mods   = b.FS
	.kernel = b.FS
	.initrd = b.FS
	.root   = b.FS
	.roots  = b.FS
	.disk   = b.FS
})

/// modFetchScript is the shell command inside the fetch root. Transient
/// network failures (TLS handshake timeouts, resets) are retried; the
/// captured module cache is still verified against the caller's pinned hash.
modFetchScript = (String "i=0; while ! /usr/local/go/bin/go mod download; do i=$((i+1)); if [ $i -ge 3 ]; then exit 1; fi; sleep 1; done")

/// fetchScript assembles the fetch VM's /run.sh with the fixed fetch
/// environment and the caller's environment overrides.
fetchScript = \(env: (#List String)) String {
	run = (runScript (#concat (fetchEnv) env) modFetchScript)

	run
}

/// fetchMods is the download.checked callback behind pkg: it boots a
/// network-enabled machine-mode VM with the pinned toolchain at
/// /usr/local/go, the module source at /src (writable overlay so go may add
/// go.sum entries, discarded), the CA roots at /etc/ssl/certs, and the
/// GOMODCACHE output mount at /out. The guest's /etc/resolv.conf points at
/// 1.1.1.1 (the usernet proxy forwards the query). The captured /out tree is
/// returned after the guest reports exit status 0 on the console. It is a
/// capture-free Proc so the download executor can apply it directly.
fetchMods = \(dc: b.DownloadCtx, pin: AnyValue) b.FS {
	p    = (#unwrap Pin pin)
	jc   = dc.jobs
	devs = (#concat
		(#concat
		(vm.fsDevice [
		(vm.mount "/" (vm.overlayFS (vm.snapshotFS p.root) (vm.scratchFS (B64 0)))),
		(vm.mount "/src" (vm.overlayFS (vm.snapshotFS p.mods) (vm.scratchFS (B64 0)))),
		(vm.mount "/etc/ssl/certs" (vm.snapshot p.roots)),
		(vm.mount "/out" (vm.output (vm.none) (B64 4294967296))),
	])
		[(blockSnapshot "go" p.disk)])
		[(vm.netDevice (vm.netInternet "eth0" dc.internet))])
	task = (vm.AMD64Task {
		.kernel      = p.kernel
		.kargs       = []
		.initrd      = (vm.some p.initrd)
		.devices     = devs
		.qemu_stdout = {.log = "vmm"}
		.qemu_stderr = {.log = "vmm"}
		.outputs     = [(vm.Output {.index = 3})]
	})
	run  = (waitVm jc (b.budget jc) task)

	(#match (run 2) {
		0 => (vm.outputTree (run 0) 0),
		_ => (#apply failFs (#anyValue (run 1))),
	})
}

/// modDownload fetches the Go module cache for the module tree `src` in its
/// own checked-download step: it boots a network-enabled machine-mode VM with
/// the pinned toolchain and runs `go mod download`, returning the resulting
/// GOMODCACHE (captured from the virtio-fs /out output share) as a b.FS. The
/// task carries the whole module tree rather than just go.mod/go.sum, because
/// a replace directive or a go.work workspace may name any local directory in
/// it, and ctx.env, so the fetch runs under the same GOFLAGS/GOPROXY/...
/// overrides the caller set on the context. The result is audited by
/// download.checked against `hash`: on a checksum mismatch the build faults
/// with the actual checksum, which should be pasted back into the caller's
/// pin. Mount the returned tree on the context with withModcache before
/// building.
.modDownload = \(ctx: Ctx, src: b.FS, hash: B256) b.FS {
	jc     = ctx.jc
	kernel = (linux.kernel jc)
	initrd = (guestInitrd jc)
	root   = (taskRoot jc (fetchScript ctx.env))
	disk   = (goDistDisk ctx)
	pin    = (Pin {
		.mods   = src
		.kernel = kernel
		.initrd = initrd
		.root   = root
		.roots  = (debian.caRoots jc)
		.disk   = disk
	})

	(b.downloadCheckedWith jc downloadBudget {
		.fs    = fetchMods
		.input = (#anyValue pin)
		.hash  = hash
	})
}

/// pkg is the historical name for modDownload, kept for compatibility.
.pkg = \(ctx: Ctx, src: b.FS, hash: B256) b.FS {
	(modDownload ctx src hash)
}

// ---- public compile/build/test ---------------------------------------------

/// compile compiles one package at `pkg` (a module-relative pattern such as
/// "." or "./lib") into /out/out and returns the captured output tree, so the
/// artifact is at "out": an executable for a main package or an archive for a
/// library package. The command runs on ctx.platform and targets it unless
/// ctx.env overrides GOOS/GOARCH (see withTarget); CGO is disabled. Dependencies
/// come from ctx.modcache (see withModcache); a vendor directory in modfs is
/// picked up automatically. A non-zero Go exit faults the build with the
/// guest console as the failure text.
.compile = \(ctx: Ctx, modfs: b.FS, pkg: String) b.FS {
	run = (runCommand ctx modfs ((#List String) [
		"build",
		"-trimpath",
		"-buildvcs=false",
		"-o",
		"/out/out",
		pkg,
	]))

	(#match (run 2) {
		0 => (vm.outputTree (run 0) 0),
		_ => (#apply failFs (#anyValue (run 1))),
	})
}

/// build compiles the main package at `entrypoint` (a path within modfs, e.g.
/// "./cmd/foo") into a static executable at /out/app and returns the captured
/// output tree, so the executable is at "app". It is compile with the fixed
/// output name app; a failed build faults with the guest console.
.build = \(ctx: Ctx, modfs: b.FS, entrypoint: String) b.FS {
	run = (runCommand ctx modfs ((#List String) [
		"build",
		"-trimpath",
		"-buildvcs=false",
		"-o",
		"/out/app",
		entrypoint,
	]))

	(#match (run 2) {
		0 => (vm.outputTree (run 0) 0),
		_ => (#apply failFs (#anyValue (run 1))),
	})
}

/// TestResult is the outcome of go.test: the guest exit status (0 when every
/// test passed, non-zero when a test or build failed) and the full guest
/// console (Go's test output). The exit_code is field 0, matching the old
/// CSpawnResult convention so callers keep using (res 0) with checkExit.
.TestResult = (#Struct {
	.exit_code = B8
	.console   = String
})

/// test builds and runs the module's tests with `go test ./...` in one
/// network-less machine-mode VM on ctx.platform. It returns the exit status
/// and the guest console; a non-zero exit code means the tests (or the build)
/// failed, which the caller checks with checkExit. GOOS/GOARCH overrides on
/// ctx apply to the build, but cross-compiled test binaries cannot run: test
/// on the toolchain's own platform.
.test = \(ctx: Ctx, modfs: b.FS) TestResult {
	run = (runCommand ctx modfs ((#List String) [
		"test",
		"-buildvcs=false",
		"./...",
	]))

	(TestResult {
		.exit_code = (run 2)
		.console   = (run 1)
	})
}

/// goFailed faults with `av`. It is only reached through an APPLY on a taken
/// #match arm, so an unselected arm cannot panic.
goFailed = \(av: AnyValue) Unit {
	(#panic av)
}

/// checkExit faults unless `code` is zero. It turns a non-zero go exit (for
/// example a failing test) into a failed task instead of a silently accepted
/// output tree or result.
.checkExit = \(code: B8) Unit {
	(#match code {
		0 => {},
		_ => (#apply goFailed (#anyValue (String "go: command exited with a non-zero status"))),
	})
}
