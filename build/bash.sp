(#import "build")
(#import "linux")
(#import "docker")

/// main pulls a pinned Debian image, unpacks its rootfs, and runs the bash
/// shell inside a fresh container with its stdio wired to the host: stdin
/// attached to the context's stdin, stdout/stderr to the context's
/// stdout/stderr. The container's exit code is returned.
(#main \{ctx : build.Ctx} AnyValue {
    (#let img (docker.pull ctx {
        url  : "https://registry-1.docker.io/v2/",
        repo : "library/debian",
        algo : "sha256",
        hash : @5ae3c39ebd15e229dcedd5cee596b2497182493d41ff162e824ba13fc1b2b867,
    }))
    (#let rootfs (docker.rootfs ctx img))
    (#let res (linux.run ctx {
        init   : (linux.initMemfd (build.fileAt ctx rootfs "/usr/bin/bash")),
        args   : ["/usr/bin/bash", "-c", "echo hello from the debian container"],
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
    }))
    (#field res 0)
})
