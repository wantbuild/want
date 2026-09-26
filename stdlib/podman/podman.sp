bld    = (#import "build")
linux  = (#import "linux")
docker = (#import "docker")

/// podman runs podman inside a want linux.cspawn container. Images are OCI
/// image layout directories (as produced by docker.pull), loaded into podman
/// storage before a build or run. Every entry point takes a build.JobCtx, so
/// the library is usable from a build target's `ctx.jobs` as well as from a
/// run script.
///
/// The container maps a single uid/gid, so podman storage is configured with
/// `vfs.ignore_chown_errors` to squash image ownership onto that user; images
/// requesting a non-root USER will fail to run.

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
    (docker.rootfs jc (docker.pull jc {
        .url  = "https://quay.io/v2/"
        .repo = "podman/stable"
        .algo = "sha256"
        .hash = (amd64Digest)
    }))
}

/// buildScript is the static build script; it reads $IMAGE, $BASE and
/// $DOCKERFILE from the environment.
buildScript = \() String {
    "P='podman --storage-driver=vfs --storage-opt vfs.ignore_chown_errors=true --events-backend=file --cgroup-manager=cgroupfs'; \
     if [ -d $IMAGE ]; then tar -C $IMAGE -cf /tmp/img.tar . && s=/tmp/img.tar; else s=$IMAGE; fi; \
     r=$($P load -i $s 2>&1 | sed -n 's/^Loaded image: //p' | tail -1); \
     $P tag $r localhost/$BASE:latest; \
     $P build --isolation=oci --network=host -t localhost/out:latest -f /context/$DOCKERFILE /context && $P save --format oci-dir -o /out localhost/out:latest; \
     echo PODMAN-BUILD-DONE"
}

/// runScript is the static run script; it reads $IMAGE, $BASE and $CMD from
/// the environment.
runScript = \() String {
    "P='podman --storage-driver=vfs --storage-opt vfs.ignore_chown_errors=true --events-backend=file --cgroup-manager=cgroupfs'; \
     if [ -d $IMAGE ]; then tar -C $IMAGE -cf /tmp/img.tar . && s=/tmp/img.tar; else s=$IMAGE; fi; \
     r=$($P load -i $s 2>&1 | sed -n 's/^Loaded image: //p' | tail -1); \
     $P tag $r localhost/$BASE:latest; \
     $P run --rm --network=none --cgroups=disabled --tmpfs /dev/pts localhost/$BASE:latest $CMD"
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
    tool = (toolchain jc)
    res  = (linux.run jc {
        .init    = (linux.initPath "/bin/sh")
        .args    = ["/bin/sh", "-c", (buildScript)]
        .env     = [
            "PATH=/usr/sbin:/usr/bin:/sbin:/bin",
            "HOME=/root",
            "IMAGE=/images/base",
            (#flatten (#list ["BASE=", spec.base.name])),
            (#flatten (#list ["DOCKERFILE=", spec.dockerfile])),
        ]
        .wd      = "/"
        .network = []
        .mounts  = [
            (linux.mount "/" (linux.overlay (linux.snapshot tool) (linux.tmpfs 10000000))),
            (linux.mount "/context" (linux.snapshot spec.context)),
            (linux.mount "/images/base" (linux.snapshot spec.base.image)),
            (linux.mount "/out" (linux.output)),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/sys" (linux.sysfs)),
            (linux.mount "/sys/fs/cgroup" (linux.cgroup2fs)),
            (linux.mount "/dev" (linux.devnodes)),
            (linux.mount "/dev/pts" (linux.devpts)),
            (linux.mount "/dev/shm" (linux.tmpfs 268435456)),
            (linux.mount "/run" (linux.emptyDir)),
            (linux.mount "/tmp" (linux.emptyDir)),
            (linux.mount "/var/lib/containers" (linux.tmpfs 3221225472)),
        ]
        .stdin   = (linux.stdinNull)
        .stderr  = (linux.outputLog)
        .stdout  = (linux.outputLog)
    })

    ((res 1) 1)
}

/// RunSpec is a container run: an image and the container command line. The
/// container's output goes to the job log.
.RunSpec = (#Struct {
    .image = NamedImage
    .cmd   = String
})

/// run loads spec.image, runs it with spec.cmd, and returns the result with
/// the container's exit code and the captured output root.
.run = \(jc: bld.JobCtx, spec: RunSpec) linux.CSpawnResult {
    tool = (toolchain jc)

    (linux.run jc {
        .init    = (linux.initPath "/bin/sh")
        .args    = ["/bin/sh", "-c", (runScript)]
        .env     = [
            "PATH=/usr/sbin:/usr/bin:/sbin:/bin",
            "HOME=/root",
            "IMAGE=/images/base",
            (#flatten (#list ["BASE=", spec.image.name])),
            (#flatten (#list ["CMD=", spec.cmd])),
        ]
        .wd      = "/"
        .network = []
        .mounts  = [
            (linux.mount "/" (linux.overlay (linux.snapshot tool) (linux.tmpfs 10000000))),
            (linux.mount "/images/base" (linux.snapshot spec.image.image)),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/sys" (linux.sysfs)),
            (linux.mount "/sys/fs/cgroup" (linux.cgroup2fs)),
            (linux.mount "/dev" (linux.devnodes)),
            (linux.mount "/dev/pts" (linux.devpts)),
            (linux.mount "/dev/shm" (linux.tmpfs 268435456)),
            (linux.mount "/run" (linux.emptyDir)),
            (linux.mount "/tmp" (linux.emptyDir)),
            (linux.mount "/var/lib/containers" (linux.tmpfs 3221225472)),
        ]
        .stdin   = (linux.stdinNull)
        .stderr  = (linux.outputLog)
        .stdout  = (linux.outputLog)
    })
}
