b      = (#import "build")
linux  = (#import "linux")
alpine = (#import "linux/dist/alpine")

/// LATEST is the latest version of rust
.LATEST = v1_99_1

/// Version is a tagged version of rust and the sha256 of its combined
/// installer tarball. The combined tarball bundles every component (rustc,
/// cargo, rust-std, and the rest) for one platform, so a single hash pins one
/// (platform, version) pair; dist extracts the components this module uses
/// from it. Moving the pin is an edit to versions.sp: define a new Version
/// there and point LATEST at it, or pass the Version to new directly to force
/// a version this module does not track.
.Version = (#Struct {
	.tag  = String
	.hash = B256
})

/// Platform is an instruction set architecture and operating system pair
.Platform = (#Struct {
	.arch = String
	.os   = String
})

/// x86_64_linux is the platform the pinned distributions target. Its host
/// triple is x86_64-unknown-linux-musl: the toolchain is musl-hosted, so the
/// build containers run the pinned Alpine minirootfs and produce static musl
/// binaries.
.x86_64_linux = (Platform {
	.arch = "x86_64"
	.os   = "linux"
})

/// triple spells a Platform the way the rust distribution names its host
/// toolchains, e.g. "x86_64-unknown-linux-musl". Only musl hosts are wired
/// up: the toolchain links user code with the bundled self-contained musl via
/// rust-lld, so no C toolchain is needed in the container.
triple = \(platform: Platform) String {
	(#flatten (#list [platform.arch, "-unknown-", platform.os, "-musl"]))
}

/// tarballName is the combined installer archive's file name for `platform`
/// and `ver`, e.g. "rust-1.99.1-x86_64-unknown-linux-musl.tar.gz".
tarballName = \(platform: Platform, ver: Version) String {
	(#flatten (#list ["rust-", ver.tag, "-", (triple platform), ".tar.gz"]))
}

/// topDir is the directory the combined installer tarball unpacks into, e.g.
/// "rust-1.99.1-x86_64-unknown-linux-musl". Inside it each component sits in
/// its own directory: "rustc", "cargo", "rust-std-<triple>", and so on.
topDir = \(platform: Platform, ver: Version) String {
	(#flatten (#list ["rust-", ver.tag, "-", (triple platform)]))
}

/// url is the installer tarball's download URL. static.rust-lang.org serves
/// the versioned tarballs without a release-date directory, and the served
/// object is the same one the dated archive path holds.
url = \(platform: Platform, ver: Version) String {
	(#flatten (#list ["https://static.rust-lang.org/dist/", (tarballName platform ver)]))
}

/// tarball downloads the combined rust distribution pinned by `ctx`
/// (ctx.platform and ctx.version) through the download executor as a flat
/// single-file FS: the archive's sha256 is checked over the downloaded bytes
/// and the .tar.gz is kept as-is. The download streams through the verifier,
/// so the multi-hundred-megabyte archive never sits in memory whole. The
/// gzip variant is pinned rather than the smaller xz one because gzip
/// decompression streams and xz decompression does not: the xz decoder
/// buffers whole blocks, and a toolchain-sized block does not fit memory.
tarball = \(ctx: Ctx) b.FS {
	(b.downloadFile ctx.jc {
		.urls        = [(url ctx.platform ctx.version)]
		.hash        = ctx.version.hash
		.algo        = b.HashAlgo.SHA256
		.compression = b.CompressionFormat.NONE
	})
}

/// extractScript is the shell command dist runs. Busybox tar decompresses the
/// gzip archive and extracts the components named; --strip-components drops
/// the installer tarball's top-level directory. The standard library is then
/// moved inside the compiler component at lib/rustlib/<triple>/lib, where
/// rustc's sysroot lookup finds it, so the captured tree is a single
/// ready-to-mount compiler (with cargo beside it). Only the components this
/// module mounts are extracted: the documentation, clippy, rustfmt, and
/// llvm-tools components stay in the tarball.
extractScript = \(ctx: Ctx) String {
	top    = (topDir ctx.platform ctx.version)
	std    = (#flatten (#list ["rust-std-", (triple ctx.platform)]))
	stdlib = (#flatten (#list ["lib/rustlib/", (triple ctx.platform)]))

	(#flatten (#list [
		"set -e; cd /out; tar -xzf /in/rust.tar.gz --strip-components=1 ",
		top,
		"/rustc ",
		top,
		"/cargo ",
		top,
		"/",
		std,
		"; mkdir -p /out/rustc/",
		stdlib,
		"; mv /out/",
		std,
		"/",
		stdlib,
		"/lib /out/rustc/",
		stdlib,
		"/lib; rm -rf /out/",
		std,
	]))
}

/// dist expands the pinned distribution into the component directories this
/// module mounts: rustc (with rustdoc and the bundled rust-lld), cargo, and
/// the target standard library. An Alpine container extracts just those
/// members from the archive with busybox tar; the captured output is the
/// component tree. The other members of this file re-root it at one component
/// each. The extraction is a job like any other, so the result is cached and
/// the download and extraction run once per pinned distribution.
dist = \(ctx: Ctx) b.FS {
	rootfs = (alpine.rootfs ctx.jc)
	in     = (b.fsAssemble ctx.jc [(b.ent "rust.tar.gz" (tarball ctx))])
	res    = (linux.amd64_cspawn ctx.jc downloadBudget {
		.init    = (linux.initPath "/bin/sh")
		.args    = ["/bin/sh", "-c", (extractScript ctx)]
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

/// rustcDist picks the compiler component out of the pinned distribution: the
/// rustc binary and its driver libraries, rustdoc, the bundled rust-lld
/// linker at lib/rustlib/<triple>/bin/rust-lld, and the target standard
/// library at lib/rustlib/<triple>/lib (dist merges it in there). Mount it at
/// /rust; it is a complete sysroot.
.rustcDist = \(ctx: Ctx) b.FS {
	(b.pickRoot ctx.jc (dist ctx) "rustc")
}

/// cargoDist picks cargo out of the pinned distribution. Mount it at /cargo
/// and put /cargo/bin on PATH.
.cargoDist = \(ctx: Ctx) b.FS {
	(b.pickRoot ctx.jc (dist ctx) "cargo")
}

/// stdDist picks the target standard library out of the compiler component:
/// the precompiled rlibs plus the self-contained musl crt objects, libc, and
/// unwind library that let rust-lld link static musl binaries with no C
/// toolchain. It is the subtree rustc reads when mounted with rustcDist; pick
/// it directly only to mount the standard library somewhere else.
.stdDist = \(ctx: Ctx) b.FS {
	(b.pickRoot ctx.jc (dist ctx) (#flatten (#list [
		"rustc/lib/rustlib/",
		(triple ctx.platform),
		"/lib",
	])))
}
