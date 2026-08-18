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
    },
};

pub const TmpFSConfig = struct {
    max_size: i64,
};

pub const NetworkConfig = struct {};

// Fd is a filedescriptor
pub const Fd = u32;

// FdConfig describes where a file descriptor passed to the shim, should come from.
pub const FdConfig = union(enum) {
    /// fd is a file descriptor presented to the shim, which must be passed on to the contained process
    fd: Fd,
};

/// ContainerConfig is what is passed to the shim, json-encoded, as an argument.
pub const ContainerConfig = struct {
    /// main is a file descriptor that should be used to exec the main/init process
    /// it refers to a file descriptor passed to shim, not the main program.
    main: Fd,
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
