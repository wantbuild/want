(import "build")
(import "bits")
(import "fs")

/// Bytes is a byte string (a list of bytes).
(def Bytes (List Byte))

/// CSpec is everything needed to spawn one process inside a new container:
/// the executable to run, its argv and env, its mounts and its fds.
(def CSpec (List {
    binary : Bytes,
    args   : (List String),
    env    : (List String),
    mounts : (List Mount),
    fds    : (List FilePort),
}))

/// Mount pins a container path to a source.
(def Mount (Product {
    dst : String,
    src : MountSrc,
}))

/// MountSrc is the tagged union of mount sources: a fresh procfs/sysfs/
/// cgroup2fs/emptyDir, or an existing FS.
(def MountSrc (Sum {
    procfs   : Unit,
    sysfs    : Unit,
    cgroup2fs : Unit,
    emptyDir : Unit,
    fs       : FS,
}))

/// FilePort is the port of one of a process's fds.
(def FilePort (Product {
    port : AnyValue,
}))

/// procfs mounts a fresh procfs.
(def procfs \{} MountSrc {
    {procfs : Unit}
})

/// sysfs mounts a fresh sysfs.
(def sysfs \{} MountSrc {
    {sysfs : Unit}
})

/// cgroup2fs mounts a trimmed cgroup2 filesystem.
(def cgroup2fs \{} MountSrc {
    {cgroup2fs : Unit}
})

/// emptyDir mounts a fresh empty directory.
(def emptyDir \{} MountSrc {
    {emptyDir : Unit}
})

/// fs mounts an existing FS rooted at the mount point.
(def fs \{root : FS} MountSrc {
    {fs : root}
})

/// run spawns the container described by cspec through the linux executor,
/// returning the process's exit code.
(def run \{ctx : build.Ctx, cspec : CSpec} B32 {
    (build.spawn ctx "linux.spawn" cspec)
})

/// fileAtPath pulls a single file out of a container FS/rootfs.
(def fileAtPath \{root : FS, path : String} FS {
    (fs.pick root path)
})