/*
 * amd64_entry.S is the x86-64 boot trampoline for the dnu kernel. It is the
 * only part of the amd64 machine that cannot be Zig: the entry is 32-bit
 * protected mode, and Zig emits instructions for the target's bitness.
 *
 * QEMU loads the ELF with `-kernel` because it carries a Multiboot 1 header.
 * Multiboot enters `_start` in 32-bit protected mode with eax = 0x2BADB002 and
 * ebx pointing at the Multiboot information. `_start` builds a small set of
 * page tables, turns on PAE and long mode, and jumps to `long_entry`.
 *
 * `long_entry` loads a high stack and calls the Zig `bootMain`. Everything from
 * there on -- the GDT, IDT, TSS, trap vector, and `syscall` entry -- is the
 * machine runtime in `mach/amd64.zig`, exactly as riscv64.zig holds it.
 *
 * The boot page tables identity-map the low 1 GiB and map the same 1 GiB at
 * `KERNEL_VMA`. Every guest page table copies the high PML4 entry, so the
 * kernel's code and data stay mapped while a guest CR3 is active.
 */

.set MB_MAGIC, 0x1BADB002
.set MB_FLAGS, 0x00000003
.set MB_CHECKSUM, -(MB_MAGIC + MB_FLAGS)

/* Multiboot header: within the first 8 KiB of the file, 4-byte aligned. It
 * lives at the head of `.text.boot` so it is always retained and loaded. */
.section .text.boot, "ax"
.align 4
.long MB_MAGIC
.long MB_FLAGS
.long MB_CHECKSUM

/* PVH (Xen) entry note: QEMU reads this to boot a 64-bit ELF, entering at
 * the 32-bit physical entry below. It carries the same value in %ebx as the
 * multiboot info pointer, but this boot uses a fixed plan address instead. */
.section .note.Xen, "a", @note
.align 4
.long 4                  /* namesz */
.long 4                  /* descsz */
.long 18                 /* XEN_ELFNOTE_PHYS32_ENTRY */
.asciz "Xen"
.align 4
.long _start

.code32
.global _start
.type _start, @function
_start:
    cli
    movl $amd64_boot_stack_top, %esp

    /* Save the Multiboot handoff; the setup below clobbers the registers. */
    movl %eax, amd64_mb_magic
    movl %ebx, amd64_mb_info

    lgdt amd64_gdt_desc

    /* Zero the four static page tables (16 KiB = 4096 dwords). */
    xorl %eax, %eax
    movl $amd64_boot_pml4, %edi
    movl $4096, %ecx
    rep stosl

    /* PML4[0] -> low PDPT; PDPT[0] -> the 2 MiB-page PD. */
    movl $amd64_boot_pdpt_lo, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pml4
    movl $amd64_boot_pd, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pdpt_lo

    /* PML4[511] -> high PDPT; PDPT[510] -> the same PD at KERNEL_VMA. */
    movl $amd64_boot_pdpt_hi, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pml4 + 511 * 8
    movl $amd64_boot_pd, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pdpt_hi + 510 * 8

    /* The 2 MiB-page PD maps the low 1 GiB identity. */
    xorl %ecx, %ecx
1:
    movl %ecx, %eax
    shll $21, %eax
    orl $0x83, %eax
    movl %eax, amd64_boot_pd(,%ecx,8)
    movl $0, amd64_boot_pd + 4(,%ecx,8)
    incl %ecx
    cmpl $512, %ecx
    jne 1b

    /* Enable PAE and the SSE state long mode's compiler output needs. */
    movl %cr4, %eax
    orl $0x620, %eax
    movl %eax, %cr4
    movl $amd64_boot_pml4, %eax
    movl %eax, %cr3
    movl $0xC0000080, %ecx
    rdmsr
    orl $0x100, %eax
    wrmsr
    movl %cr0, %eax
    orl $0x80000001, %eax
    movl %eax, %cr0

    ljmp $0x08, $long_entry

.code64
long_entry:
    /* The kernel's high stack: `amd64_enter` saves this rsp in the Hart. */
    movabs $amd64_kernel_stack_top, %rsp
    movl amd64_mb_magic(%rip), %edi
    movl amd64_mb_info(%rip), %esi
    movabs $bootMain, %rax
    call *%rax
1:
    hlt
    jmp 1b

/*
 * Boot data: a minimal GDT for the far jump, the Multiboot handoff, the static
 * page tables, and the low boot stack. All of it is low because the 32-bit
 * stub runs before paging.
 */
.section .boot.data, "aw", @progbits
.align 16
amd64_gdt:
    .quad 0
    .quad 0x00AF9A000000FFFF       /* 0x08 kernel code */
    .quad 0x00AF92000000FFFF       /* 0x10 kernel data */
amd64_gdt_end:
amd64_gdt_desc:
    .word amd64_gdt_end - amd64_gdt - 1
    .quad amd64_gdt

.align 4
amd64_mb_magic:
    .long 0
amd64_mb_info:
    .long 0

.align 4096
.global amd64_boot_pml4
amd64_boot_pml4:
    .space 4096
amd64_boot_pdpt_lo:
    .space 4096
amd64_boot_pdpt_hi:
    .space 4096
amd64_boot_pd:
    .space 4096

.align 16
amd64_boot_stack:
    .space 16384
amd64_boot_stack_top:

.section .bss, "aw", @nobits
.align 16
.global amd64_kernel_stack
amd64_kernel_stack:
    .space 65536
.global amd64_kernel_stack_top
amd64_kernel_stack_top:
