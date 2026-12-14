/// Mount is one thing the launcher makes appear at `dst` in the new
/// environment. Everything is carried in the data; the launcher assumes no
/// userspace address.
pub const Mount = struct {
    dst: u64,
    src: Source,

    pub const Source = union(enum) {
        /// Host-provided bytes: `len` hardware bytes at `phys` appear at dst.
        mem: struct { phys: u64, len: u64 },
        /// Kernel-provided zeroed pages.
        zero: u64,
        /// Kernel-provided pages filled with `byte`.
        fill: struct { byte: u8, len: u64 },
        /// The launcher builds an `InitConfig` at dst over the resources it
        /// owns: the free arena tail, compute slices, the console, and IRQs.
        handoff: void,
    };
};

/// Image is the whole description of the new environment.
pub const Image = struct {
    /// thread is its exact initial `mach.Thread`, as raw bytes.
    thread: []const u8,
    /// mounts are applied in order. A `mem` mount's `phys` names bytes in one
    /// of `loaders`.
    mounts: []const Mount,
    /// loaders are host blobs QEMU copies to fixed hardware addresses before
    /// the machine starts. A program is loaded at the top of RAM; a fixed
    /// region (a scenario, say) is loaded at its own address.
    loaders: []const Loader = &.{},

    pub const Loader = struct {
        bytes: []const u8,
        addr: u64,
    };
};
