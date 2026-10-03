build  = (#import "want:build")
linux  = (#import "want:linux")
debian = (#import "want:linux/dist/debian")
sys    = (#import "want:sys")

/// main pulls the pinned Debian image, unpacks its rootfs, and runs bash
/// inside a fresh container with its stdio wired to the host: stdin attached
/// to the context's stdin, stdout/stderr to the context's stdout/stderr. The
/// container's exit code is returned.

\(ctx: sys.Ctx) AnyValue {
    jc     = (build.jobctx ctx)
    rootfs = (debian.rootfs jc)
    res    = (linux.run jc {
        .init    = (linux.initMemfd (build.fileAt jc rootfs "/usr/bin/bash"))
        .args    = ["/usr/bin/bash", "-c", "echo hello from the debian container"]
        .env     = [
            "PATH=/usr/bin:/usr/local/sbin",
            "SHELL=/usr/bin/bash",
            "HOME=/root",
            "USER=root",
            "XDG_RUNTIME_DIR=/run/user/0",
            "WAYLAND_DISPLAY=wayland-1",
            "XDG_SESSION_TYPE=wayland",
            "TERM=xterm-256color",
        ]
        .wd      = "/"
        .network = []
        .mounts  = [
            (linux.mount "/" (linux.overlay (linux.snapshot rootfs) (linux.tmpfs 10000000))),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/sys" (linux.sysfs)),
            (linux.mount "/sys/fs/cgroup" (linux.cgroup2fs)),
            (linux.mount "/dev/pts" (linux.devpts)),
            (linux.mount "/tmp" (linux.emptyDir)),
        ]
        .stdin   = (linux.stdin ctx)
        .stderr  = (linux.stderr ctx)
        .stdout  = (linux.stdout ctx)
    })

    (#anyValue (res 0))
}
