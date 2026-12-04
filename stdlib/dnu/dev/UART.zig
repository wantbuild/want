//! Uart is the machine's first console: the boot path logs through it before
//! any driver or userspace exists, and the console server drives it directly.
//!
//! Three implementations exist. On the riscv64 QEMU `virt` machine the UART is
//! the SiFive block at 0x10000000 and every register is memory-mapped. On an
//! amd64 `pc` machine it is the 16550 at I/O port 0x3f8, so the guest uses
//! `in`/`out` and needs the TSS I/O map to allow the port (the boot leaves the
//! map absent, which permits all ports). On an arm64 `virt` machine it is the
//! PL011 at 0x09000000, a different memory-mapped shape.
//!
//! The host build (not a guest) keeps the SiFive memory-mapped shape so the
//! device layout tests stay meaningful.

const std = @import("std");
const builtin = @import("builtin");

/// use_port is true for an amd64 bare-metal guest, where the console is the
/// 16550 on I/O ports rather than a memory-mapped register block.
const use_port = builtin.cpu.arch == .x86_64 and builtin.os.tag == .freestanding;

/// Mmio is the SiFive register block.
const Mmio = extern struct {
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

    /// initAt views the UART's registers at `x`. The address must be mapped
    /// and four-byte aligned, which a device mapping is.
    pub fn initAt(x: *anyopaque) *volatile Mmio {
        return @ptrCast(@alignCast(x));
    }

    /// putc waits for the transmit FIFO to have room and writes one byte.
    pub fn putc(self: *volatile Mmio, c: u8) void {
        while (self.txdata & tx_full != 0) {}
        self.txdata = c;
    }

    /// write sends every byte of `bytes`, in order.
    pub fn write(self: *volatile Mmio, bytes: []const u8) void {
        for (bytes) |c| self.putc(c);
    }
};

/// Port is the 16550 on I/O ports. Only one instance is ever needed, so
/// `initAt` records the base port in a single static and returns it.
const Port = struct {
    /// port is the base I/O port: THR/RBR at +0, LSR at +5.
    port: u16,
    /// lsr_thr_empty is the 16550's "transmit holding register empty" bit.
    const lsr_thr_empty: u8 = 0x20;

    /// instance is the one console. The 16550 base port is fixed for the
    /// `pc` machine, so `initAt` ignores the address it is given.
    var instance: Port = .{ .port = 0x3f8 };

    /// initAt returns the one UART. A bare-metal console has exactly one, and
    /// its port is fixed.
    pub fn initAt(x: *anyopaque) *volatile Port {
        _ = x;
        return @ptrCast(&instance);
    }

    fn outb(port: u16, value: u8) void {
        asm volatile ("outb %[v], %[p]"
            :
            : [v] "{al}" (value), [p] "{dx}" (port),
            : .{ .memory = true });
    }

    fn inb(port: u16) u8 {
        return asm volatile ("inb %[p], %[v]"
            : [v] "={al}" (-> u8),
            : [p] "{dx}" (port),
            : .{ .memory = true });
    }

    /// putc writes one byte to the transmit holding register. QEMU's 16550
    /// accepts writes without waiting for the FIFO, so no status poll is
    /// needed (and `in` from ring 3 is avoided).
    pub fn putc(self: *volatile Port, c: u8) void {
        outb(self.port, c);
    }

    /// write sends every byte of `bytes`, in order.
    pub fn write(self: *volatile Port, bytes: []const u8) void {
        for (bytes) |c| self.putc(c);
    }
};

/// Pl011 is the Arm PrimeCell UART (PL011) the arm64 `virt` machine maps at
/// 0x09000000. Only the data and flag registers are needed for a polled
/// console.
const Pl011 = extern struct {
    /// dr is the data register: a write transmits, a read receives.
    dr: u32,
    /// rsr_ecr is the receive status / error clear register.
    rsr_ecr: u32,
    _reserved0: [4]u32,
    /// fr is the flag register. `txff` is set while the transmit FIFO is full.
    fr: u32,
    _reserved1: [1]u32,
    _reserved2: [13]u32,

    /// txff is the transmit-FIFO-full flag in `fr`.
    const txff: u32 = 1 << 5;

    /// initAt views the UART's registers at `x`.
    pub fn initAt(x: *anyopaque) *volatile Pl011 {
        return @ptrCast(@alignCast(x));
    }

    /// putc waits for the transmit FIFO to have room and writes one byte.
    pub fn putc(self: *volatile Pl011, c: u8) void {
        while (self.fr & txff != 0) {}
        self.dr = c;
    }

    /// write sends every byte of `bytes`, in order.
    pub fn write(self: *volatile Pl011, bytes: []const u8) void {
        for (bytes) |c| self.putc(c);
    }
};

/// UART is the machine's console shape.
pub const UART = if (use_port) Port else if (builtin.cpu.arch == .aarch64) Pl011 else Mmio;
