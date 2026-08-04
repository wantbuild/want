pub const MountConfig = struct {
    dst: []const u8,
    src: union(enum) {
        host_rw: []const u8,
        host_ro: []const u8,
    },
};

pub const NetworkConfig = struct {};

pub const ContainerConfig = struct {
    args: [][]const u8,
    env: [][]const u8,
    mounts: []const MountConfig,
    network: []const NetworkConfig,
};
