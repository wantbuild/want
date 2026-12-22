b      = (#import "build")
linux  = (#import "os/linux")
alpine = (#import "os/linux/dist/alpine")
debian = (#import "os/linux/dist/debian")

/// qemu.sp gives the QEMU VMM a pinned distribution, mirroring lang/zig and
/// lang/go: a Ctx names the platform and version, and dist fetches and
/// re-roots the pinned release. QEMU has no official binary distribution, so
/// the pinned release is the source tarball (see dist.sp); building and
/// running it are later work.

/// Ctx defines a QEMU environment: the job port any build spawns through, the
/// resource ceiling it runs under, and the platform and version of the
/// distribution to fetch. Callers set it up once with new and hand it to
/// dist; a later build step will read the same context.
.Ctx = (#Struct {
	.jc       = b.JobCtx
	.budget   = b.Cost
	.platform = Platform
	.version  = Version
})

/// new creates a new Ctx. `platform` and `version` select the distribution to
/// fetch (see dist); `jc` and `budget` are the job resources a build runs
/// under.
.new = \(jc: b.JobCtx, budget: b.Cost, platform: Platform, version: Version) Ctx {
	(Ctx {
		.jc       = jc
		.budget   = budget
		.platform = platform
		.version  = version
	})
}

// ---- runnable snapshot (Alpine packages) --------------------------------

// QEMU ships no prebuilt binaries, so the runnable VMMs are extracted from the
// pinned Alpine release instead: install the qemu-system-* packages in an
// Alpine container with the network, then copy the binaries, the musl loader
// and libraries, and QEMU's firmware into a tree. The tree carries wrapper
// scripts (see installScript) that exec the musl-linked binaries through the
// musl loader, so it runs on a glibc host like the zig test container without
// shadowing its libc.

/// Pin is the download.checked input behind snapshot: the Alpine rootfs and
/// CA roots the fetch container mounts.
.Pin = (#Struct {
	.rootfs = b.FS
	.roots  = b.FS
})

/// installScript installs the QEMU system emulators and extracts a runnable
/// tree. apk resolves the dependencies from the release branch; the result is
/// audited by download.checked. /qemu is where the zig test container mounts
/// the tree, so the wrapper scripts name the loader and firmware there.
installScript = (String `set -e
echo 'nameserver 1.1.1.1' > /etc/resolv.conf
cat /etc/ssl/certs/* > /tmp/ca.pem
export SSL_CERT_FILE=/tmp/ca.pem
apk add --no-cache qemu-system-x86_64 qemu-system-aarch64 qemu-system-riscv64
mkdir -p /out/bin /out/usr/bin /out/usr/lib /out/lib /out/usr/share
cp -a /usr/bin/qemu-system-* /out/usr/bin/ 2>/dev/null || true
cp -a /usr/lib/* /out/usr/lib/ 2>/dev/null || true
cp -a /lib/* /out/lib/ 2>/dev/null || true
cp -a /usr/share/qemu /out/usr/share/ 2>/dev/null || true
for q in qemu-system-x86_64 qemu-system-aarch64 qemu-system-riscv64; do
	printf '#!/bin/sh\nexec /qemu/lib/ld-musl-x86_64.so.1 --library-path /qemu/lib:/qemu/usr/lib /qemu/usr/bin/%s -L /qemu/usr/share/qemu "$@"\n' "$q" > /out/bin/$q
	chmod 755 /out/bin/$q
done
`)

/// snapshotBudget is the fetch's claim, kept small. The fetch is a one-time,
/// cached input; a whole-budget claim here would make the parent target's
/// claim sum (this fetch plus the zig container's whole-budget claim) exceed
/// the root budget and fail admission with ResourceLimitExceeded. A small,
/// non-zero claim is enough because the install is bounded and cached; 3 GiB
/// leaves the guest room for apk plus the VM's host overhead.
snapshotBudget = (b.Cost {
	.memory  = 3221225472
	.cpu     = 8000000
	.timeout = 0
})

/// fetchQemu is the download.checked callback behind snapshot: it installs the
/// Alpine QEMU packages in a network-enabled container and returns the
/// extracted tree. The root overlay's writable layer is a drive, because the
/// installed emulators are large. It is a capture-free Proc so the download
/// executor can apply it directly.
.fetchQemu = \(dc: b.DownloadCtx, pin: AnyValue) b.FS {
	p   = (#unwrap Pin pin)
	jc  = dc.jobs
	res = (linux.amd64 jc snapshotBudget {
		.init    = (linux.initPath "/bin/sh")
		.args    = ["/bin/sh", "-c", installScript]
		.env     = ["PATH=/sbin:/usr/sbin:/bin:/usr/bin", "HOME=/tmp", "TMPDIR=/tmp"]
		.wd      = "/"
		.mounts  = [
			(linux.mount "/" (linux.overlay (linux.snapshot p.rootfs) (linux.drive 8589934592))),
			(linux.mount "/etc/ssl/certs" (linux.snapshot p.roots)),
			(linux.mount "/out" (linux.output)),
			(linux.mount "/tmp" (linux.drive 8589934592)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/dev" (linux.emptyDir)),
			(linux.mount "/dev/null" (linux.devNull)),
		]
		.network = [
			(linux.net "eth0" (linux.internet dc.internet)),
		]
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})
	// A failed install must fault here, not return a partial tree whose hash
	// only fails later: the exit code is the fetch's primary result.
	_ = (checkExit (res 0))

	((res 1) 1)
}

/// fetchFailed faults with `av`. It is only reached through an APPLY on a taken
/// #match arm, so an unselected arm cannot panic.
fetchFailed = \(av: AnyValue) Unit {
	(#panic av)
}

/// checkExit faults unless `code` is zero.
checkExit = \(code: B8) Unit {
	(#match code {
		0 => {},
		_ => (#apply fetchFailed (#anyValue (String "qemu: install exited with a non-zero status"))),
	})
}

/// snapshot installs the pinned Alpine QEMU packages and returns a tree of the
/// runnable emulators (plus their musl loader, libraries, and firmware). The
/// result is audited by download.checked against `hash`: on a checksum
/// mismatch the build faults with the actual checksum, which should be pasted
/// back into the caller. Mount it at /qemu and put /qemu/bin first on PATH (the
/// wrappers there name /qemu).
.snapshot = \(jc: b.JobCtx, hash: B256) b.FS {
	pin = (Pin {
		.rootfs = (alpine.rootfs jc)
		.roots  = (debian.caRoots jc)
	})

	(b.downloadCheckedWith jc snapshotBudget {
		.fs    = fetchQemu
		.input = (#anyValue pin)
		.hash  = hash
	})
}
