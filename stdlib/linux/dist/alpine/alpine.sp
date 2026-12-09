build = (#import "build")
linux = (#import "linux")

/// alpine.sp pins the Alpine minirootfs the build containers run on and
/// encapsulates expanding it into a wantfs tree, so callers never spell out
/// the release URL or checksum.
///
/// The minirootfs is a small musl userland: the busybox shell and its applets,
/// the musl loader, and the base /etc and /lib skeleton. It is enough to run
/// statically or dynamically linked tools that only need a shell, and is much
/// smaller than a full distribution image.
///
/// Moving the pin is an edit to this file: update `version`, `arch`, `hash`,
/// and `url` together.

/// version is the pinned Alpine release.
.version = "3.23.4"

/// arch is the CPU architecture the minirootfs is built for.
.arch = "x86_64"

/// hash is the sha256 of the minirootfs tarball for `version`/`arch`.
hash = (B256 @85498865362aa7ebececa0d725a2f2e4db7ac4e4b2850b8df21645afa0d03ee3)

/// url is the tarball's download URL.
url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-minirootfs-3.23.4-x86_64.tar.gz"

/// rootfs expands the pinned minirootfs tarball into a wantfs tree. The
/// archive is gzip-compressed, so download.tree is told to decompress it
/// before unpacking the tar.
.rootfs = \(jc: build.JobCtx) build.FS {
	(build.downloadTree jc {
		.urls        = [url]
		.hash        = hash
		.algo        = build.HashAlgo.SHA256
		.format      = build.ArchiveFormat.TAR
		.compression = build.CompressionFormat.GZIP
	})
}

/// fileAt pulls a single file out of the minirootfs.
.fileAt = \(jc: build.JobCtx, path: String) build.FS {
	(build.fileAt jc (rootfs jc) path)
}

/// libgccURL and libgccHash pin the Alpine libgcc package whose
/// libgcc_s.so.1 the rust toolchain links against and loads at run time. The
/// package version tracks the Alpine release pinned above; move them together.
libgccURL  = (String "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libgcc-15.2.0-r2.apk")
libgccHash = (B256 @4279d14cbf43311312d3a7d43619f4c15ede2e46d5608ba421ed157ded57c700)

/// libgccApk downloads the pinned libgcc package as a flat single-file FS: the
/// .apk bytes as served. The download streams through the verifier, so the
/// package never sits in memory whole.
libgccApk = \(jc: build.JobCtx) build.FS {
	(build.downloadFile jc {
		.urls        = [libgccURL]
		.hash        = libgccHash
		.algo        = build.HashAlgo.SHA256
		.compression = build.CompressionFormat.NONE
	})
}

/// libgcc expands the pinned libgcc package: the minirootfs ships no C
/// runtime, so dynamically linked tools (e.g. the musl-hosted rust
/// distribution, whose binaries need libgcc_s.so.1) mount this tree to get
/// one. The .apk is a gzip-compressed tar whose per-entry PAX headers the
/// in-process tar reader does not handle, so a container's busybox tar
/// unpacks it; libgcc_s.so.1 lands at usr/lib/libgcc_s.so.1. The extraction
/// is a job like any other, so the result is cached.
.libgcc = \(jc: build.JobCtx) build.FS {
	(libgccWith jc (build.budget jc))
}

/// libgccWith is libgcc under an explicit ceiling: the extraction is a serial,
/// low-resource job, so a smoke that budget itself passes a smaller Cost.
.libgccWith = \(jc: build.JobCtx, budget: build.Cost) build.FS {
	rootfs = (rootfs jc)
	in     = (build.fsAssemble jc [(build.ent "libgcc.apk" (libgccApk jc))])
	res    = (linux.amd64_cspawn jc budget {
		.init    = (linux.initPath "/bin/sh")
		.args    = ["/bin/sh", "-c", "set -e; mkdir -p /out; tar -xzf /in/libgcc.apk -C /out"]
		.env     = ["PATH=/usr/bin:/bin", "HOME=/tmp", "TMPDIR=/tmp"]
		.wd      = "/"
		.mounts  = [
			// The root is writable: the snapshot is the read-only lower and a
			// small tmpfs upper takes the container's rootfs writes.
			(linux.mount "/" (linux.overlay (linux.snapshot rootfs) (linux.tmpfs 10000000))),
			(linux.mount "/in" (linux.snapshot in)),
			(linux.mount "/out" (linux.output)),
			(linux.mount "/tmp" (linux.drive 8589934592)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/dev" (linux.emptyDir)),
			(linux.mount "/dev/null" (linux.devNull)),
		]
		.network = []
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})

	((res 1) 1)
}
