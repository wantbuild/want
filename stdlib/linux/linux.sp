(import "build")
(import "structs")

// runs a process from main, which must be an ELF executable.
// it creates a new mount namespace with fs at the root
// and sets the working directory to wd.
(def run \{ctx: build.Ctx, cspec: CSpec} B32 {
    (let out (build.spawn ctx "linux.spawn", cspec))
    (#unwrapAnyValue out)
})

/// mounts is the constructor for a mount list.
/// ms will be converted.
(def mounts (#macro (ms)
    (#literal (List MountSrc) ms)
))

/// CSpec is a container spec
(def CSpec (#Struct {
    binary: Bytes,
    args : (List String),
    env: (List String),
    mounts: (List MountSrc),
}))

(def Mount (#Struct {
    dst: String,
    src: MountSrc,
}))

(def MountSrc (#TaggedUnion {
    hostRO: String,
    hostRW: String,
}))

(def FilePort (Port Bytes Bytes Bytes Bytes))

(def stdin \{ctx: Ctx} FilePort)
