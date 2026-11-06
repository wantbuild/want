//! vmzig builds Zig code inside a VM. It is deliberately self-contained: it
//! imports only build and vm, never stdlib/linux (whose facade imports this
//! package back), so a package can compile a Zig binary for a guest without a
//! host container.
//!
//! The VM boots the pinned Alpine netboot kernel and initramfs (for the
//! virtio-fs modules) with a small shell /init that mounts the pinned Zig
//! toolchain (fs0) at /zig, the source (fs1) at /src, and the output (fs2) at
//! /out, then runs `zig build --prefix /out`. The toolchain is static and
//! self-contained, so the Alpine initramfs's busybox is all the userland the
//! build needs. The init also opens the executor's vhost-user-console ports
//! named `stdout` and `stderr` and dup2s them onto its fds, so the build's two
//! streams land in the job's `stdout` and `stderr` logs separately.
b  = (#import "build")
vm = (#import "vm")

/// vmzigInit renders the guest /init. It mounts the three shares the build
/// task declares (in order: toolchain, source, output), copies the source onto
/// a writable tmpfs (a build may write into its own tree, e.g. a generated
/// embedded file), gives zig a writable home and caches, and runs the build.
/// `args` are extra arguments to `zig build` (after `--prefix /out`), e.g.
/// ["-Dtarget=x86_64-linux-musl"]. `set -e` makes any failed step exit
/// non-zero from PID 1, so the kernel panics and crosvm reports a failure
/// instead of a cached partial result.
vmzigInit = \(args: (#List String)) String {
	(#flatten (#list [
		(String `#!/bin/busybox sh
set -e
/bin/busybox --install -s /bin
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev
for m in virtio virtio_ring virtio_pci virtio_console virtiofs fuse; do
	modprobe $m 2>/dev/null || true
done
# Connect this process's stdout/stderr to the vhost-user-console ports the
# executor attaches. The ports are named by the host backend; wait briefly for
# the driver to publish the names, then redirect. If the device is missing
# (e.g. an older crosvm), leave the streams on the serial console.
stdout_dev=
stderr_dev=
for attempt in 1 2 3 4 5 6 7 8 9 10; do
	for p in /sys/class/virtio-ports/*; do
		[ -e "$p/name" ] || continue
		name=$(cat "$p/name" 2>/dev/null) || continue
		case "$name" in
			stdout) stdout_dev="/dev/${p##*/}" ;;
			stderr) stderr_dev="/dev/${p##*/}" ;;
		esac
	done
	if [ -n "$stdout_dev" ] && [ -n "$stderr_dev" ]; then break; fi
	sleep 0.1
done
if [ -n "$stdout_dev" ]; then exec 1>"$stdout_dev"; fi
if [ -n "$stderr_dev" ]; then exec 2>"$stderr_dev"; fi
mkdir -p /zig /src /out /tmp /work
mount -t virtiofs fs0 /zig
chmod +x /zig/zig
mount -t virtiofs fs1 /src
mount -t virtiofs fs2 /out
mount -t tmpfs -o size=4g tmpfs /tmp
mount -t tmpfs -o size=4g tmpfs /work
cp -a /src/. /work/
export HOME=/tmp ZIG_GLOBAL_CACHE_DIR=/tmp/zig-global ZIG_LOCAL_CACHE_DIR=/tmp/zig-local
cd /work
/zig/zig build --prefix /out`),
		(#flatten (#map args \(a: String) String {
			(#flatten (#list [" ", a]))
		})),
		(String `
sync
poweroff -f
`),
	]))
}

/// build runs `zig build --prefix /out <args>` over `src` inside a VM and
/// returns the captured /out tree. `budget` is the VM job's resource ceiling.
/// Nothing is cached across runs except what the build itself declares, and no
/// host container is involved.
.build = \(jc: b.JobCtx, budget: b.Cost, src: b.FS, args: (#List String)) b.FS {
	toolchain = (dist jc x86_64_linux LATEST)
	initfs    = (b.file jc (vmzigInit args) 0o100755)
	vres      = (vm.amd64 jc budget {
		.kernel  = (vm.kernel jc)
		.kargs   = []
		.initrd  = (vm.some (vm.initrd jc (b.fsAssemble jc [(b.ent "init" initfs)])))
		.block   = []
		.fs      = [
			(vm.snapshotShare toolchain),
			(vm.snapshotShare src),
			(vm.outputShare (B64 4294967296)),
		]
		.network = []
	})

	(vm.outputTree vres)
}
