/* boot_riscv64.ld links the bare-metal boot image where QEMU's riscv64 `virt` machine
 * wants it: the start of RAM, 0x80000000, which is also where the reset vector
 * jumps when QEMU is given `-bios none -kernel`. The default freestanding
 * script starts at 0x1000000, which is not RAM on this machine, so the image
 * would never run.
 *
 * The last bytes of the image reserve a stack. `_start` loads `__stack_top`
 * into sp before any compiled code runs. QEMU zeroes RAM, so the stack needs no
 * initialization. */
OUTPUT_ARCH(riscv)
ENTRY(_start)

SECTIONS
{
    . = 0x80000000;

    .text : {
        /* `_start` is first: QEMU's `-bios none -kernel` jumps to the start of
         * RAM (0x80000000), not the ELF entry, so the trampoline that installs
         * the stack has to live there. */
        *(.text.boot)
        *(.text .text.*)
    }

    .rodata : {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    }

    .data : {
        *(.data .data.*)
        *(.sdata .sdata.*)
    }

    .bss : {
        __bss_start = .;
        *(.bss .bss.*)
        *(.sbss .sbss.*)
        *(COMMON)
        __bss_end = .;
    }

    /* The boot stack: 256 KiB at the top of the image. `__stack_top` is the
     * high end, which is where a downward-growing riscv stack starts. */
    . = ALIGN(16);
    . = . + 0x40000;
    __stack_top = .;

    /DISCARD/ : {
        *(.eh_frame)
        *(.comment)
        *(.note*)
    }
}
