/*============================================================================
 * Position-Independent Bare-Metal x86-64 Guest Cell Payloads (V1 & V2)
 * Executed inside AMD-V SVM Guest Mode under SPARK-built Hardware NPT (nCR3)!
 * Entry registers initialized by NakedHyper:
 *   %r12 = Cell_ID (1 .. 104)
 *   %r13 = Persistent Arena GPA (Data_Frame base PA)
 *   %r14 = Rogue Cross-Cell Target GPA (Foreign Cell private memory)
 *============================================================================*/

.section .rodata, "a"
.code64

/*----------------------------------------------------------------------------
 * Guest Cell Payload V1 (Reports Payload_Version = 1)
 *----------------------------------------------------------------------------*/
.align 16
.global nh_guest_x86_v1_start
.global nh_guest_x86_v1_end
nh_guest_x86_v1_start:
    movabsq $0x4E484152454E4131, %rcx   /* "NHARENA1" */
    cmpq    %rcx, 0(%r13)
    je      1f
    movq    %rcx, 0(%r13)
    movq    $100, 8(%r13)
1:
    /* Seed cell-unique SSE %xmm0 sentinel (0x5A00 + Cell_ID) */
    leaq    0x5A00(%r12), %rbp
    movq    %rbp, %xmm0

.Lx86_v1_loop:
    movq    8(%r13), %r15
    incq    %r15
    movq    %r15, 8(%r13)

    /* Verify SSE %xmm0 sentinel across context switches */
    movq    %xmm0, %rcx
    cmpq    %rbp, %rcx
    jne     .Lx86_v1_simd_bad
    movl    $0x514D0000, %ecx
    orq     %r12, %rcx
    movq    %rcx, 16(%r13)
    jmp     .Lx86_v1_hcall
.Lx86_v1_simd_bad:
    movl    $0xDEAD514D, %ecx
    movq    %rcx, 16(%r13)

.Lx86_v1_hcall:
    /* Hypercall HC_Heartbeat_Poll (rdi=1, rsi=Arena_Counter, rdx=Version 1) */
    movq    $1, %rdi
    movq    %r15, %rsi
    movq    $1, %rdx
    vmmcall

    /* Return action in %rax: 0xBAD0ACC5 triggers rogue cross-cell read! */
    movl    $0xBAD0ACC5, %ecx
    cmpq    %rcx, %rax
    jne     2f
    movq    0(%r14), %rax               /* HARDWARE NPT PAGE FAULT (0x400)! */
2:
    /* Return action 0x5E1F1009 enters non-cooperative CLI infinite CPU spin! */
    movl    $0x5E1F1009, %ecx
    cmpq    %rcx, %rax
    je      .Lx86_v1_noncoop_entry

    cmpq    $1, %r12
    jne     3f
    testq   $15, %r15
    jnz     .Lx86_v1_loop
    /* Cell 1 -> NakedBus Ch 1 Send (rdi=2, rsi=1, rdx=Arena_Counter) */
    movq    $2, %rdi
    movq    $1, %rsi
    movq    %r15, %rdx
    vmmcall
    jmp     .Lx86_v1_loop
3:
    cmpq    $2, %r12
    jne     .Lx86_v1_loop
    /* Cell 2 -> NakedBus Ch 1 Recv (rdi=3, rsi=1, rdx=0) */
    movq    $3, %rdi
    movq    $1, %rsi
    xorq    %rdx, %rdx
    vmmcall
    jmp     .Lx86_v1_loop

.Lx86_v1_noncoop_entry:
    cli                                 /* Guest disables RFLAGS.IF = 0 */
.Lx86_v1_noncoop_spin:
    movq    8(%r13), %r15
    incq    %r15
    movq    %r15, 8(%r13)
    movq    %xmm0, %rax
    cmpq    %rbp, %rax
    jne     .Lx86_v1_nc_simd_bad
    movl    $0x514D0000, %ecx
    orq     %r12, %rcx
    movq    %rcx, 16(%r13)
    jmp     .Lx86_v1_noncoop_spin
.Lx86_v1_nc_simd_bad:
    movl    $0xDEAD514D, %ecx
    movq    %rcx, 16(%r13)
    jmp     .Lx86_v1_noncoop_spin
nh_guest_x86_v1_end:

/*----------------------------------------------------------------------------
 * Guest Cell Payload V2 (Live Upgraded Binary — Reports Payload_Version = 2)
 *----------------------------------------------------------------------------*/
.align 16
.global nh_guest_x86_v2_start
.global nh_guest_x86_v2_end
nh_guest_x86_v2_start:
    movabsq $0x4E484152454E4131, %rcx
    cmpq    %rcx, 0(%r13)
    je      1f
    movq    %rcx, 0(%r13)
    movq    $100, 8(%r13)
1:
    leaq    0x5A00(%r12), %rbp
    movq    %rbp, %xmm0

.Lx86_v2_loop:
    movq    8(%r13), %r15
    incq    %r15
    movq    %r15, 8(%r13)

    movq    %xmm0, %rcx
    cmpq    %rbp, %rcx
    jne     .Lx86_v2_simd_bad
    movl    $0x514D0000, %ecx
    orq     %r12, %rcx
    movq    %rcx, 16(%r13)
    jmp     .Lx86_v2_hcall
.Lx86_v2_simd_bad:
    movl    $0xDEAD514D, %ecx
    movq    %rcx, 16(%r13)

.Lx86_v2_hcall:
    /* Hypercall HC_Heartbeat_Poll (rdi=1, rsi=Arena_Counter, rdx=Version 2!) */
    movq    $1, %rdi
    movq    %r15, %rsi
    movq    $2, %rdx
    vmmcall

    movl    $0xBAD0ACC5, %ecx
    cmpq    %rcx, %rax
    jne     2f
    movq    0(%r14), %rax
2:
    movl    $0x5E1F1009, %ecx
    cmpq    %rcx, %rax
    je      .Lx86_v2_noncoop_entry

    cmpq    $1, %r12
    jne     3f
    testq   $15, %r15
    jnz     .Lx86_v2_loop
    movq    $2, %rdi
    movq    $1, %rsi
    movq    %r15, %rdx
    vmmcall
    jmp     .Lx86_v2_loop
3:
    cmpq    $2, %r12
    jne     .Lx86_v2_loop
    movq    $3, %rdi
    movq    $1, %rsi
    xorq    %rdx, %rdx
    vmmcall
    jmp     .Lx86_v2_loop

.Lx86_v2_noncoop_entry:
    cli
.Lx86_v2_noncoop_spin:
    movq    8(%r13), %r15
    incq    %r15
    movq    %r15, 8(%r13)
    movq    %xmm0, %rax
    cmpq    %rbp, %rax
    jne     .Lx86_v2_nc_simd_bad
    movl    $0x514D0000, %ecx
    orq     %r12, %rcx
    movq    %rcx, 16(%r13)
    jmp     .Lx86_v2_noncoop_spin
.Lx86_v2_nc_simd_bad:
    movl    $0xDEAD514D, %ecx
    movq    %rcx, 16(%r13)
    jmp     .Lx86_v2_noncoop_spin
nh_guest_x86_v2_end:
