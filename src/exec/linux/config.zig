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
    },
};

pub const TmpFSConfig = struct {
    max_size: i64,
};

pub const NetworkConfig = struct {};

/// ShimFD is a file descriptor number as seen in the shim's fd table. The shim
/// and the spawning host do not share an fd table, so an fd number presented
/// to the shim is reported as a ShimFD to avoid conflating the two tables.
pub const ShimFD = u32;

// FdConfig describes the source of a file descriptor presented to the shim.
pub const FdConfig = union(enum) {
    /// inherit is a file descriptor presented to the shim, which is kept open
    /// for the duration of the container set up. Note that this descriptor is
    /// opened by the spawning host, so its number is a ShimFD as far as the
    /// shim is concerned.
    inherit: ShimFD,
};

/// ContainerConfig is what is passed to the shim, json-encoded, as an argument.
pub const ContainerConfig = struct {
    /// main is a file descriptor that should be used to exec the main/init process
    /// it refers to a file descriptor passed to shim, not the contained program.
    main: ShimFD,
    /// args are the arguments passed to the program.
    /// they are exact, if you want the first arg to be path of the program, then you
    /// must provide thaat here.
    args: []const []const u8,
    env: []const []const u8,
    mounts: []const MountConfig,
    network: []const NetworkConfig,
    /// fds are the file descriptors that are passed to the container.
    fds: []FdConfig,
};
