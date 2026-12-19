/*============================================================================
 * NakedHyper Bare-Metal ARMv8-A EL2 Type-1 Hypervisor Boot & World-Switch
 * - Enters and REMAINS in Hardware Hypervisor Mode (CurrentEL = EL2)
 * - 3-Level EL2 Stage-1 Strict W^X Page Tables (TTBR0_EL2 + SCTLR_EL2.WXN)
 * - Unmapped NULL Page & Unmapped BSP/AP Stack Guard Pages
 * - PSCI CPU_ON via SMC (#0) bringing all Secondary Physical Cores into EL2
 * - VBAR_EL2 Trap Table + TPIDR_EL2 SMP-Safe EL2 <-> EL1h World Switch
 *   enforcing SPARK-built VTTBR_EL2 Hardware Stage-2 Page Tables (HCR_EL2.VM)
 *============================================================================*/

.set DESC_TABLE,        0x0000000000000003
.set EL2_L2_MMIO_RW_NX, 0x0040000000000441
.set EL2_L2_RAM_RW_NX,  0x0040000000000745
.set EL2_L3_CODE_RX,    0x00000000000007C7
.set EL2_L3_RO_NX,      0x00400000000007C7
.set EL2_L3_RW_NX,      0x0040000000000747

.set MAIR_EL2_VAL,      0x000000000000FF00
.set TCR_EL2_VAL,       0x0000000080823519
.set VTCR_EL2_VAL,      0x0000000080023559
.set HCR_GUEST_VAL,     ((1 << 31) | (1 << 19) | (1 << 4) | (1 << 0))
.set HCR_HOST_VAL,      (1 << 31)

/*----------------------------------------------------------------------------
 * 1. ARM64 64-Byte Bootable Image Header (0x644D5241)
 *----------------------------------------------------------------------------*/
.section .boot.header, "ax"
.global _start
_start:
    b       _start_el2_bsp
    .long   0
    .quad   0x00200000
    .quad   __image_size
    .quad   0x0000000A
    .quad   0
    .quad   0
    .quad   0
    .long   0x644D5241
    .long   0

/*----------------------------------------------------------------------------
 * 2. EL2 Primary Core (BSP) Entry
 *----------------------------------------------------------------------------*/
.section .boot.text, "ax"
.align 4
_start_el2_bsp:
    mov     x19, x0                     /* Save FDT physical address */
    msr     daifset, #15
    msr     spsel, #1

    /* Disable EL2 FP/SIMD traps; allow EL1 counter read only (EL1PCEN = 0) */
    msr     cptr_el2, xzr
    mov     x1, #1
    msr     cnthctl_el2, x1
    msr     cnthp_ctl_el2, xzr
    msr     cntvoff_el2, xzr
    isb

    /* Zero .bss */
    ldr     x1, =__bss_start
    ldr     x2, =__bss_end
1:
    cmp     x1, x2
    b.hs    2f
    str     xzr, [x1], #8
    b       1b
