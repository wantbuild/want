/*
 * arm64.ld lays out the AArch64 boot image. The entry trampoline is low, at the
 * start of QEMU's `virt` RAM, because it runs before translation is on. The
 * kernel runs at KERNEL_VMA through TTBR1 so it stays mapped across every guest
 * address-space switch. Sections after `.boot` have a physical load address of
 * VMA - KERNEL_VMA, which is what QEMU loads.
 */
OUTPUT_FORMAT(elf64-littleaarch64)
ENTRY(_start)

KERNEL_VMA = 0xffff000000000000;

SECTIONS
{
    . = 0x40000000;

    .boot : {
        KEEP(*(.text.boot))
        *(.boot.data)
    }

    . = ALIGN(4096);
    . += KERNEL_VMA;

    .text : AT(ADDR(.text) - KERNEL_VMA) {
        *(.text .text.*)
    }

    .rodata : AT(ADDR(.rodata) - KERNEL_VMA) {
        *(.rodata .rodata.*)
    }

    .data : AT(ADDR(.data) - KERNEL_VMA) {
        *(.data .data.*)
    }

    .bss : AT(ADDR(.bss) - KERNEL_VMA) {
        *(.bss .bss.*)
        *(COMMON)
    }

    _kernel_end = .;
}
