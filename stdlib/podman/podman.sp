bld    = (#import "build")
linux  = (#import "linux")
docker = (#import "docker")
vm     = (#import "vm")

/// podman builds and runs container images with podman. podman runs directly
/// in a VM guest rather than inside an nnc container: the guest's root is the
/// podman rootfs, and its init mounts the inputs and then runs the podman
/// command as real root. podman therefore has cgroups, BPF, and rlimits the
/// way a host does -- inside an nnc user namespace crun cannot raise its
/// RLIMITs or load the cgroup-device BPF, so those had to be worked around.
///
/// Images are OCI image layout directories (as produced by docker.pull),
/// loaded into podman storage before a build or run. Every entry point takes a
/// build.JobCtx, so the library is usable from a build target's `ctx.jobs` as
/// well as from a run script.
///
/// Podman's writable state (graphroot, temp staging) is backed by host-disk
/// `drive` mounts, not tmpfs: a container image does not fit in the small
/// in-memory root tmpfs. The guest root itself is a writable virtio-fs share,
/// so podman can write into its own rootfs (and containers can pivot_root).

/// amd64Digest is the x86_64 image manifest digest for
/// quay.io/podman/stable:latest. resolveManifest does not filter a multi-arch
/// index by architecture (the first entry is arm64), so pin the per-arch
/// manifest digest.
amd64Digest = \() B256 {@21ad5b3528312fb387a656e4446a2f7ecc5f2d39a973a6180ec8490ad0039ebd}

/// Image is an OCI image layout directory: index.json, oci-layout, blobs/.
.Image = bld.FS

/// NamedImage is an image loaded into podman storage under `name`. The load
/// script tags it `localhost/<name>:latest`, so a Dockerfile FROM must use that
/// reference (or an unqualified `<name>` if it resolves locally).
.NamedImage = (#Struct {
	.name  = String
	.image = Image
})

/// toolchain pulls the pinned podman image and materializes its rootfs. It is
/// the container root podman runs in.
.toolchain = \(jc: bld.JobCtx) bld.FS {
	(toolchainWith jc (bld.budget jc))
}

/// toolchainWith is toolchain under an explicit ceiling for the rootfs
/// unpack, so a smoke that budget itself does not hand it the whole machine.
.toolchainWith = \(jc: bld.JobCtx, budget: bld.Cost) bld.FS {
	(docker.rootfsWith jc budget (docker.pull jc {
		.url  = "https://quay.io/v2/"
		.repo = "podman/stable"
		.algo = "sha256"
		.hash = (amd64Digest)
	}))
}

/// buildScript is the static build script; it reads $IMAGE, $BASE and
/// $DOCKERFILE from the environment.
buildScript = \() String {
	`set -e; \
     P='podman --storage-driver=vfs --storage-opt vfs.ignore_chown_errors=true --events-backend=file --cgroup-manager=cgroupfs'; \
     r=$(tar -C $IMAGE -cf - . | $P load 2>&1 | sed -n 's/^Loaded image: //p' | tail -1); \
     $P tag $r localhost/$BASE:latest; \
     $P build --isolation=oci --network=host -t localhost/out:latest -f /context/$DOCKERFILE /context; \
     $P save --format oci-dir -o /out localhost/out:latest; \
     echo PODMAN-BUILD-DONE`
}

/// runScript is the static run script; it reads $IMAGE, $BASE and $CMD from
/// the environment.
runScript = \() String {
	`set -e; \
     P='podman --storage-driver=vfs --storage-opt vfs.ignore_chown_errors=true --events-backend=file --cgroup-manager=cgroupfs'; \
     r=$(tar -C $IMAGE -cf - . | $P load 2>&1 | sed -n 's/^Loaded image: //p' | tail -1); \
     $P tag $r localhost/$BASE:latest; \
     $P run --rm --network=none --cgroups=disabled --tmpfs /dev/pts localhost/$BASE:latest $CMD`
}

/// BuildSpec is a Dockerfile build: `context` is mounted read-only at
/// /context, `dockerfile` is its path within the context, and `base` is the
/// image the Dockerfile's FROM names.
.BuildSpec = (#Struct {
	.context    = bld.FS
	.dockerfile = String
	.base       = NamedImage
})

/// buildImage runs `podman build` and returns the built image as an oci-dir.
.buildImage = \(jc: bld.JobCtx, spec: BuildSpec) bld.FS {
	(buildImageWith jc (bld.budget jc) spec)
}

/// buildImageWith is buildImage under an explicit ceiling for the podman
/// container, so a smoke that budget itself does not hand it the whole
/// machine.
.buildImageWith = \(jc: bld.JobCtx, budget: bld.Cost, spec: BuildSpec) bld.FS {
	tool = (toolchainWith jc budget)
	root = (vmRoot jc tool [
		"PATH=/usr/sbin:/usr/bin:/sbin:/bin",
		"HOME=/root",
		"IMAGE=/images/base",
		(#flatten (#list ["BASE=", spec.base.name])),
		(#flatten (#list ["DOCKERFILE=", spec.dockerfile])),
	] (buildScript))
	vres = (vm.amd64 jc budget (vmBuildTask jc root spec))

	(vm.outputTree vres)
}

/// RunSpec is a container run: an image and the container command line. The
/// container's output goes to the job log.
.RunSpec = (#Struct {
	.image = NamedImage
	.cmd   = String
})

/// run loads spec.image and runs it with spec.cmd, returning the container's
/// exit code. The container's output goes to the job log.
.run = \(jc: bld.JobCtx, spec: RunSpec) linux.CSpawnResult {
	(runWith jc (bld.budget jc) spec)
}

/// runWith is run under an explicit ceiling for the podman container, so a
/// smoke that budget itself does not hand it the whole machine.
.runWith = \(jc: bld.JobCtx, budget: bld.Cost, spec: RunSpec) linux.CSpawnResult {
	tool = (toolchainWith jc budget)
	root = (vmRoot jc tool [
		"PATH=/usr/sbin:/usr/bin:/sbin:/bin",
		"HOME=/root",
		"IMAGE=/images/base",
		(#flatten (#list ["BASE=", spec.image.name])),
		(#flatten (#list ["CMD=", spec.cmd])),
	] (runScript))
	vres = (vm.amd64 jc budget (vmRunTask jc root spec))

	{.exit_code = (vres 0) .output = {.none = {}}}
}

// ===== VM backend =====
//
// podman runs directly in the VM guest, not inside an nnc container: the
// guest's root is the podman rootfs and its init is the script below, which
// mounts the inputs and then runs the podman command as real root. It thus has
// cgroups, BPF, and rlimits the way a host does -- inside an nnc user namespace
// crun cannot raise its RLIMITs or load the cgroup-device BPF, so podman would
// need those worked around.

/// vmInitScript is the guest's /init: it loads the modules, mounts the
/// pseudo-filesystems, mounts the podman rootfs (tag "root") and the input
/// shares, switches to the rootfs, and runs /want-cmd.sh from it. Shares that
/// a run does not have (context, output) are mounted best-effort.
vmInitScript = (String `#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev
mkdir -p /dev/pts /sys/fs/cgroup
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t cgroup2 none /sys/fs/cgroup 2>/dev/null || true
for m in virtio virtio_ring virtio_pci virtio_console virtiofs fuse overlay; do
	modprobe $m 2>/dev/null || true
done
# Connect the guest's stdout/stderr to the executor's named vhost-user-console
# ports, so the command's two streams reach the job's stdout/stderr logs rather
# than the serial console. The fds survive the chroot below.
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
mkdir -p /newroot
if mount -t virtiofs root /newroot; then echo "prelude: root mounted"; else echo "prelude: root mount FAILED"; fi
mkdir -p /newroot/images/base /newroot/context /newroot/out /newroot/tmp /newroot/var/tmp /newroot/var/lib/containers
mount -t virtiofs fs0 /newroot/images/base 2>/dev/null || true
mount -t virtiofs fs1 /newroot/context 2>/dev/null || true
mount -t virtiofs fs2 /newroot/out 2>/dev/null || true
mount -t virtiofs fs3 /newroot/tmp 2>/dev/null || true
mount -t virtiofs fs4 /newroot/var/tmp 2>/dev/null || true
mount -t virtiofs fs5 /newroot/var/lib/containers 2>/dev/null || true
mkdir -p /newroot/proc /newroot/sys /newroot/dev
mount --move /proc /newroot/proc
mount --move /sys /newroot/sys
mount --move /dev /newroot/dev
mkdir -p /newroot/dev/shm /newroot/run /newroot/libpod_lock
mount -t tmpfs tmpfs /newroot/dev/shm 2>/dev/null || true
mount -t tmpfs tmpfs /newroot/run 2>/dev/null || true
mount -t tmpfs tmpfs /newroot/libpod_lock 2>/dev/null || true
# The podman rootfs's poweroff is a systemd symlink and systemd is not running
# here, so keep the initramfs's busybox in the new root to power the guest off.
# It is dynamically linked against musl, so carry its loader and libc symlink
# across the root move too.
cp -a /lib/ld-musl-x86_64.so.1 /lib/libc.musl-x86_64.so.1 /newroot/lib/ 2>/dev/null || true
cp /bin/busybox /newroot/busybox
cd /newroot
mount -o move . /
# A successful command powers the guest off, which the executor observes as a
# QMP SHUTDOWN event and the only success signal. The poweroff runs inside the
# chroot so it finds the busybox and musl loader copied into the podman rootfs.
# A failed command leaves PID 1 to exit, which the kernel panics on.
chroot . /bin/sh -c '/bin/sh /want-cmd.sh && /busybox poweroff -f'
`)

/// vmRoot assembles the guest's root filesystem: the podman rootfs `tool`
/// overlaid with /want-cmd.sh, a script that exports `env` and runs `cmd`.
vmRoot = \(jc: bld.JobCtx, tool: bld.FS, env: (#List String), cmd: String) bld.FS {
	lines  = (#flatten (#map env \(e: String) String {(#flatten (#list ["export '", e, "'\n"]))}))
	body   = (#flatten (#list [lines, cmd, "\n"]))
	script = (bld.fsAssemble jc [
		(bld.ent "want-cmd.sh" (bld.file jc body 0o100644)),
	])

	(bld.merge jc [tool, script])
}

/// vmBuildTask is the AMD64Task for buildImage: the guest root, the base image
/// (fs0), the build context (fs1), the output (fs2), and one drive each for
/// /tmp, /var/tmp, and podman's storage (fs3-5).
vmBuildTask = \(jc: bld.JobCtx, root: bld.FS, spec: BuildSpec) vm.AMD64Task {
	initrd = (vm.initrd jc (bld.fsAssemble jc [(bld.ent "init" (bld.file jc vmInitScript 0o100755))]))

	{.kernel = (vm.kernel jc) .kargs = [] .initrd = (vm.some initrd) .block = [] .fs = [
		(vm.snapshotShare spec.base.image),
		(vm.snapshotShare spec.context),
		(vm.outputShare (B64 8589934592)),
		(vm.driveShare (B64 2147483648)),
		(vm.driveShare (B64 2147483648)),
		(vm.driveShare (B64 8589934592)),
		(vm.rootShare root),
	] .network = []}
}

/// vmRunTask is the AMD64Task for run: the guest root, the base image (fs0),
/// and one drive each for /tmp, /var/tmp, and podman's storage. fs1/fs2 (the
/// build's context and output) are dummies so the tags stay in step.
vmRunTask = \(jc: bld.JobCtx, root: bld.FS, spec: RunSpec) vm.AMD64Task {
	initrd = (vm.initrd jc (bld.fsAssemble jc [(bld.ent "init" (bld.file jc vmInitScript 0o100755))]))

	{.kernel = (vm.kernel jc) .kargs = [] .initrd = (vm.some initrd) .block = [] .fs = [
		(vm.snapshotShare spec.image.image),
		(vm.driveShare (B64 2147483648)),
		(vm.driveShare (B64 2147483648)),
		(vm.driveShare (B64 2147483648)),
		(vm.driveShare (B64 2147483648)),
		(vm.driveShare (B64 8589934592)),
		(vm.rootShare root),
	] .network = []}
}
