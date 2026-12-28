//! blk is the guest block-device API exposed by the service layer.
//!
//! The current backing implementation is virtio_blk, which works over a
//! virtio-mmio device such as QEMU's virtio-blk-device. Callers use `Client`
//! without depending on the transport details: `readAt`, `writeAt`, `flush`,
//! `capacity`, and `sectorSize`.

pub const Client = @import("virtio_blk.zig").Client;
pub const Error = @import("virtio_blk.zig").Error;
pub const sector_bytes = @import("virtio_blk.zig").sector_bytes;
pub const Layout = @import("virtio_blk.zig").Layout;
