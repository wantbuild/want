(import "build")
(import "linux")
(import "docker")

(def imageURL (docker.imageURL
    "docker.io/debian"
    "bookworm-slim"
    "eb37f58646a901dc7727cf448cae36daaefaba79de33b5058dab79aa4c04aefb"
))

/// main spawns a linux container running the bash shell
(main \{ctx: build.Ctx} AnyValue {
    (let image (docker.pull ctx imageURL))
    (let rootfs (docker.rootfs ctx image))
    (let ret (linux.run ctx {
        binary: (docker.fileAtPath image "/usr/bin/fish"),
        args: ["/usr/bin/bash"],
        env: [
            "PATH=/usr/bin:/usr/local/sbin",
            "SHELL=/usr/bin/bash",
            "HOME=/root",
            "USER=root",
            "XDG_RUNTIME_DIR=/run/user/0",
            "WAYLAND_DISPLAY=wayland-1",
            "XDG_SESSION_TYPE=wayland",
            "TERM=xterm-256color",
        ],
        mounts: {
            ""      : {fs: rootfs},
            "/proc" : {procfs: {}},
            "/sys"  : {sysfs: {}},
            "/sys/fs/cgroup" : {cgroup2fs : {}},

            "/root" : {emptyDir: {}},
            "/tmp"  : {emptyDir: {}},
        },
        fds: [
          {port: (build.stdin ctx)  },
          {port: (build.stdout ctx) },
          {port: (build.stderr ctx) },
        ],
    }))
    (#anyValue ret)
})
