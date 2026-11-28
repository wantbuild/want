//! dnu is the guest-side layer above the machine: the device view, the service
//! layer, the hypervisor scaffolding, and the user-space package, re-exported
//! together so they can be named (and built) as one. Each is still its own
//! module.
//!
//! The re-exports are lazy: a build analyzes a member only when something names
//! it, so the still-unfinished hypervisor stays out of a build that does not ask
//! for it.
pub const dev = @import("dev");
pub const kernel = @import("kernel");
pub const svc = @import("svc");
pub const user = @import("user");
pub const mach = @import("mach");
