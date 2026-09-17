const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");

/// InteractFn is the host callback invoked by the `interact` instruction. It
/// is dispatched by port: `port` is the token carried by the mycelium Port
/// value, `value` is the marshalled request (posted into `store`), and
/// `store` is the VM's writable store, also used to post the response. It
/// returns the response as an AnyValue.
pub const InteractFn = *const fn (
    ctx: *anyopaque,
    port: myc.Port(void, void),
    value: myc.AnyValue,
    store: stores.RW,
) anyerror!myc.AnyValue;

/// IOHandler is the optional host-callback registry the VM consults for the
/// `interact` instruction. It is null in pure/test contexts.
pub const IOHandler = struct {
    ctx: *anyopaque,
    interact: InteractFn,
};