2:
    ldr     x1, =nh_fdt_phys_addr
    str     x19, [x1]

    /* Build EL2 Stage-1 Strict W^X Page Tables (0 .. 2 GiB Identity Map) */
    ldr     x0, =el2_l1_pt
    ldr     x1, =el2_l2_mmio
    orr     x2, x1, #DESC_TABLE
    str     x2, [x0, #0]

    /* Entry 0 unmapped NULL page trap; Entries 1..511 Device-nGnRnE RW+NX */
    str     xzr, [x1, #0]
    mov     x3, #1
    mov     x4, #0x00200000
    ldr     x5, =EL2_L2_MMIO_RW_NX
.Lmmio_el2:
    orr     x6, x4, x5
    str     x6, [x1, x3, lsl #3]
    add     x4, x4, #0x00200000
    add     x3, x3, #1
    cmp     x3, #512
    b.lo    .Lmmio_el2

    /* L1[1] (0x4000_0000 .. 0x7FFF_FFFF DRAM) -> el2_l2_dram */
    ldr     x1, =el2_l2_dram
    orr     x2, x1, #DESC_TABLE
    str     x2, [x0, #8]

    /* Bind el2_l2_dram[0..7] (0x4000_0000 .. 0x40FF_FFFF) to 8 x 4 KiB L3 PTs */
    ldr     x2, =el2_l3_pt0
    mov     x3, #0
.Lbind_el2_l3:
    orr     x6, x2, #DESC_TABLE
    str     x6, [x1, x3, lsl #3]
    add     x2, x2, #4096
    add     x3, x3, #1
    cmp     x3, #8
    b.lo    .Lbind_el2_l3

    /* Fill el2_l2_dram[8..511] (0x4100_0000 .. 0x7FFF_FFFF) as 2 MiB RW+NX RAM */
    mov     x3, #8
    mov     x4, #0x41000000
    ldr     x5, =EL2_L2_RAM_RW_NX
.Ldram_el2_l2:
    orr     x6, x4, x5
    str     x6, [x1, x3, lsl #3]
    add     x4, x4, #0x00200000
    add     x3, x3, #1
    cmp     x3, #512
    b.lo    .Ldram_el2_l2

    /* Populate 4096 x 4 KiB L3 PTEs with strict W^X & Stack Guard Pages */
    ldr     x1,  =el2_l3_pt0
    mov     x3,  #0
    mov     x4,  #0x40000000
    ldr     x7,  =__bsp_guard_page
    ldr     x8,  =__ap_guard_page
    ldr     x9,  =__rx_start
    ldr     x10, =__rx_end
    ldr     x11, =__ro_start
    ldr     x12, =__ro_end
    ldr     x13, =EL2_L3_CODE_RX
    ldr     x14, =EL2_L3_RO_NX
    ldr     x15, =EL2_L3_RW_NX

.Lel2_l3_loop:
    cmp     x4, x7
    b.eq    .Lel2_unmapped
    cmp     x4, x8
    b.eq    .Lel2_unmapped

    cmp     x4, x9
    b.lo    .Lel2_rw
    cmp     x4, x10
    b.lo    .Lel2_rx

    cmp     x4, x11
    b.lo    .Lel2_rw
    cmp     x4, x12
    b.lo    .Lel2_ro

.Lel2_rw:
    orr     x6, x4, x15
    b       .Lel2_store
.Lel2_rx:
    orr     x6, x4, x13
    b       .Lel2_store
.Lel2_ro:
    orr     x6, x4, x14
    b       .Lel2_store
.Lel2_unmapped:
    mov     x6, xzr
.Lel2_store:
    str     x6, [x1, x3, lsl #3]
    add     x4, x4, #4096
    add     x3, x3, #1
    cmp     x3, #4096
    b.lo    .Lel2_l3_loop

    /* Enable EL2 MMU + WXN + VBAR_EL2 */
    mrs     x1, CurrentEL
    lsr     x1, x1, #2
    and     x1, x1, #3
    cmp     x1, #2
    b.ne    .Lnot_el2

    bl      .Lenable_el2_mmu

.Lnot_el2:
    ldr     x0, =bsp_stack_top
    and     sp, x0, #~15
    mov     x0, #0
    mov     x1, #0
    bl      main

1:  wfi
    b       1b

/*----------------------------------------------------------------------------
 * 3. Secondary Core (AP) PSCI CPU_ON Entry in EL2 (x0 = Logical Core_ID)
 *----------------------------------------------------------------------------*/
.global _el2_ap_entry
.align 4
_el2_ap_entry:
    mov     x19, x0
    msr     daifset, #15
    msr     spsel, #1
    msr     cptr_el2, xzr
    mov     x1, #1
    msr     cnthctl_el2, x1
    msr     cnthp_ctl_el2, xzr
    msr     cntvoff_el2, xzr
    isb

    /* Reject out-of-range Core_ID (>= 16 or == 0) before stack offset shift */
    cmp     x19, #1
    b.lo    1f
    cmp     x19, #15
    b.hi    1f

    bl      .Lenable_el2_mmu

    ldr     x1, =ap_stacks_base
    lsl     x2, x19, #15
    add     x1, x1, x2
    and     sp, x1, #~15

    mov     x0, x19
    bl      nh_aarch64_ap_entry

1:  wfi
    b       1b

/*----------------------------------------------------------------------------
 * 4. Enable EL2 Stage-1 MMU & VBAR_EL2
 *----------------------------------------------------------------------------*/
.Lenable_el2_mmu:
    ldr     x1, =vector_table_el2
    msr     vbar_el2, x1

    ldr     x1, =MAIR_EL2_VAL
    msr     mair_el2, x1

    ldr     x1, =TCR_EL2_VAL
    msr     tcr_el2, x1

    ldr     x1, =el2_l1_pt
    msr     ttbr0_el2, x1
    dsb     ish
    isb

    tlbi    alle2
    dsb     ish
    isb

    /* SCTLR_EL2: RES1 | M(0) | C(2) | SA(3) | I(12) | WXN(19) */
    ldr     x1, =0x30C50830
    ldr     x2, =((1 << 0) | (1 << 2) | (1 << 3) | (1 << 12) | (1 << 19))
    orr     x1, x1, x2
    msr     sctlr_el2, x1
    dsb     ish
    isb
    ret

/*----------------------------------------------------------------------------
 * 5. Hardware Virtualization Primitives (CurrentEL, SMC PSCI, EL2->EL1h Run)
 *----------------------------------------------------------------------------*/
.global nh_arm64_current_el
nh_arm64_current_el:
    mrs     x0, CurrentEL
    lsr     x0, x0, #2
    and     x0, x0, #3
    ret

.global nh_arm64_smc
nh_arm64_smc:
    smc     #0
    ret

.global nh_arm64_icache_sync
nh_arm64_icache_sync:
    dsb     ish
    ic      ialluis
    dsb     ish
    isb
    ret

/* void nh_arm64_sync_code_range(uint64_t start_pa, uint64_t byte_len):
 * Cleans D-cache lines to PoU (dc cvau) across [start_pa, start_pa + byte_len),
 * then broadcasts Inner-Shareable I-cache invalidation (ic ialluis).
 */
.global nh_arm64_sync_code_range
nh_arm64_sync_code_range:
    add     x1, x0, x1
    bic     x0, x0, #63
1:  cmp     x0, x1
    b.hs    2f
    dc      cvau, x0
    add     x0, x0, #64
    b       1b
2:  dsb     ish
    ic      ialluis
    dsb     ish
    isb
    ret

.global nh_arm64_spin_lock
nh_arm64_spin_lock:
    mov     w1, #1
1:  ldaxr   w2, [x0]
    cbnz    w2, 2f
    stlxr   w2, w1, [x0]
    cbnz    w2, 1b
    ret
2:  yield
    b       1b

.global nh_arm64_spin_unlock
nh_arm64_spin_unlock:
    stlr    wzr, [x0]
    ret

.global nh_arm64_atomic_load_64
nh_arm64_atomic_load_64:
    ldar    x0, [x0]
    ret

.global nh_arm64_atomic_store_64
nh_arm64_atomic_store_64:
    stlr    x1, [x0]
    ret

.global nh_arm64_arm_el2_timer
nh_arm64_arm_el2_timer:
    msr     cnthp_tval_el2, x0
    mov     x1, #1
    msr     cnthp_ctl_el2, x1
    isb
    ret

.global nh_arm64_disarm_el2_timer
nh_arm64_disarm_el2_timer:
    msr     cnthp_ctl_el2, xzr
    isb
    ret

/* Extended Guest Architectural Context (NEON Q0..Q31, FPCR/FPSR, EL1 Sysregs) */
.global nh_arm64_save_ext_ctx
nh_arm64_save_ext_ctx:
    stp     q0,  q1,  [x0, #0]
    stp     q2,  q3,  [x0, #32]
    stp     q4,  q5,  [x0, #64]
    stp     q6,  q7,  [x0, #96]
    stp     q8,  q9,  [x0, #128]
    stp     q10, q11, [x0, #160]
    stp     q12, q13, [x0, #192]
    stp     q14, q15, [x0, #224]
    stp     q16, q17, [x0, #256]
    stp     q18, q19, [x0, #288]
    stp     q20, q21, [x0, #320]
    stp     q22, q23, [x0, #352]
    stp     q24, q25, [x0, #384]
    stp     q26, q27, [x0, #416]
    stp     q28, q29, [x0, #448]
    stp     q30, q31, [x0, #480]
    add     x3,  x0,  #512
    mrs     x1, fpcr
    mrs     x2, fpsr
    stp     x1, x2, [x3, #0]
    mrs     x1, sp_el0
    str     x1, [x3, #16]
    mrs     x1, ttbr0_el1
    mrs     x2, ttbr1_el1
    stp     x1, x2, [x3, #32]
    mrs     x1, tcr_el1
    mrs     x2, mair_el1
    stp     x1, x2, [x3, #48]
    mrs     x1, vbar_el1
    mrs     x2, esr_el1
    stp     x1, x2, [x3, #64]
    mrs     x1, far_el1
    mrs     x2, contextidr_el1
    stp     x1, x2, [x3, #80]
    mrs     x1, tpidr_el0
    mrs     x2, tpidr_el1
    stp     x1, x2, [x3, #96]
    mrs     x1, tpidrro_el0
    str     x1, [x3, #112]
    mrs     x1, cntv_ctl_el0
    mrs     x2, cntv_cval_el0
    stp     x1, x2, [x3, #128]
    ret

.global nh_arm64_load_ext_ctx
nh_arm64_load_ext_ctx:
    ldp     q0,  q1,  [x0, #0]
    ldp     q2,  q3,  [x0, #32]
    ldp     q4,  q5,  [x0, #64]
    ldp     q6,  q7,  [x0, #96]
    ldp     q8,  q9,  [x0, #128]
    ldp     q10, q11, [x0, #160]
    ldp     q12, q13, [x0, #192]
    ldp     q14, q15, [x0, #224]
    ldp     q16, q17, [x0, #256]
    ldp     q18, q19, [x0, #288]
    ldp     q20, q21, [x0, #320]
    ldp     q22, q23, [x0, #352]
    ldp     q24, q25, [x0, #384]
    ldp     q26, q27, [x0, #416]
    ldp     q28, q29, [x0, #448]
    ldp     q30, q31, [x0, #480]
    add     x3,  x0,  #512
    ldp     x1, x2, [x3, #0]
    msr     fpcr, x1
    msr     fpsr, x2
    ldr     x1, [x3, #16]
    msr     sp_el0, x1
    ldp     x1, x2, [x3, #32]
    msr     ttbr0_el1, x1
    msr     ttbr1_el1, x2
    ldp     x1, x2, [x3, #48]
    msr     tcr_el1, x1
    msr     mair_el1, x2
    ldp     x1, x2, [x3, #64]
    msr     vbar_el1, x1
    msr     esr_el1, x2
    ldp     x1, x2, [x3, #80]
    msr     far_el1, x1
    msr     contextidr_el1, x2
    ldp     x1, x2, [x3, #96]
    msr     tpidr_el0, x1
    msr     tpidr_el1, x2
    ldr     x1, [x3, #112]
    msr     tpidrro_el0, x1
    ldp     x1, x2, [x3, #128]
    msr     cntv_ctl_el0, x1
    msr     cntv_cval_el0, x2
    ret

/*
 * void nh_el2_run_guest(uint64_t *ctx)
 *   ctx[0..30] : Guest X0..X30 (offsets 0..240)
 *   ctx[31]    : Guest SP_EL1  (offset 248)
 *   ctx[32]    : Guest ELR_EL2 (offset 256)
 *   ctx[33]    : Guest SPSR_EL2(offset 264)
 *   ctx[34]    : Cell VTTBR_EL2(offset 272)
 *   ctx[35]    : Out ESR_EL2   (offset 280)
 *   ctx[36]    : Out FAR_EL2   (offset 288)
 *   ctx[37]    : Out HPFAR_EL2 (offset 296)
 *   ctx[38]    : Saved EL2 SP  (offset 304)
 */
.global nh_el2_run_guest
nh_el2_run_guest:
    sub     sp, sp, #96
    stp     x19, x20, [sp, #0]
    stp     x21, x22, [sp, #16]
    stp     x23, x24, [sp, #32]
    stp     x25, x26, [sp, #48]
    stp     x27, x28, [sp, #64]
    stp     x29, x30, [sp, #80]

    mov     x1, sp
    str     x1, [x0, #304]
    msr     tpidr_el2, x0

    /* Configure EL1 guest environment (EL1 Stage-1 MMU off -> GVA == GPA,
     * while HCR_EL2.VM = 1 enforces VTTBR_EL2 Hardware Stage-2 MMU!).
     */
    mov     x1, #(3 << 20)
    msr     cpacr_el1, x1
    ldr     x1, =0x30D00800
    msr     sctlr_el1, x1

    ldr     x1, [x0, #248]
    msr     sp_el1, x1
    ldr     x1, [x0, #256]
    msr     elr_el2, x1
    ldr     x1, [x0, #264]
    msr     spsr_el2, x1

    ldr     x1, [x0, #272]
    msr     vttbr_el2, x1
    ldr     x1, =VTCR_EL2_VAL
    msr     vtcr_el2, x1
    ldr     x1, =HCR_GUEST_VAL
    msr     hcr_el2, x1
    dsb     ish
    tlbi    vmalls12e1
    dsb     ish
    isb

    /* Restore Guest X2..X30, then X0..X1, and ERET to EL1h! */
    ldp     x2,  x3,  [x0, #16]
    ldp     x4,  x5,  [x0, #32]
    ldp     x6,  x7,  [x0, #48]
    ldp     x8,  x9,  [x0, #64]
    ldp     x10, x11, [x0, #80]
    ldp     x12, x13, [x0, #96]
    ldp     x14, x15, [x0, #112]
    ldp     x16, x17, [x0, #128]
    ldp     x18, x19, [x0, #144]
    ldp     x20, x21, [x0, #160]
    ldp     x22, x23, [x0, #176]
    ldp     x24, x25, [x0, #192]
    ldp     x26, x27, [x0, #208]
    ldp     x28, x29, [x0, #224]
    ldr     x30,      [x0, #240]
    ldp     x0,  x1,  [x0, #0]
    eret

/*----------------------------------------------------------------------------
 * 6. VBAR_EL2 Exception & Stage-2 Trap Vector Table (2 KiB Aligned)
 *----------------------------------------------------------------------------*/
.align 11
.global vector_table_el2
vector_table_el2:
    /* Current EL2 with SP0 */
    b       .Lel2_fatal
    .balign 0x80
    b       .Lel2_fatal
    .balign 0x80
    b       .Lel2_fatal
    .balign 0x80
    b       .Lel2_fatal

    /* Current EL2 with SPx */
    .balign 0x80
    b       .Lel2_fatal
    .balign 0x80
    b       .Lel2_fatal
    .balign 0x80
    b       .Lel2_fatal
    .balign 0x80
    b       .Lel2_fatal

    /* Lower EL (EL1 Guest Cell in AArch64): Sync, Preemption IRQ, FIQ, SError */
    .balign 0x80
    b       .Lel2_lower_sync
    .balign 0x80
    b       .Lel2_lower_irq
    .balign 0x80
    b       .Lel2_lower_async
    .balign 0x80
    b       .Lel2_lower_async

    /* Lower EL (AArch32 - unused/trapped cleanly) */
    .balign 0x80
    b       .Lel2_lower_sync
    .balign 0x80
    b       .Lel2_lower_irq
    .balign 0x80
    b       .Lel2_lower_async
    .balign 0x80
    b       .Lel2_lower_async

.Lel2_lower_irq:
    /* Hardware EL2 physical timer (CNTHP PPI 26) or Preempt SGI under HCR_EL2.IMO=1:
     * Deassert CNTHP_CTL_EL2 without clobbering any guest GPR, spill x0..x1, and
     * tag ESR_EL2 with EC=0x3F (0xFC00_0000) for Decode_ARM64_Guest_Exit.
     */
    msr     cnthp_ctl_el2, xzr
    stp     x0, x1, [sp, #-16]!
    mov     x1, #0xFC000000
    msr     esr_el2, x1
    b       .Lel2_save_gprs

.Lel2_lower_async:
    /* Asynchronous FIQ/SError from Lower EL does not update ESR_EL2;
     * zero ESR_EL2 (EC = 0x00 = Unknown/Unexpected Trap, never EC=0x16 HVC!)
     * before saving full guest context so Decode_ARM64_Guest_Exit quarantines cleanly.
     */
    msr     esr_el2, xzr
    b       .Lel2_lower_sync

.Lel2_lower_sync:
    stp     x0, x1, [sp, #-16]!
.Lel2_save_gprs:
    mrs     x0, tpidr_el2

    stp     x2,  x3,  [x0, #16]
    stp     x4,  x5,  [x0, #32]
    stp     x6,  x7,  [x0, #48]
    stp     x8,  x9,  [x0, #64]
    stp     x10, x11, [x0, #80]
    stp     x12, x13, [x0, #96]
    stp     x14, x15, [x0, #112]
    stp     x16, x17, [x0, #128]
    stp     x18, x19, [x0, #144]
    stp     x20, x21, [x0, #160]
    stp     x22, x23, [x0, #176]
    stp     x24, x25, [x0, #192]
    stp     x26, x27, [x0, #208]
    stp     x28, x29, [x0, #224]
    str     x30,      [x0, #240]

    ldp     x2, x3, [sp], #16
    stp     x2, x3, [x0, #0]

    mrs     x1, sp_el1
    str     x1, [x0, #248]
    mrs     x1, elr_el2
    str     x1, [x0, #256]
    mrs     x1, spsr_el2
    str     x1, [x0, #264]
    mrs     x1, esr_el2
    str     x1, [x0, #280]
    mrs     x1, far_el2
    str     x1, [x0, #288]
    mrs     x1, hpfar_el2
    str     x1, [x0, #296]

    ldr     x1, =HCR_HOST_VAL
    msr     hcr_el2, x1
    isb

    ldr     x1, [x0, #304]
    mov     sp, x1
    ldp     x19, x20, [sp, #0]
    ldp     x21, x22, [sp, #16]
    ldp     x23, x24, [sp, #32]
    ldp     x25, x26, [sp, #48]
    ldp     x27, x28, [sp, #64]
    ldp     x29, x30, [sp, #80]
    add     sp, sp, #96
    ret

.Lel2_fatal:
    wfi
    b       .Lel2_fatal

/*----------------------------------------------------------------------------
 * 7. Static EL2 Page Tables & Guarded Per-Core Stacks (.bss)
 *----------------------------------------------------------------------------*/
.section .bss, "aw", @nobits
.align 12
el2_l1_pt:
    .skip 4096
el2_l2_mmio:
    .skip 4096
el2_l2_dram:
    .skip 4096
el2_l3_pt0:
    .skip (8 * 4096)

.align 12
.global __bsp_guard_page
__bsp_guard_page:
    .skip 4096
bsp_stack_bottom:
    .skip (256 * 1024)
.global bsp_stack_top
bsp_stack_top:

.align 12
.global __ap_guard_page
__ap_guard_page:
    .skip 4096
.global ap_stacks_base
ap_stacks_base:
    .skip (16 * 32768)

.align 3
.global nh_fdt_phys_addr
nh_fdt_phys_addr:
    .skip 8
