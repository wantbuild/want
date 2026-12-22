b      = (#import "build")
linux  = (#import "os/linux")
alpine = (#import "os/linux/dist/alpine")

/// installBudget bounds the offline package install: it is I/O-bound, so one
/// core and 2 GiB are enough, including the VM's host overhead. The enclosing
/// target's timeout still bounds the step.
installBudget = (b.Cost {
	.memory  = 2147483648
	.cpu     = 1000000
	.timeout = 0
})

/// devenv.sp builds the Alpine userland the crosvm build containers run in:
/// the pinned minirootfs plus the packages `pins` names, installed offline.
/// The result is a complete Alpine root (shell, loader, C toolchain, headers,
/// python3), so a build container only has to mount it as its root.
///
/// Nothing here is resolved against an apk repository: Alpine's v3.23 branch
/// gets package updates, so an index-driven `apk add` would capture a
/// different tree whenever the branch moved, and the audited devenvHash would
/// rot. Each package is fetched by its versioned URL instead, audited against
/// its own sha256, and apk installs exactly those files with no network.

/// fileName spells a pin's .apk file name, e.g. "build-base-0.5-r3.apk".
fileName = \(p: ApkPin) String {
	(#flatten (#list [p.name, "-", p.version, ".apk"]))
}

/// url is the .apk's download URL: the pinned branch's main repository. All
/// of the closure lives in main (see versions.sp), so nothing else picks the
/// repository.
url = \(p: ApkPin) String {
	(#flatten (#list ["https://dl-cdn.alpinelinux.org/alpine/", alpine_branch, "/main/x86_64/", (fileName p)]))
}

/// fetch fetches one pinned .apk, audited against its own sha256.
fetch = \(jc: b.JobCtx, p: ApkPin) b.FS {
	(b.downloadFile jc {
		.urls        = [(url p)]
		.hash        = p.hash
		.algo        = b.HashAlgo.SHA256
		.compression = b.CompressionFormat.NONE
	})
}

/// packagesTree fetches every pinned .apk into one tree, each under its file
/// name, so the install mounts one snapshot and installs its files.
packagesTree = \(jc: b.JobCtx) b.FS {
	(b.fsAssemble jc (#map pins \(p: ApkPin) b.AssembleEnt {
		(b.ent (fileName p) (fetch jc p))
	}))
}

/// installScript installs the pinned packages into /env. It seeds /env from
/// the minirootfs first: apk needs a working Alpine root to install into (a
/// shell, the loader, and a package database) and to run package scripts in.
installScript = (String `set -e
mkdir -p /env
for d in bin etc lib opt root run sbin srv usr var; do
	if [ -e "/$d" ]; then cp -a "/$d" /env/; fi
done
: > /tmp/no-repos
/sbin/apk --root /env --arch x86_64 --repositories-file /tmp/no-repos --allow-untrusted --no-network add /pkgs/*.apk
# apk's database, repository config, and install log are install-time
# bookkeeping, not part of the userland: the devenv is mounted as a container
# root and never runs apk itself. They must go: the db's script archive is a
# gzip stream with an install-time header and apk.log records install times,
# so leaving either in would make the captured tree differ on every install
# and the audited checksum would never hold.
rm -rf /env/lib/apk /env/etc/apk /env/var/cache/apk /env/var/log/apk.log
`)

/// RootPin is the download.checked input behind root: the minirootfs and the
/// tree of pinned .apk files.
.RootPin = (#Struct {
	.rootfs   = b.FS
	.packages = b.FS
})

/// fetchDevenv is the download.checked callback behind root: it installs the
/// pinned packages into an output mount in a container with no network and
/// returns the resulting root tree. It is a capture-free Proc so the download
/// executor can apply it directly.
fetchDevenv = \(dc: b.DownloadCtx, pin: AnyValue) b.FS {
	p   = (#unwrap RootPin pin)
	jc  = dc.jobs
	res = (linux.amd64 jc (b.budget jc) {
		.init    = (linux.initPath "/bin/sh")
		.args    = ["/bin/sh", "-c", installScript]
		.env     = ["PATH=/usr/bin:/bin", "HOME=/tmp", "TMPDIR=/tmp"]
		.wd      = "/"
		.mounts  = [
			// The root is writable: the snapshot is the read-only lower and a
			// small tmpfs upper takes the container's rootfs writes.
			(linux.mount "/" (linux.overlay (linux.snapshot p.rootfs) (linux.tmpfs 10000000))),
			(linux.mount "/pkgs" (linux.snapshot p.packages)),
			(linux.mount "/env" (linux.output)),
			(linux.mount "/tmp" (linux.tmpfs 67108864)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/dev" (linux.emptyDir)),
			(linux.mount "/dev/null" (linux.devNull)),
		]
		.network = []
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})
	_ = (checkExit (res 0))

	((res 1) 1)
}

/// root returns the pinned dev-environment tree, audited by download.checked
/// against devenvHash; on a checksum mismatch the build faults with the
/// actual checksum, which should be pasted into versions.sp.
.root = \(jc: b.JobCtx) b.FS {
	pin = (RootPin {
		.rootfs   = (alpine.rootfs jc)
		.packages = (packagesTree jc)
	})

	(b.downloadCheckedWith jc installBudget {
		.fs    = fetchDevenv
		.input = (#anyValue pin)
		.hash  = devenvHash
	})
}
