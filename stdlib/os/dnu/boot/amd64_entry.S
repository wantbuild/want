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
 * The boot page tables identity-map the low 2 GiB and map the same 2 GiB at
 * `KERNEL_VMA`, plus a 1 GiB window at KERNEL_VMA-2GiB for physical 2..3 GiB
 * and a 2 GiB window at the base of the PML4[511] range for physical 4..6 GiB
 * (QEMU `pc`'s PCI hole sits between them). Every guest page table copies the
 * high PML4 entry, so the kernel's code and data stay mapped while a guest CR3
 * is active.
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

    /* Zero the nine static page tables (36 KiB = 9216 dwords). */
    xorl %eax, %eax
    movl $amd64_boot_pml4, %edi
    movl $9216, %ecx
    rep stosl

    /* PML4[0] -> low PDPT; PDPT[0] -> the 2 MiB-page PD. */
    movl $amd64_boot_pdpt_lo, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pml4
    movl $amd64_boot_pd, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pdpt_lo
    movl $amd64_boot_pd2, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pdpt_lo + 1 * 8

    /* PML4[511] -> high PDPT; PDPT[510] -> the same PD at KERNEL_VMA and
     * PDPT[511] -> PD2 covering the second GiB (physical 1 GiB..2 GiB).
     * PDPT[508] maps physical 2..3 GiB at KERNEL_VMA-2GiB so the kernel's
     * high alias reaches the full scratch arena below QEMU's PCI hole. */
    movl $amd64_boot_pdpt_hi, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pml4 + 511 * 8
    movl $amd64_boot_pd, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pdpt_hi + 510 * 8
    movl $amd64_boot_pd2, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pdpt_hi + 511 * 8
    movl $amd64_boot_pd3, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pdpt_hi + 508 * 8
    movl $amd64_boot_pd4, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pdpt_hi
    movl $amd64_boot_pd5, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pdpt_hi + 1 * 8

    /* The 2 MiB-page PD maps the low 1 GiB identity and PD2 maps the next
     * GiB at its high alias. */
    xorl %ecx, %ecx
1:
    movl %ecx, %eax
    shll $21, %eax
    orl $0x83, %eax
    movl %eax, amd64_boot_pd(,%ecx,8)
    movl $0, amd64_boot_pd + 4(,%ecx,8)
    leal 512(%ecx), %edx
    shll $21, %edx
    orl $0x83, %edx
    movl %edx, amd64_boot_pd2(,%ecx,8)
    movl $0, amd64_boot_pd2 + 4(,%ecx,8)
    leal 1024(%ecx), %edx
    shll $21, %edx
    orl $0x83, %edx
    movl %edx, amd64_boot_pd3(,%ecx,8)
    movl $0, amd64_boot_pd3 + 4(,%ecx,8)
    leal 2048(%ecx), %esi
    movl %esi, %edx
    shll $21, %edx
    orl $0x83, %edx
    movl %edx, amd64_boot_pd4(,%ecx,8)
    shrl $11, %esi
    movl %esi, amd64_boot_pd4 + 4(,%ecx,8)
    leal 2560(%ecx), %esi
    movl %esi, %edx
    shll $21, %edx
    orl $0x83, %edx
    movl %edx, amd64_boot_pd5(,%ecx,8)
    shrl $11, %esi
    movl %esi, amd64_boot_pd5 + 4(,%ecx,8)
    incl %ecx
    cmpl $512, %ecx
    jne 1b

    /* PML4[0] PDPT_lo[3] -> a PD that maps the local APIC's 2 MiB page
     * uncached, so the kernel can reach it without a second PML4. */
    movl $amd64_boot_lapic_pd, %eax
    orl $0x3, %eax
    movl %eax, amd64_boot_pdpt_lo + 3 * 8
    /* Also map it in the kernel high half at PDPT_hi[509], so guest page
     * tables (which copy the high-half PML4 entries) still reach the local
     * APIC for IPIs and EOI. The resulting virtual address is lapic_va in
     * mach/amd64.zig. */
    movl %eax, amd64_boot_pdpt_hi + 509 * 8
    movl $0xFEE00093, %eax
    movl %eax, amd64_boot_lapic_pd + 503 * 8
    movl $0, amd64_boot_lapic_pd + 503 * 8 + 4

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
amd64_boot_pd2:
    .space 4096
amd64_boot_pd3:
    .space 4096
amd64_boot_pd4:
    .space 4096
amd64_boot_pd5:
    .space 4096
amd64_boot_lapic_pd:
    .space 4096

.align 16
amd64_boot_stack:
    .space 16384
amd64_boot_stack_top:

/* AP bring-up trampoline. `bootMain` copies it to physical 0x8000 and sends
 * SIPIs. It starts in 16-bit real mode, builds a flat GDT, enters long mode
 * with the kernel's boot PML4, reads its APIC id, and calls `apMain`. */
.section .boot.data, "aw", @progbits
.align 16
.global ap_trampoline_start
ap_trampoline_start:
.code16
    cli
    xorw %ax, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    data32 lgdt (ap_gdt_desc - ap_trampoline_start + 0x8000)
    movl %cr0, %eax
    orl $1, %eax
    movl %eax, %cr0
    data32 ljmpl $0x08, $(ap_protected - ap_trampoline_start + 0x8000)
.code32
ap_protected:
    movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    movl $0x8000, %esp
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
    orl $0x80000000, %eax
    movl %eax, %cr0
    ljmpl $0x18, $(ap_long - ap_trampoline_start + 0x8000)
.code64
ap_long:
    movl $1, %eax
    cpuid
    shrl $24, %ebx
    /* Park an AP with no hart slot; keep 8 in sync with max_harts. */
    cmpl $8, %ebx
    jae ap_park
    movl %ebx, %edi
    movl %ebx, %ecx
    incq %rcx
    shlq $16, %rcx
    movabs $ap_stacks, %rax
    addq %rcx, %rax
    movq %rax, %rsp
    movabs $apMain, %rax
    callq *%rax
1:
    hlt
    jmp 1b
ap_park:
    hlt
    jmp ap_park

.align 16
ap_gdt:
    .quad 0
    .quad 0x00CF9A000000FFFF
    .quad 0x00CF92000000FFFF
    .quad 0x00AF9A000000FFFF
    .quad 0x00AF92000000FFFF
ap_gdt_end:
ap_gdt_desc:
    .word ap_gdt_end - ap_gdt - 1
    .long ap_gdt - ap_trampoline_start + 0x8000
.global ap_trampoline_end
ap_trampoline_end:

.section .bss, "aw", @nobits
.align 16
.global amd64_kernel_stack
amd64_kernel_stack:
    .space 65536
.global amd64_kernel_stack_top
amd64_kernel_stack_top:
