//! plan is the scenario descriptor the host writes ahead of a scenario ELF in
//! the boot's scenario region. The boot maps that region into the first
//! environment; `testinit` reads the descriptor and runs the program in
//! `num_envs` environments.
//!
//! The descriptor lives in the first page of the region and the ELF follows at
//! `blob_off`, so the ELF's file offsets stay page-aligned relative to the
//! mapping the loader mints from.

/// magic identifies the descriptor, so a misloaded or stale blob is caught
/// before anything runs.
pub const magic: u32 = 0x314e4c50; // "PLN1"

/// blob_off is where the scenario ELF starts within the scenario region: after
/// the descriptor's page.
pub const blob_off: u64 = 4096;

/// Plan is the fixed-layout descriptor. It is plain data with no pointers, so
/// the host writes it and `testinit` reads it with no marshalling.
pub const Plan = extern struct {
    magic: u32 = magic,
    /// num_envs is how many environments to create, one per role.
    num_envs: u32 = 1,
    /// flags controls optional mappings; see `flag_shared`.
    flags: u32 = 0,
    reserved: u32 = 0,
    /// roles[i] is the value placed in a0 of environment `i`.
    roles: [16]u64 = @splat(0),
    /// shared_addr is where `flag_shared` maps the one shared page.
    shared_addr: u64 = 0x1_0000_0000,
    /// stack_top is the initial stack pointer; each environment's stack ends
    /// here, wherever its physical pages happen to be.
    stack_top: u64 = 0x2_0000_0000,
    /// stack_pages is the size of each environment's stack, in pages.
    stack_pages: u64 = 64,
    /// time_pipe is where `flag_time` maps the clock pipe. A scenario that also
    /// maps the DynMem pipe uses an address above it, because the clock pipe is
    /// several pages.
    time_pipe: u64 = 0x1_0000_1000,
    /// wait_mask selects which environments the first process waits on: bit `i`
    /// means environment `i` is expected to halt. The rest may stay parked, and
    /// the run ends when a full pass makes no progress.
    wait_mask: u32 = 0xffff_ffff,
    /// console_pipe is where `flag_console` maps the console pipe, a one-way
    /// byte stream the first process drains to the UART.
    console_pipe: u64 = 0x1_0001_0000,
    /// random_pipe is where `flag_random` maps the entropy pipe, a two-lane
    /// service the first process seeds from the boot handoff and serves. It
    /// sits above the capability service's pipe (`0x1_0000_8000`) and below the
    /// clock pipe's usual address (`0x1_0002_0000`).
    random_pipe: u64 = 0x1_0001_8000,
    /// num_actions is how many entries of `actions` are live.
    num_actions: u32 = 0,
    /// actions are the host's scripted writes, run once before the first
    /// process waits, so a scenario that needs the host to release a futex word
    /// can drive it from userspace.
    actions: [8]Action = @splat(.{}),
    /// shared_pages is how many pages `flag_shared` maps into every environment.
    /// It must be a power of two, because the capability that carries it names
    /// a power-of-two run. One page is enough to synchronize on; a scenario
    /// that puts a device ring in the shared region asks for more.
    shared_pages: u32 = 1,

    /// flag_shared maps one page into every environment at `shared_addr`, so
    /// the environments observe one another's writes.
    pub const flag_shared: u32 = 1;

    /// flag_mem maps a DynMem pipe into every environment and has the first
    /// process host the DynMem service for it.
    pub const flag_mem: u32 = 2;

    /// flag_time maps a clock pipe into every environment and has the first
    /// process host the clock service for it.
    pub const flag_time: u32 = 4;

    /// flag_console maps a console pipe into every environment and has the
    /// first process drain it to the UART.
    pub const flag_console: u32 = 8;

    /// flag_ecall has the first process host a forwarded-ecall queue for every
    /// environment it creates: the children make ordinary ecalls, which the
    /// kernel forwards to the first process instead of running the faayn ABI.
    pub const flag_ecall: u32 = 16;

    /// flag_random maps an entropy pipe into every environment and has the
    /// first process seed and host the entropy service for it.
    pub const flag_random: u32 = 32;
};

/// Action is one scripted host write. `kind` selects the operation; `offset` is
/// relative to the shared page, so the first process can translate it to the
/// scratch address it already holds.
pub const Action = extern struct {
    kind: u32 = 0,
    reserved: u32 = 0,
    offset: u64 = 0,
    value: u64 = 0,
};

/// action_write stores `value` as a u32 at the offset and notifies it, waking
/// any environment parked on that word.
pub const action_write: u32 = 1;

/// boot_magic identifies the boot descriptor, so a misloaded or stale boot
/// blob is caught before the first process runs.
pub const boot_magic: u32 = 0x31425044; // "DPB1"

/// BootPlan is the descriptor the boot reads to find the first process and how
/// much memory to give it. The host writes it at the fixed `boot.plan_addr`
/// with QEMU's `-device loader`; the boot reads it there, so no size or address
/// is compiled into the image and a boot can run a program of any size.
pub const BootPlan = extern struct {
    magic: u32 = boot_magic,
    reserved: u32 = 0,
    /// program_at and program_len locate the first process's ELF in RAM.
    program_at: u64 = 0,
    program_len: u64 = 0,
    /// scratch_bytes is how much of the arena the first process may carve
    /// child stacks, service buffers, and heaps from.
    scratch_bytes: u64 = 0,
    /// cores is how many harts the boot should bring up. Zero means one.
    cores: u32 = 1,
};
