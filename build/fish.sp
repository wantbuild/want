(import "build")
(import "linux")
(import "docker")

(def imageURL "" "")

// main spawns a linux container running the fish shell
(main \{ctx: build.Ctx} AnyValue {
    (let image (docker.pull ctx imageURL))
    (let rootfs (docker.rootfs image))
    (let ret (linux.run ctx {
        binary: (docker.fileAtPath image "/usr/bin/fish"),
        args: ["fish"],
        mounts: (linux.mounts {
            ""                  : { fs     : rootfs },
            ".config/alacritty" : { hostRO : (build.homePath ctx ".config/alacritty") },
        }),
        fds: [
          {port: (build.stdin ctx)},
          {port: (build.stdout ctx)},
          {port: (build.stderr.ctx)},
        ],
    }))
    (#anyValue ret)
})
