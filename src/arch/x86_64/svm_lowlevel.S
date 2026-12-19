/*============================================================================
 * NakedHyper x86-64 AMD-V (SVM + Hardware NPT) Low-Level Virtualization Layer
 * - CPUID SVM & Nested Paging (NPT) Feature Detection
 * - Per-Core IA32_EFER.SVME & MSR_VM_HSAVE_PA Initialization
 * - Full General-Purpose Register World Switch around Hardware VMRUN
 *============================================================================*/

.section .text, "ax"
.code64

/* uint64_t nh_x86_has_svm_npt(void): returns 1 if both SVM and NPT exist */
.global nh_x86_has_svm_npt
nh_x86_has_svm_npt:
    pushq   %rbx
    movl    $0x80000000, %eax
    cpuid
    cmpl    $0x8000000A, %eax
    jb      .Lno_svm

    movl    $0x80000001, %eax
    cpuid
    testl   $(1 << 2), %ecx         /* ECX[2] = SVM */
    jz      .Lno_svm

    movl    $0x8000000A, %eax
    cpuid
    testl   $(1 << 0), %edx         /* EDX[0] = Nested Paging (NP) */
    jz      .Lno_svm

    movq    $1, %rax
    popq    %rbx
    ret

.Lno_svm:
    xorq    %rax, %rax
    popq    %rbx
    ret

/* void nh_x86_svm_enable_core(uint64_t hsave_pa) */
.global nh_x86_svm_enable_core
nh_x86_svm_enable_core:
    /* 1. Enable IA32_EFER.SVME (bit 12 of MSR 0xC0000080) */
    movl    $0xC0000080, %ecx
    rdmsr
    orl     $(1 << 12), %eax
    wrmsr

    /* 2. Program MSR_VM_HSAVE_PA (0xC0010117) with 4 KiB-aligned hsave_pa */
    movq    %rdi, %rax
    movq    %rdi, %rdx
    shrq    $32, %rdx
    movl    $0xC0010117, %ecx
    wrmsr
    ret

/*
 * void nh_x86_svm_vmrun(uint64_t vmcb_pa, uint64_t *gprs)
 *   %rdi = vmcb_pa
 *   %rsi = pointer to 16 x uint64_t guest GPR save block:
 *     gprs[0]=rbx, gprs[1]=rcx, gprs[2]=rdx, gprs[3]=rsi,
 *     gprs[4]=rdi, gprs[5]=rbp, gprs[6]=r8,  gprs[7]=r9,
 *     gprs[8]=r10, gprs[9]=r11, gprs[10]=r12,gprs[11]=r13,
 *     gprs[12]=r14,gprs[13]=r15
 *   (Guest RAX, RSP, RIP, RFLAGS are switched automatically via VMCB!)
 */
.global nh_x86_svm_vmrun
nh_x86_svm_vmrun:
    pushq   %rbp
    pushq   %rbx
    pushq   %r12
    pushq   %r13
    pushq   %r14
    pushq   %r15
    pushq   %rsi                    /* Save gprs pointer on host stack */

    movq    %rdi, %rax              /* %rax = physical address of VMCB */

    movq    0(%rsi),   %rbx
    movq    8(%rsi),   %rcx
    movq    16(%rsi),  %rdx
    movq    32(%rsi),  %rdi
    movq    40(%rsi),  %rbp
    movq    48(%rsi),  %r8
    movq    56(%rsi),  %r9
    movq    64(%rsi),  %r10
    movq    72(%rsi),  %r11
    movq    80(%rsi),  %r12
    movq    88(%rsi),  %r13
    movq    96(%rsi),  %r14
    movq    104(%rsi), %r15
    movq    24(%rsi),  %rsi

    vmrun

    /* #VMEXIT landed here: spill guest %rsi temporarily and reload gprs ptr */
    pushq   %rsi
    movq    8(%rsp),   %rsi         /* %rsi = gprs pointer */

    movq    %rbx, 0(%rsi)
    movq    %rcx, 8(%rsi)
    movq    %rdx, 16(%rsi)
    popq    %rax                    /* guest %rsi */
    movq    %rax, 24(%rsi)
    movq    %rdi, 32(%rsi)
    movq    %rbp, 40(%rsi)
    movq    %r8,  48(%rsi)
    movq    %r9,  56(%rsi)
    movq    %r10, 64(%rsi)
    movq    %r11, 72(%rsi)
    movq    %r12, 80(%rsi)
    movq    %r13, 88(%rsi)
    movq    %r14, 96(%rsi)
    movq    %r15, 104(%rsi)

    addq    $8, %rsp                /* Drop saved gprs pointer */
    popq    %r15
    popq    %r14
    popq    %r13
    popq    %r12
    popq    %rbx
    popq    %rbp
    ret

/* Extended Segment/Syscall State (VMSAVE/VMLOAD), x87/SIMD State (FXSAVE64/FXRSTOR64)
 * and Controlled GIF=1->0 Pending Interrupt Drain after #VMEXIT:
 */
.global nh_x86_svm_vmsave
nh_x86_svm_vmsave:
    movq    %rdi, %rax
    vmsave
    ret

.global nh_x86_svm_vmload
nh_x86_svm_vmload:
    movq    %rdi, %rax
    vmload
    ret

.global nh_x86_fxsave64
nh_x86_fxsave64:
    fxsave64 (%rdi)
    ret

.global nh_x86_fxrstor64
nh_x86_fxrstor64:
    fxrstor64 (%rdi)
    ret

.global nh_x86_svm_clgi
nh_x86_svm_clgi:
    clgi
    ret

.global nh_x86_svm_drain_intr
nh_x86_svm_drain_intr:
    stgi
    nop
    clgi
    ret
