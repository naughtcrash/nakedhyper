/*============================================================================
 * Position-Independent Bare-Metal ARM64 EL1 Guest Cell Payloads (V1 & V2)
 * Executed in hardware EL1h under EL2 VTTBR_EL2 Stage-2 MMU isolation!
 * Entry registers initialized by NakedHyper:
 *   x19 = Cell_ID (1 .. 104)
 *   x20 = Persistent Arena GPA (Data_Frame base PA)
 *   x21 = Rogue Cross-Cell Target GPA (Foreign Cell private memory)
 *============================================================================*/

.section .rodata, "a"

/*----------------------------------------------------------------------------
 * Guest Cell Payload V1 (Reports Payload_Version = 1)
 *----------------------------------------------------------------------------*/
.align 4
.global nh_guest_arm64_v1_start
.global nh_guest_arm64_v1_end
nh_guest_arm64_v1_start:
    /* Enable EL1 FP/SIMD (CPACR_EL1.FPEN = 0b11) for NEON context isolation check */
    mov     x9, #(3 << 20)
    msr     cpacr_el1, x9
    isb

    /* Magic "NHARENA1" = 0x4E484152454E4131 */
    movz    x23, #0x4131
    movk    x23, #0x454E, lsl #16
    movk    x23, #0x4152, lsl #32
    movk    x23, #0x4E48, lsl #48

    ldr     x24, [x20, #0]
    cmp     x24, x23
    b.eq    1f
    str     x23, [x20, #0]
    mov     x24, #100
    str     x24, [x20, #8]
1:
    /* Seed cell-unique NEON d0 sentinel (0x5A00 + Cell_ID) */
    movz    x27, #0x5A00
    add     x27, x27, x19
    fmov    d0, x27

    /* Rogue fault target signature 0xBAD0ACC5 & Non-Coop spin 0x5E1F1009 */
    movz    x25, #0xACC5
    movk    x25, #0xBAD0, lsl #16
    movz    x26, #0x1009
    movk    x26, #0x5E1F, lsl #16

.Lv1_loop:
    ldr     x22, [x20, #8]
    add     x22, x22, #1
    str     x22, [x20, #8]

    /* Verify NEON d0 sentinel across context switches */
    fmov    x11, d0
    cmp     x11, x27
    b.ne    .Lv1_simd_bad
    movz    x12, #0x0000
    movk    x12, #0x514D, lsl #16
    orr     x12, x12, x19
    str     x12, [x20, #16]
    b       .Lv1_hcall
.Lv1_simd_bad:
    movz    x12, #0x514D
    movk    x12, #0xDEAD, lsl #16
    str     x12, [x20, #16]

.Lv1_hcall:
    /* Hypercall HC_Heartbeat_Poll (x0=1, x1=Arena_Counter, x2=Version 1) */
    mov     x0, #1
    mov     x1, x22
    mov     x2, #1
    hvc     #0

    /* If hypervisor armed cross-cell fault test, attempt illegal read! */
    cmp     x0, x25
    b.ne    2f
    ldr     x9, [x21, #0]               /* HARDWARE STAGE-2 MMU FAULT! */
2:
    /* If hypervisor commanded non-cooperative CPU spin, mask IRQs & spin forever! */
    cmp     x0, x26
    b.eq    .Lv1_noncoop_entry

    cmp     x19, #1
    b.ne    3f
    and     x10, x22, #15
    cbnz    x10, .Lv1_loop
    /* Cell 1 -> NakedBus Ch 1 Send (x0=2, x1=1, x2=Arena_Counter) */
    mov     x0, #2
    mov     x1, #1
    mov     x2, x22
    hvc     #0
    b       .Lv1_loop
3:
    cmp     x19, #2
    b.ne    .Lv1_loop
    /* Cell 2 -> NakedBus Ch 1 Recv (x0=3, x1=1, x2=0) */
    mov     x0, #3
    mov     x1, #1
    mov     x2, #0
    hvc     #0
    b       .Lv1_loop

.Lv1_noncoop_entry:
    msr     daifset, #15                /* Guest masks ALL interrupts (PSTATE.DAIF=1111) */
.Lv1_noncoop_spin:
    ldr     x22, [x20, #8]
    add     x22, x22, #1
    str     x22, [x20, #8]
    fmov    x11, d0
    cmp     x11, x27
    b.ne    .Lv1_nc_simd_bad
    movz    x12, #0x0000
    movk    x12, #0x514D, lsl #16
    orr     x12, x12, x19
    str     x12, [x20, #16]
    b       .Lv1_noncoop_spin
.Lv1_nc_simd_bad:
    movz    x12, #0x514D
    movk    x12, #0xDEAD, lsl #16
    str     x12, [x20, #16]
    b       .Lv1_noncoop_spin
nh_guest_arm64_v1_end:

/*----------------------------------------------------------------------------
 * Guest Cell Payload V2 (Live Upgraded Binary — Reports Payload_Version = 2)
 *----------------------------------------------------------------------------*/
.align 4
.global nh_guest_arm64_v2_start
.global nh_guest_arm64_v2_end
nh_guest_arm64_v2_start:
    mov     x9, #(3 << 20)
    msr     cpacr_el1, x9
    isb

    movz    x23, #0x4131
    movk    x23, #0x454E, lsl #16
    movk    x23, #0x4152, lsl #32
    movk    x23, #0x4E48, lsl #48

    ldr     x24, [x20, #0]
    cmp     x24, x23
    b.eq    1f
    str     x23, [x20, #0]
    mov     x24, #100
    str     x24, [x20, #8]
1:
    movz    x27, #0x5A00
    add     x27, x27, x19
    fmov    d0, x27

    movz    x25, #0xACC5
    movk    x25, #0xBAD0, lsl #16
    movz    x26, #0x1009
    movk    x26, #0x5E1F, lsl #16

.Lv2_loop:
    ldr     x22, [x20, #8]
    add     x22, x22, #1
    str     x22, [x20, #8]

    fmov    x11, d0
    cmp     x11, x27
    b.ne    .Lv2_simd_bad
    movz    x12, #0x0000
    movk    x12, #0x514D, lsl #16
    orr     x12, x12, x19
    str     x12, [x20, #16]
    b       .Lv2_hcall
.Lv2_simd_bad:
    movz    x12, #0x514D
    movk    x12, #0xDEAD, lsl #16
    str     x12, [x20, #16]

.Lv2_hcall:
    /* Hypercall HC_Heartbeat_Poll (x0=1, x1=Arena_Counter, x2=Version 2!) */
    mov     x0, #1
    mov     x1, x22
    mov     x2, #2
    hvc     #0

    cmp     x0, x25
    b.ne    2f
    ldr     x9, [x21, #0]
2:
    cmp     x0, x26
    b.eq    .Lv2_noncoop_entry

    cmp     x19, #1
    b.ne    3f
    and     x10, x22, #15
    cbnz    x10, .Lv2_loop
    mov     x0, #2
    mov     x1, #1
    mov     x2, x22
    hvc     #0
    b       .Lv2_loop
3:
    cmp     x19, #2
    b.ne    .Lv2_loop
    mov     x0, #3
    mov     x1, #1
    mov     x2, #0
    hvc     #0
    b       .Lv2_loop

.Lv2_noncoop_entry:
    msr     daifset, #15
.Lv2_noncoop_spin:
    ldr     x22, [x20, #8]
    add     x22, x22, #1
    str     x22, [x20, #8]
    fmov    x11, d0
    cmp     x11, x27
    b.ne    .Lv2_nc_simd_bad
    movz    x12, #0x0000
    movk    x12, #0x514D, lsl #16
    orr     x12, x12, x19
    str     x12, [x20, #16]
    b       .Lv2_noncoop_spin
.Lv2_nc_simd_bad:
    movz    x12, #0x514D
    movk    x12, #0xDEAD, lsl #16
    str     x12, [x20, #16]
    b       .Lv2_noncoop_spin
nh_guest_arm64_v2_end:
