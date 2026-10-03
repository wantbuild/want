build  = (#import "want:build")
linux  = (#import "want:linux")
debian = (#import "want:linux/dist/debian")
sys    = (#import "want:sys")

/// main is the network demo: like bash.sp it pulls the pinned Debian
/// image, unpacks its rootfs, and runs bash in a fresh container with stdio
/// wired to the host. This time the command opens TCP and UDP connections to a
/// real address. Run it with `want run --net eth0:stdout build/net-demo.sp`:
/// the stdout backend is picked up from the context as `net/eth0`, attached as
/// an interface named eth0 that logs each packet and forwards nothing, so the
/// log shows repeated SYN retransmits toward the first (TCP) destination
/// instead of a completed connection. The container's exit code is returned.

\(ctx: sys.Ctx) AnyValue {
    jc     = (build.jobctx ctx)
    rootfs = (debian.rootfs jc)
    res    = (linux.run jc {
        .init    = (linux.initMemfd (build.fileAt jc rootfs "/usr/bin/bash"))
        .args    = [
            "/usr/bin/bash",
            "-c",
            "timeout 5 bash -c 'exec 3<>/dev/tcp/1.1.1.1/80' 2>/dev/null || true; { exec 3<>/dev/udp/1.1.1.1/53 && printf demo >&3; } 2>/dev/null || true; echo 'network traffic generated'",
        ]
        .env     = [
            "PATH=/usr/bin:/usr/local/sbin",
            "SHELL=/usr/bin/bash",
            "HOME=/root",
            "USER=root",
            "XDG_RUNTIME_DIR=/run/user/0",
            "TERM=xterm-256color",
        ]
        .wd      = "/"
        .network = [
            (linux.net "eth0" (sys.net ctx "net/eth0")),
        ]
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
