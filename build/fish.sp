(import "build")
(import "linux")
(import "docker")

(def imageURL "" "")

/// main spawns a linux container running the fish shell
(main \{ctx: build.Ctx} AnyValue {
    (let image (docker.pull ctx imageURL))
    (let rootfs (docker.rootfs image))
    (let ret (linux.run ctx {
        binary: (docker.fileAtPath image "/usr/bin/fish"),
        args: ["fish"],
        env: [
            "PATH=/usr/bin:/usr/local/sbin",
            "SHELL=/usr/bin/fish",
            "HOME=/root",
            "USER=root",
            "XDG_RUNTIME_DIR=/run/user/0",
            "WAYLAND_DISPLAY=wayland-1",
            "XDG_SESSION_TYPE=wayland",
            "TERM=xterm-256color",
        ],
        mounts: (linux.mounts {
            ""             : { fs     : rootfs },
            // ".config/fish" : { hostRO : (build.homePath ctx ".config/fish") },
        }),
        fds: [
          {port: (build.stdin ctx)},
          {port: (build.stdout ctx)},
          {port: (build.stderr ctx)},
        ],
    }))
    (#anyValue ret)
})
