/*
 * amd64.ld lays out the x86-64 boot image. The boot stub is low, where the
 * Multiboot loader puts it, and the kernel runs at KERNEL_VMA so its code
 * stays mapped while a guest CR3 is active. Sections after `.boot` have a
 * physical load address of VMA - KERNEL_VMA, which is what QEMU loads.
 */
OUTPUT_FORMAT(elf64-x86-64)
ENTRY(_start)

KERNEL_VMA = 0xffffffff80000000;

SECTIONS
{
    . = 0x100000;

    .note : {
        KEEP(*(.note.Xen))
    }

    .boot : {
        KEEP(*(.multiboot))
        *(.text.boot)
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
