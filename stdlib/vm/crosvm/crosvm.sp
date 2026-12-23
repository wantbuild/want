b      = (#import "build")
git    = (#import "git")
linux  = (#import "os/linux")
rust   = (#import "lang/rust")
debian = (#import "os/linux/dist/debian")

/// downloadBudget bounds the toolchain-distribution fetches: they are
/// I/O-bound, so one core and 2 GiB are enough, including the VM's host
/// overhead. The enclosing target's timeout still bounds the step.
downloadBudget = (b.Cost {
	.memory  = 2147483648
	.cpu     = 1000000
	.timeout = 0
})

/// vendorBudget bounds the crate vendoring. Its vendor tree is large enough
/// that importing it needs more headroom than downloadBudget leaves, so this
/// is four cores and 5 GiB, including the VM's host overhead. The enclosing
/// target's timeout still bounds it.
vendorBudget = (b.Cost {
	.memory  = 5368709120
	.cpu     = 4000000
	.timeout = 0
})

/// crosvm.sp builds the pinned crosvm (https://crosvm.dev), Chrome OS's VMM,
/// for the host: a static x86_64 Linux binary. The vm executor no longer runs
/// it (it runs QEMU), but the package is kept in the standard library so a
/// host can still build the pinned binary reproducibly.
///
/// The build runs in two phases, like the other toolchain packages. A
/// network-enabled fetch vendors the crate graph with `cargo vendor` and the
/// result is audited by download.checked against vendorHash; the build itself
/// then runs with no network, reading crates from the vendored directory, so
/// a successful result is determined by the pinned inputs alone.
///
/// crosvm is not pure Rust: minijail (its C sandbox library, built from the
/// submodule cargo patches in), bindgen (libclang), and a python script that
/// compiles seccomp policies are all part of the build, so the containers run
/// the devenv root (stdlib/vm/crosvm/devenv) instead of the bare minirootfs,
/// and the musl toolchain links through gcc rather than its bundled rust-lld.
///
/// The executor does not depend on this package: it runs whatever
/// `qemu-system-x86_64` resolves to (the WANT_QEMU directory or PATH). This
/// package exists so a host can still get the pinned crosvm reproducibly, and
/// so the pin can move with the repo.

/// source fetches the pinned crosvm tree.
.source = \(jc: b.JobCtx) b.FS {
	(git.dlCommitTree jc {
		.url    = crosvm_url
		.commit = crosvm_cid
	})
}

/// minijailTree fetches the minijail tree at the revision crosvm's tree pins.
minijailTree = \(jc: b.JobCtx) b.FS {
	(git.dlCommitTree jc {
		.url    = minijail_url
		.commit = minijail_cid
	})
}

/// VendorPin is the download.checked input behind vendorPkgs: the crosvm and
/// minijail trees, the dev environment, CA roots, and Rust toolchain the fetch
/// runs against. The container pieces are built by vendorPkgs before the
/// checked download, so the fetch job itself only runs the vendoring.
.VendorPin = (#Struct {
	.src      = b.FS
	.minijail = b.FS
	.devenv   = b.FS
	.roots    = b.FS
	.rustc    = b.FS
	.cargo    = b.FS
})

/// vendorScript runs `cargo vendor --locked` over the assembled source tree.
/// The minijail submodule is spliced in first: cargo's crates-io patch and
/// jail's seccomp build both read third_party/minijail, and a git tree import
/// carries no submodule contents. The vendor directory and cargo's
/// source-replacement config are captured from /vendor, which later build
/// containers mount as CARGO_HOME (so the config's /vendor/vendor paths
/// resolve).
vendorScript = (String `set -e
echo 'nameserver 1.1.1.1' > /etc/resolv.conf
cat /etc/ssl/certs/*.crt > /tmp/ca.pem
export SSL_CERT_FILE=/tmp/ca.pem GIT_SSL_CAINFO=/tmp/ca.pem CARGO_HTTP_CAINFO=/tmp/ca.pem
mkdir -p /src/third_party
rm -rf /src/third_party/minijail
cp -a /minijail /src/third_party/minijail
mkdir -p /vendor
cd /src
cargo vendor --locked /vendor/vendor > /tmp/cargo-config.toml
cp /tmp/cargo-config.toml /vendor/config.toml
`)

/// vendorEnv is the fixed environment the vendoring fetch runs with. The
/// registry cache lives on a per-run drive: the returned tree is audited, so
/// only the vendored sources are allowed to influence it.
vendorEnv = ((#List String) [
	"PATH=/cargo/bin:/rust/bin:/usr/bin:/bin",
	"CARGO_HOME=/state/cargo",
	"HOME=/tmp",
	"TMPDIR=/tmp",
])

/// fetchVendor is the download.checked callback behind vendorPkgs. It is a
/// capture-free Proc so the download executor can apply it directly.
fetchVendor = \(dc: b.DownloadCtx, pin: AnyValue) b.FS {
	p   = (#unwrap VendorPin pin)
	jc  = dc.jobs
	res = (linux.amd64 jc (b.budget jc) {
		.init    = (linux.initPath "/bin/sh")
		.args    = ["/bin/sh", "-c", vendorScript]
		.env     = vendorEnv
		.wd      = "/"
		.mounts  = [
			(linux.mount "/" (linux.overlay (linux.snapshot p.devenv) (linux.tmpfs 10000000))),
			(linux.mount "/etc/ssl/certs" (linux.snapshot p.roots)),
			(linux.mount "/rust" (linux.snapshot p.rustc)),
			(linux.mount "/cargo" (linux.snapshot p.cargo)),
			(linux.mount "/src" (linux.overlay (linux.snapshot p.src) (linux.drive 1073741824))),
			(linux.mount "/minijail" (linux.snapshot p.minijail)),
			(linux.mount "/vendor" (linux.output)),
			(linux.mount "/state" (linux.drive 8589934592)),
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
	_ = (checkExit (res 0))

	((res 1) 1)
}

/// vendorPkgs vendors the crate graph for `src` and returns the CARGO_HOME
/// tree (the vendored crates plus config.toml). The result is audited against
/// `hash`: on a checksum mismatch the build faults with the actual checksum,
/// which should be pasted into versions.sp.
.vendorPkgs = \(jc: b.JobCtx, src: b.FS, minijail: b.FS, devenvRoot: b.FS, hash: B256) b.FS {
	rctx = (rust.new jc downloadBudget rust.x86_64_linux rust.LATEST)
	pin  = (VendorPin {
		.src      = src
		.minijail = minijail
		.devenv   = devenvRoot
		.roots    = (debian.caRoots jc)
		.rustc    = (rust.rustcDist rctx)
		.cargo    = (rust.cargoDist rctx)
	})

	(b.downloadCheckedWith jc vendorBudget {
		.fs    = fetchVendor
		.input = (#anyValue pin)
		.hash  = hash
	})
}

/// buildScript assembles the source tree and builds the crosvm binary. The
/// build is offline: every crate comes from the vendored CARGO_HOME. The
/// default features are disabled (they pull in GPU, audio, and USB
/// dependencies the executor does not use) except `qcow`, which the vm
/// executor's qcow2 block devices require, and `net`, which supplies the
/// guest's virtio-net device and the `--vhost-user type=net` frontend the
/// executor drives with a userspace backend. gcc is the linker: the
/// binary has C components (minijail, libcap), so the musl-hosted toolchain's
/// own rust-lld and self-contained libraries do not apply.
buildScript = (String `set -e
mkdir -p /src/third_party
rm -rf /src/third_party/minijail
cp -a /minijail /src/third_party/minijail
cd /src
# Build scripts are Rust programs built for the host, and crosvm's
# minijail-sys build script runs bindgen, which loads libclang with dlopen.
# The musl-hosted toolchain defaults to static binaries, and a static musl
# binary has no dynamic loader, so dlopen fails with "Dynamic loading not
# supported". Wrap rustc so build scripts link dynamically (the devenv
# provides the musl loader and libgcc); target crates keep the static default,
# so the crosvm binary stays self-contained.
printf '%s\n' '#!/bin/sh' 'rustc="$1"; shift' 'case "$*" in' '  *build_script_build*) exec "$rustc" "$@" -C target-feature=-crt-static ;;' '  *) exec "$rustc" "$@" ;;' 'esac' > /tmp/rustc-wrap.sh
chmod +x /tmp/rustc-wrap.sh
# Disable the device seccomp filters. The virtio-fs device's embedded policy
# kills the device with SIGSYS when the guest's overlayfs issues a syscall the
# policy denies (e.g. an xattr syscall on the lower layer). The VM itself is the
# isolation boundary here, so the filter is dropped rather than widened.
sed -i -e 's/^[[:space:]]*jail\.use_seccomp_filter();/\/\/ use_seccomp_filter() disabled/' \
	-e 's/^[[:space:]]*j\.use_seccomp_filter();/\/\/ use_seccomp_filter() disabled/' \
	jail/src/helpers.rs \
	devices/device_virtio_fs/src/vhost_user/sys/linux.rs
RUSTC_WRAPPER=/tmp/rustc-wrap.sh cargo build --release --locked --offline --no-default-features --features qcow,net
cp /target/release/crosvm /out/crosvm
`)

/// buildEnv is the fixed environment the build runs with. CARGO_HOME is the
/// vendor tree (see vendorPkgs); the target directory is a named cache volume,
/// so recompiles are skipped across runs. HOME and TMPDIR are scratch.
buildEnv = ((#List String) [
	"PATH=/cargo/bin:/rust/bin:/usr/bin:/bin",
	"CARGO_HOME=/vendor",
	"CARGO_TARGET_DIR=/target",
	"CARGO_NET_OFFLINE=true",
	"CC=gcc",
	"CXX=g++",
	"HOME=/tmp",
	"TMPDIR=/tmp",
])

/// package builds the crosvm binary and returns the output tree, with
/// `crosvm` at its root.
.package = \(jc: b.JobCtx, src: b.FS, minijail: b.FS, devenvRoot: b.FS, vendor: b.FS) b.FS {
	rctx  = (rust.new jc (b.budget jc) rust.x86_64_linux rust.LATEST)
	rootf = (rust.rustcDist rctx)
	cargo = (rust.cargoDist rctx)
	res   = (linux.amd64 jc (b.budget jc) {
		.init    = (linux.initPath "/bin/sh")
		.args    = ["/bin/sh", "-c", buildScript]
		.env     = buildEnv
		.wd      = "/src"
		.mounts  = [
			// The root is writable: the snapshot is the read-only lower and a
			// small tmpfs upper takes the container's rootfs writes.
			(linux.mount "/" (linux.overlay (linux.snapshot devenvRoot) (linux.tmpfs 10000000))),
			(linux.mount "/rust" (linux.snapshot rootf)),
			(linux.mount "/cargo" (linux.snapshot cargo)),
			// The source is writable via a drive upper: the minijail copy and
			// any build scratch land there and are discarded with the run.
			(linux.mount "/src" (linux.overlay (linux.snapshot src) (linux.drive 1073741824))),
			(linux.mount "/minijail" (linux.snapshot minijail)),
			// The vendor tree is CARGO_HOME, writable so cargo can write its
			// package cache; the writes land on a discarded drive.
			(linux.mount "/vendor" (linux.overlay (linux.snapshot vendor) (linux.drive 1073741824))),
			(linux.mount "/target" (linux.cache (b.cache jc "crosvm-target"))),
			(linux.mount "/out" (linux.output)),
			(linux.mount "/tmp" (linux.drive 8589934592)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/sys" (linux.sysfs)),
			(linux.mount "/sys/fs/cgroup" (linux.cgroup2fs)),
			(linux.mount "/dev" (linux.devnodes)),
			(linux.mount "/dev/pts" (linux.devpts)),
			(linux.mount "/dev/shm" (linux.tmpfs 268435456)),
			(linux.mount "/run" (linux.emptyDir)),
		]
		.network = [
			(linux.net "lo" (linux.loopback)),
		]
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})
	_ = (checkExit (res 0))

	((res 1) 1)
}

/// crosvmFailed faults with `av`. It is only reached through an APPLY on a
/// taken #match arm, so an unselected arm cannot panic.
crosvmFailed = \(av: AnyValue) Unit {
	(#panic av)
}

/// checkExit faults unless `code` is zero, so a failed build cannot yield a
/// partial output tree that later steps read as success.
checkExit = \(code: B8) Unit {
	(#match code {
		0 => {},
		_ => (#apply crosvmFailed (#anyValue (String "crosvm: build exited with a non-zero status"))),
	})
}

/// dist produces the pinned crosvm for the host and returns a tree holding
/// the `crosvm` binary.
.dist = \(jc: b.JobCtx) b.FS {
	src     = (source jc)
	minjail = (minijailTree jc)
	denv    = (root jc)
	vendor  = (vendorPkgs jc src minjail denv vendorHash)

	(package jc src minjail denv vendor)
}
