//! Uart is the SiFive UART the riscv64 QEMU `virt` machine maps at 0x10000000.
//! It is the machine's first console: the boot path logs through it before any
//! driver or userspace exists.
//!
//! Only the transmit path is modeled for now. The registers are memory-mapped,
//! so every access goes through a `*volatile Uart`: the compiler must not hoist
//! the FIFO-ready poll or elide a write.
//! UART is the register block of a SiFive UART. A caller views one at the
//! device's address with `initAt`.

const std = @import("std");
const UART = @This();

/// txdata takes the byte to transmit in bits 0-7; bit 31 is set while the
/// transmit FIFO cannot accept another byte.
txdata: u32,
/// rxdata holds the received byte in bits 0-7; bit 31 is set while the
/// receive FIFO is empty.
rxdata: u32,
/// txctrl controls the transmit FIFO.
txctrl: u32,
/// rxctrl controls the receive FIFO.
rxctrl: u32,
/// ie enables interrupts.
ie: u32,
/// ip reports pending interrupts.
ip: u32,
/// div is the baud-rate divisor.
div: u32,

/// tx_full is `txdata`'s FIFO-full status bit.
pub const tx_full: u32 = 1 << 31;
/// rx_empty is `rxdata`'s FIFO-empty status bit.
pub const rx_empty: u32 = 1 << 31;

/// initAt views the UART's registers at `x`. The address must be mapped and
/// four-byte aligned, which a device mapping is.
pub fn initAt(x: *anyopaque) *volatile UART {
    return @ptrCast(@alignCast(x));
}

/// putc waits for the transmit FIFO to have room and writes one byte.
pub fn putc(self: *volatile UART, c: u8) void {
    while (self.txdata & tx_full != 0) {}
    self.txdata = c;
}

/// write sends every byte of `bytes`, in order.
pub fn write(self: *volatile UART, bytes: []const u8) void {
    for (bytes) |c| self.putc(c);
}
