build = (#import "build")
linux = (#import "os/linux")

/// unpackBudget is the ceiling rootfs unpacking runs under: it is I/O-bound,
/// so one core and 2 GiB are enough, including the VM's host overhead. The
/// enclosing target's timeout still bounds the step.
unpackBudget = (build.Cost {
	.memory  = 2147483648
	.cpu     = 1000000
	.timeout = 0
})

/// pull pulls the OCI image described by task (the registry base including
/// its /v2/ API path, the repository path, the manifest digest algorithm and
/// the pinned digest) through the download executor, returning the image as
/// a read-only OCI layout FS.
.pull = \(jc: build.JobCtx, task: build.OCIImageTask) build.FS {
	(build.downloadOciImage jc task)
}

/// umoci downloads the pinned umoci release binary through the download
/// executor, returning it as a flat single-file FS (the executable at the
/// root, the shape linux.initMemfd wants).
umoci = \(jc: build.JobCtx) build.FS {
	(build.downloadFile jc {
		.urls        = ["https://github.com/opencontainers/umoci/releases/download/v0.6.0/umoci.linux.amd64"]
		.hash        = @b51c267ec394499e42c6fde47f240b7b7dba57ea49df0b5acd304378b82a3b71
		.algo        = build.HashAlgo.SHA256
		.compression = build.CompressionFormat.NONE
	})
}

/// rootfs materializes the root filesystem of a pulled image by unpacking its
/// OCI layout inside a fresh container: umoci raw-unpacks /image:latest into
/// the writable /out mount, which is captured back as a wantfs tree.
.rootfs = \(jc: build.JobCtx, img: build.FS) build.FS {
	(rootfsWith jc unpackBudget img)
}

/// rootfsWith is rootfs under an explicit ceiling: unpacking an image is a
/// serial, low-resource job, so a caller can hand it less than the whole
/// machine.
.rootfsWith = \(jc: build.JobCtx, budget: build.Cost, img: build.FS) build.FS {
	umi = (umoci jc)
	res = (linux.amd64 jc budget {
		.init    = (linux.initMemfd umi)
		.args    = ["umoci", "raw", "unpack", "--rootless", "--image", "/image:latest", "/out"]
		.env     = ["PATH=/usr/bin"]
		.wd      = "/"
		.mounts  = [
			(linux.mount "/image" (linux.snapshot img)),
			(linux.mount "/out" (linux.output)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/dev" (linux.emptyDir)),
		]
		.network = []
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})

	((res 1) 1)
}

/// fileAtPath picks a single file out of a pulled image's root, returning it
/// as a flat single-file FS.
.fileAtPath = \(jc: build.JobCtx, img: build.FS, path: String) build.FS {
	(build.fileAt jc img path)
}
