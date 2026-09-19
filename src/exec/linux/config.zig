pub const MountConfig = struct {
    dst: []const u8,
    src: union(enum) {
        host_rw: []const u8,
        host_ro: []const u8,
        tmpfs: TmpFSConfig,
        empty_dir,
        procfs,
        sysfs,
        cgroup2fs,
        devpts,
        devtmpfs,
        symlink: []const u8,
        /// seeded mounts a fresh 100MB tmpfs at dst, then copies the contents
        /// of the directory at the referenced (inherited) ShimFD into that
        /// tmpfs. The referenced fd names an inherited fd presented to the
        /// shim by the spawning process.
        seeded: ShimFD,
        /// overlay mounts an overlayfs at dst whose lower (read-only) layer is
        /// the directory at the referenced (inherited) ShimFD. The shim owns a
        /// writable upper/work pair so the container never modifies the base
        /// directory, which stays read-only. The fd names an inherited fd
        /// presented to the shim by the spawning process.
        overlay: ShimFD,
    },
};

pub const TmpFSConfig = struct {
    max_size: i64,
};

pub const NetworkConfig = struct {};

/// ShimFD is a file descriptor number as seen in the shim's fd table. The shim
/// and the spawning host do not share an fd table, so an fd number presented
/// to the shim is reported as a ShimFD to avoid conflating the two tables.
///
pub const ShimFD = i32;

/// Main is how a container's main/init process is exec'd: either a memfd'd
/// payload (an fd number carrying the executable's bytes — the original
/// behavior), or an absolute path of an executable already within the
/// container root (so the payload's /proc/self/exe names a real, openable
/// file, which self-re-execing payloads like zig require).
pub const Main = union(enum) {
    memfd: ShimFD,
    path: []const u8,
};

/// ContainerConfig is what is passed to the shim, json-encoded, as an argument.
pub const ContainerConfig = struct {
    /// main is what should be used to exec the main/init process.
    /// In the memfd case it refers to a file descriptor passed to shim, not
    /// the contained program. In the path case it is resolved within the
    /// container root (after chroot).
    main: Main,
    /// args are the arguments passed to the program.
    /// they are exact, if you want the first arg to be path of the program, then you
    /// must provide thaat here.
    args: []const []const u8,
    env: []const []const u8,
    /// mounts are the mounts set up before the container's init process execs.
    mounts: []const MountConfig,
    network: []const NetworkConfig,
    /// wd is the container's working directory, applied by the shim after
    /// chroot and all mounts, before exec'ing the main process.
    wd: []const u8,
    /// fds are the file descriptors that are passed to the container.
    /// This is an authorative list,
    /// 0 in this slice will be the 0 fd (aka stdin)
    /// 1 in this slice will be the 1 fd (aka stdout)
    /// 2 in this slice will be the 2 fd (aka stderr)
    fds: []ShimFD,
};
