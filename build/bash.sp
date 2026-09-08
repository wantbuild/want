(import "build")
(import "linux")
(import "docker")

/// runBash pulls a pinned Debian image, unpacks its rootfs, and runs the bash
/// shell inside a fresh container with its stdio wired to the host: stdin
/// attached to the context's stdin, stdout/stderr to the context's
/// stdout/stderr. The container's exit code is returned.
(def runBash \{ctx : build.Ctx} AnyValue {
    (let img (docker.pull ctx
        "https://registry-1.docker.io/v2/"
        "library/debian"
        "sha256"
        @eb37f58646a901dc7727cf448cae36daaefaba79de33b5058dab79aa4c04aefb)
    )
    (let rootfs (docker.rootfs ctx img))
    (let res (linux.run ctx (#typed linux.CSpec {
                init   : (build.fileAt ctx rootfs "/usr/bin/bash"),
                args   : ["/usr/bin/bash"],
                env    : [
                    "PATH=/usr/bin:/usr/local/sbin",
                    "SHELL=/usr/bin/bash",
                    "HOME=/root",
                    "USER=root",
                    "XDG_RUNTIME_DIR=/run/user/0",
                    "WAYLAND_DISPLAY=wayland-1",
                    "XDG_SESSION_TYPE=wayland",
                    "TERM=xterm-256color",
                ],
                wd     : "/",
                mounts : [
                    (linux.mount "/" (linux.snapshot rootfs)),
                    (linux.mount "/proc" (linux.procfs)),
                    (linux.mount "/sys" (linux.sysfs)),
                    (linux.mount "/sys/fs/cgroup" (linux.cgroup2fs)),
                    (linux.mount "/dev/pts" (linux.devpts)),
                    (linux.mount "/tmp" (linux.emptyDir)),
                ],
                stdin  : (linux.stdin ctx),
                stderr : (linux.stderr ctx),
                stdout : (linux.stdout ctx),
    })))
    (field res 0)
})

(main runBash)
