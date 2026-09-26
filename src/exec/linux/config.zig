pub const MountConfig = struct {
    dst: []const u8,
    src: union(enum) {
        host_rw: []const u8,
        host_ro: []const u8,
        tmpfs: TmpFSConfig,
        empty_dir,
        devnull,
        procfs,
        sysfs,
        cgroup2fs,
        devpts,
        devtmpfs,
        /// devnodes bind-mounts the standard host device nodes (null, zero,
        /// full, random, urandom) into dst (expected /dev), substitutes
        /// /dev/null at /dev/tty (the OCI default device set requires the path,
        /// but binding the host's controlling terminal would leak want's
        /// terminal), and mounts mqueue at dst/mqueue. A user namespace cannot
        /// mknod device nodes or mount devtmpfs. See DESIGN.md.
        devnodes,
        symlink: []const u8,
        /// seeded mounts a fresh 10MB tmpfs at dst, then copies the contents
        /// of the directory at the referenced (inherited) ShimFD into that
        /// tmpfs. The referenced fd names an inherited fd presented to the
        /// shim by the spawning process.
        seeded: ShimFD,
        /// overlay mounts an overlayfs at dst. `lower` (an inherited ShimFD)
        /// is the read-only base directory and `upper` names the writable
        /// layer. The lower base stays read-only; the shim owns the upper/work
        /// pair, either on a bounded tmpfs or on the caller's host directory
        /// (e.g. a drive).
        overlay: OverlayConfig,
    },
};

/// OverlayConfig is the payload of an overlay mount: the read-only lower
/// directory, named by an inherited ShimFD, plus the writable upper.
pub const OverlayConfig = struct {
    lower: ShimFD,
    upper: OverlayUpper,
};

/// OverlayUpper is where an overlay's additions go.
pub const OverlayUpper = union(enum) {
    /// tmpfs is a fresh tmpfs of this many bytes, mounted at the overlay's
    /// destination (the root tmpfs when the destination is "/"). TMPFS IS RAM,
    /// so this is for genuinely small scratch; use dir for real scratch.
    tmpfs: u32,
    /// dir is a host directory, named by an inherited ShimFD, that holds the
    /// overlay's upper/work pair (e.g. a drive).
    dir: ShimFD,
};

pub const TmpFSConfig = struct {
    max_size: i64,
};

/// NetworkConfig describes one network interface to set up inside the
/// container's (freshly unshared) network namespace before the payload runs.
pub const NetworkConfig = union(enum) {
    /// loopback brings the container's `lo` interface up.
    loopback,
    /// tun creates a point-to-point TUN interface in the container netns and
    /// hands its file descriptor back to the spawning (host) process over the
    /// inherited socketpair fd. The host then speaks raw IPv4 to the container
    /// through that fd: it is the userspace peer at `peer`, and is responsible
    /// for proxying any traffic the container sends.
    tun: TUNConfig,
};

/// TUNConfig is the name/addressing of a point-to-point TUN interface.
pub const TUNConfig = struct {
    /// name is the interface name inside the container netns. It must be
    /// non-empty and shorter than IFNAMESIZE (16).
    name: []const u8,
    /// fd is an inherited (shim-view) socketpair fd. The shim sends the TUN
    /// device fd over it with SCM_RIGHTS, then closes its own copy.
    fd: ShimFD,
    /// ip is the container-side interface address (e.g. 10.0.2.15).
    ip: [4]u8,
    /// peer is the address the container routes through; the host userspace
    /// stack answers as this peer (e.g. 10.0.2.2).
    peer: [4]u8,
    /// netmask is the interface netmask (e.g. 255.255.255.0).
    netmask: [4]u8,
    /// mtu is the interface MTU.
    mtu: u32,
};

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
    /// gate_fd is an inherited pipe read end the shim blocks on before it forks
    /// the container init. The spawner releases it (by closing the write end)
    /// only once the container's memory cgroup has been set up, so the init
    /// inherits the cgroup instead of racing into an uncapped one. -1 means no
    /// gate (the lower-level spawn API).
    gate_fd: ShimFD = -1,
};
