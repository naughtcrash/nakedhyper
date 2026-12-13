/*============================================================================
 * Position-Independent Bare-Metal x86-64 Guest Cell Payloads (V1 & V2)
 * Executed inside AMD-V SVM Guest Mode under SPARK-built Hardware NPT (nCR3)!
 * Entry registers initialized by NakedHyper:
 *   %r12 = Cell_ID (1 or 2)
 *   %r13 = Persistent Arena GPA (0x0120_0000 for Cell 1, 0x0160_0000 for Cell 2)
 *   %r14 = Rogue Cross-Cell Target GPA (0x0140_0000 = Cell 2 private memory)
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
.Lx86_v1_loop:
    movq    8(%r13), %r15
    incq    %r15
    movq    %r15, 8(%r13)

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
    /* Cell 2 -> NakedBus Ch 1 Recv (rdi=3, rsi=1, rdx=0) */
    movq    $3, %rdi
    movq    $1, %rsi
    xorq    %rdx, %rdx
    vmmcall
    jmp     .Lx86_v1_loop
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
.Lx86_v2_loop:
    movq    8(%r13), %r15
    incq    %r15
    movq    %r15, 8(%r13)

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
    movq    $3, %rdi
    movq    $1, %rsi
    xorq    %rdx, %rdx
    vmmcall
    jmp     .Lx86_v2_loop
nh_guest_x86_v2_end:
