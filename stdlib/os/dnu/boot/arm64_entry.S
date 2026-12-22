/*
 * arm64_entry.S is the AArch64 boot trampoline for the dnu kernel. It is the
 * only part of the arm64 machine that cannot be Zig: the entry runs with the
 * MMU off, and every Zig symbol is linked at its high virtual address, which is
 * not fetchable until translation is on.
 *
 * QEMU's `virt` machine loads the ELF and starts the primary CPU at EL1 with
 * the MMU off (or at EL2 when virtualization is enabled, which the trampoline
 * drops from). `_start` builds a small set of page tables mapping the kernel's
 * RAM in TTBR1 and identity-maps the running code in TTBR0, turns on the MMU,
 * and jumps to the high half.
 *
 * The kernel runs at KERNEL_VMA, so a physical address `p` is reachable at
 * `p + KERNEL_VMA` through TTBR1. `Space` manages only TTBR0, so a guest page
 * table needs no kernel entries: TTBR1 keeps the kernel mapped across every
 * address-space switch.
 */

.set KERNEL_VMA,   0xffff000000000000
.set PHYS_BASE,    0x40000000

/* 1 GiB L1 block descriptors. AttrIndx 0 is Normal (MAIR 0xff), AttrIndx 1 is
 * Device-nGnRnE (MAIR 0x00); both are inner-shareable and accessed. The kernel
 * RAM block is EL1-executable (PXN clear, UXN set). */
.set NORMAL_BLOCK, PHYS_BASE | (3 << 8) | (1 << 10) | 1 | (1 << 54)
.set DEVICE_BLOCK, (1 << 2) | (3 << 8) | (1 << 10) | 1 | (1 << 53) | (1 << 54)

/* MAIR: Attr0 = Normal write-back, Attr1 = Device-nGnRnE. */
.set MAIR_VAL, 0xff

/* TCR_EL1: 48-bit VA on both halves, 4 KiB granule, write-back inner/outer
 * shareable walks, 40-bit physical addresses. */
.set TCR_VAL, (16 << 0) | (1 << 8) | (1 << 10) | (3 << 12) | \
              (16 << 16) | (1 << 24) | (1 << 26) | (3 << 28) | \
              (2 << 30) | (2 << 32)

/* SCTLR_EL1: MMU, caches, and the RES1 bits QEMU expects. */
.set SCTLR_VAL, (1 << 0) | (1 << 2) | (1 << 12) | (1 << 11) | \
                (1 << 20) | (1 << 22) | (1 << 23) | (1 << 28) | (1 << 29)

.section .text.boot, "ax"
.global _start
.type _start, @function
_start:
    /* x0 holds QEMU's device-tree pointer at reset; this boot uses a fixed
     * plan address instead, so it is ignored. */
    mrs x9, CurrentEL
    and x9, x9, #0xc
    cmp x9, #(2 << 2)
    b.eq el2_entry
    b el1_entry

el2_entry:
    /* Drop to EL1 with AArch64 execution and interrupts masked. */
    mov x0, #(1 << 31)
    msr hcr_el2, x0
    mov x0, #0x3c5
    msr spsr_el2, x0
    adr x0, el1_entry
    msr elr_el2, x0
    eret

el1_entry:
    /* Zero the four boot tables (16 KiB). */
    ldr x0, =boot_l0_hi
    mov x1, #(4 * 4096 / 8)
    mov x2, #0
1:
    str x2, [x0], #8
    subs x1, x1, #1
    b.ne 1b

    /* TTBR1 root[0] -> the high L1, whose first two entries map the device
     * page at 0x0 and the kernel RAM at PHYS_BASE. */
    ldr x0, =boot_l0_hi
    ldr x1, =boot_l1_hi
    orr x1, x1, #3
    str x1, [x0]
    ldr x0, =boot_l1_hi
    ldr x1, =DEVICE_BLOCK
    str x1, [x0]
    ldr x1, =NORMAL_BLOCK
    str x1, [x0, #8]

    /* TTBR0 root[0] -> the low L1, which identity-maps the running code so the
     * trampoline keeps executing once the MMU is on. */
    ldr x0, =boot_l0_lo
    ldr x1, =boot_l1_lo
    orr x1, x1, #3
    str x1, [x0]
    ldr x0, =boot_l1_lo
    ldr x1, =NORMAL_BLOCK
    str x1, [x0, #8]

    ldr x0, =MAIR_VAL
    msr mair_el1, x0
    ldr x0, =TCR_VAL
    msr tcr_el1, x0
    ldr x0, =boot_l0_lo
    msr ttbr0_el1, x0
    ldr x0, =boot_l0_hi
    msr ttbr1_el1, x0
    dsb sy
    isb

    ldr x0, =SCTLR_VAL
    msr sctlr_el1, x0
    /* Enable FP/SIMD at EL0 and EL1 before any Zig code runs; the compiler
     * uses SIMD registers even for plain memory operations. */
    movz x0, #0x30, lsl #16
    msr cpacr_el1, x0
    isb

    /* Translation is on: switch to the high stack and the high entry. */
    ldr x0, =arm64_kernel_stack_top
    mov sp, x0
    ldr x1, =bootMain
    br x1

/*
 * secondary_entry is where PSCI CPU_ON starts a secondary core. It rebuilds
 * the same translation regime from the (already populated) boot tables, picks
 * its own per-hart stack, and jumps high to `secondaryMain`.
 */
.global secondary_entry
.type secondary_entry, @function
secondary_entry:
    /* PSCI starts a secondary at EL2 when virtualization is on; drop to EL1
     * first, as the primary's el2_entry does. */
    mrs x9, CurrentEL
    and x9, x9, #0xc
    cmp x9, #(2 << 2)
    b.ne 1f
    mov x0, #(1 << 31)
    msr hcr_el2, x0
    mov x0, #0x3c5
    msr spsr_el2, x0
    adr x0, 1f
    msr elr_el2, x0
    eret
1:
    ldr x0, =MAIR_VAL
    msr mair_el1, x0
    ldr x0, =TCR_VAL
    msr tcr_el1, x0
    ldr x0, =boot_l0_lo
    msr ttbr0_el1, x0
    ldr x0, =boot_l0_hi
    msr ttbr1_el1, x0
    dsb sy
    isb
    ldr x0, =SCTLR_VAL
    msr sctlr_el1, x0
    movz x0, #0x30, lsl #16
    msr cpacr_el1, x0
    isb
    /* Per-core stack: ap_stacks[mpidr & 0xff]. */
    mrs x1, mpidr_el1
    and x1, x1, #0xff
    mov x2, #0x10000
    ldr x3, =ap_stacks
    madd x3, x1, x2, x3
    add sp, x3, x2
    mov x0, x1
    ldr x9, =secondaryMain
    br x9

.section .boot.data, "aw", @progbits
.align 12
boot_l0_hi:
    .space 4096
boot_l1_hi:
    .space 4096
boot_l0_lo:
    .space 4096
boot_l1_lo:
    .space 4096

.section .bss, "aw", @nobits
.align 16
.global arm64_kernel_stack
arm64_kernel_stack:
    .space 65536
.global arm64_kernel_stack_top
arm64_kernel_stack_top:
