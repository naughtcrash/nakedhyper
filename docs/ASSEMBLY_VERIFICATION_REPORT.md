# NakedHyper — Assembly & Hardware-Level Verification Report

## 1. Approach and tool choice

| Candidate | Outcome |
|---|---|
| Sail ARMv8 / x86 ISA models | Not used. Sail, Isabelle/HOL and Lean are not installed in this environment, and no network package installation was available. The Arm ASL-derived Sail model also needs an OCaml/Isabelle toolchain. **Blocked; not attempted.** |
| Isabelle/HOL, Lean | Same blocker. |
| **SMT instruction-level symbolic execution (used)** | Z3 4.13.0 and cvc5 1.1.2 (bundled with GNATprove) over QF_ABV / QF_BV. |

[verification/asm/verify_assembly_isa.py](../verification/asm/verify_assembly_isa.py) works on the **compiled object files**, not on the `.S` source:

1. Disassembles them with `x86_64-elf-objdump -d` / `aarch64-elf-objdump -d`:
   - `boot/obj_x86_64_production/svm_lowlevel.o`
   - `boot/obj_aarch64_production/el2_boot.o`
   - `vendor/nakedcore/build/obj_baremetal_multicore/boot_entry.o`
2. Translates each instruction of the targeted routine into SMT-LIB2 bit-vector / array transitions. Every intermediate register and memory state is a named constant (`declare-const` + `assert (=)`).
3. Asserts the **negation** of the property and requires `unsat` from the solver.
4. Re-generates two **sabotaged** variants and requires `sat`, i.e. a counterexample (non-vacuity).

Generated obligations are committed under `verification/asm/smt2/` and results under `verification/asm/isa_proof_results.json`. The script runs as gate 6 of `tools/ci_verify_all.sh` and in the `baremetal-el2-and-svm-suite` GitHub job.

### ISA semantics assumed (explicit)

- **Memory:** a single flat 64-bit word-addressed array; all accesses in the modelled routines are 8-byte, 8-byte-aligned loads/stores (preconditions assert the alignment). No sub-word aliasing, no MMIO side effects, no other agent writing memory concurrently.
- **x86-64:** `push`/`pop`/`mov`/`add`/`ret` per AMD64 APM Vol. 3. `VMRUN`/`#VMEXIT` is modelled as an **uninterpreted havoc** of the 14 non-VMCB GPRs (`rbx, rcx, rdx, rsi, rdi, rbp, r8–r15`), with `rsp` and memory preserved (APM Vol. 2 §15.5: host RSP restored from the host save area). This is an assumption about VMRUN, not a proof of it.
- **ARM64:** `stp`/`ldp`/`str`/`ldr` (immediate, pre-/post-index, PC-relative literal), `add`/`sub`/`mov`, `msr`/`mrs` as writes/reads of named system registers. `dsb`/`isb`/`tlbi` are no-ops for value semantics; their ordering effect is assumption H4. Guest execution between `eret` and the vector entry is a havoc of `x0..x30`, `SP_EL1`, `ELR_EL2`, `SPSR_EL2`, `ESR_EL2`, `FAR_EL2` and `HPFAR_EL2`. On asynchronous exceptions `ESR_EL2` keeps its **stale** prior value (ARM ARM D1.10.4), which the model represents as `stale_esr_0`.

## 2. Assembly inventory

| File | Routines | ELOC | In TCB | Verification status |
|---|---|---:|---|---|
| `src/arch/aarch64/el2_boot.S` | `_start`, `_start_el2_bsp`, `_el2_ap_entry`, `.Lenable_el2_mmu`, `nh_arm64_current_el`, `nh_arm64_smc`, `nh_arm64_icache_sync`, `nh_arm64_sync_code_range`, `nh_arm64_spin_lock/unlock`, `nh_arm64_atomic_load/store_64`, `nh_el2_run_guest`, `vector_table_el2`, `.Lel2_lower_async`, `.Lel2_lower_sync` | 399 | yes | T03a, T03b, T04, T05 (partial; see §4) |
| `src/arch/x86_64/svm_lowlevel.S` | `nh_x86_has_svm_npt`, `nh_x86_svm_enable_core`, `nh_x86_svm_vmrun` | 86 | yes | T01, T02 |
| `vendor/nakedcore/src/arch/x86_64/boot_entry.S` | Multiboot2/PVH entry, boot page tables, `nc_lock_trampoline_ro_nx`, AP trampoline, IDT stubs | 482 | yes (x86-64 image) | T05 (PTE policy only) |
| NakedCore inline `Asm` (`nakedcore-arch-x86_64-io.adb`, `last_chance_handler.adb`) | port I/O, MMIO, `cpuid`, `rdtsc`, fences, `lock xadd`/`cmpxchg`/`xchgb`, `lidt`, `cli/sti/hlt` | 26 + 4 blocks | yes | Not machine-checked; documented assumption H3/H5/H6 |
| `src/arch/aarch64/nakedhyper_hw.adb` inline `Asm` | `wfi`, `mrs cntpct_el0`, `mrs cntfrq_el0`, `yield`, `dsb ish` | 8 blocks | yes | Not machine-checked (single-instruction hints/reads) |
| `src/arch/*/guest_cells_*.S` | Guest test payloads | 171 | **no** (untrusted, executes in EL1 / SVM guest mode) | Out of TCB by design |

## 3. Machine-checked results (reproduced in the clean CI run)

| ID | Object / routine | Method | Instructions | Solver checks | Property proved (`unsat` of negation) |
|---|---|---|---:|---|---|
| **T01** | `svm_lowlevel.o` `nh_x86_svm_vmrun` | Instruction-level symbolic execution | 48 | cvc5, 2× unsat (cut-lemma + theorem) | `%rax = vmcb_pa` at `vmrun`; `%rsp` at `vmrun` = entry − 56. **Exact 14-GPR load bijection** `gprs[0..13]` → registers at `vmrun`. **Exact 14-GPR save bijection** after `#VMEXIT`, including the guest `%rsi` stack spill/reload. Callee-saved `%rbp %rbx %r12–%r15` restored; `%rsp` = entry + 8 and the return address is unchanged at `ret`. Frame condition: no memory outside `[rsp−64, rsp)` ∪ `gprs[0..13]` is modified. Lemma: the reloaded `gprs` pointer equals the original (proved first, then used) |
| **T02** | `nh_x86_svm_enable_core`, `nh_x86_has_svm_npt` | Hand-written semantic model; the instruction-sequence shape and all immediates (MSR numbers, masks, shift, CPUID leaves) are extracted from the disassembly | 29 | z3, 1× | `EFER.SVME` set and the other 63 EFER bits preserved; `VM_HSAVE_PA` receives the full 64-bit PA (`EDX:EAX` split); the feature gate returns 1 ⇔ max-ext-leaf ≥ `0x8000000A` ∧ `ECX[2]` ∧ `EDX[0]`; `%rbx` and `%rsp` preserved |
| **T03a** | `el2_boot.o` `nh_el2_run_guest` (entry to `eret`) | Instruction-level symbolic execution | 47 | cvc5, 1× | At `eret`: `HCR_EL2 = 0x80080001` (VM=1, TSC=1, RW=1), `VTCR_EL2 = 0x80023559`, `SCTLR_EL1 = 0x30D00800` (M=0), `VTTBR_EL2 = ctx[34]`, `SP_EL1 = ctx[31]`, `ELR_EL2 = ctx[32]`, `SPSR_EL2 = ctx[33]`, `TPIDR_EL2 = ctx`. Exact **31-GPR load bijection**. Host `x19–x30` spilled to `[sp−96, sp)`; `ctx[38] = sp−96`; no other memory modified |
| **T03b** | `vector_table_el2` (all 16 slots), `.Lel2_lower_async`, `.Lel2_lower_sync` to `ret` | Instruction-level symbolic execution, **compositional** (assumes the T03a postcondition on stack frame, `ctx[34]` and `ctx[38]`) | 62 | cvc5, 3× (cut-lemma + 2 property groups) | Vector routing: 8 current-EL slots → `.Lel2_fatal`; lower-EL sync → `.Lel2_lower_sync`; the 6 lower-EL IRQ/FIQ/SError slots → `.Lel2_lower_async`. **Exact save bijection** of guest `x0–x30`, `SP_EL1`, `ELR_EL2`, `SPSR_EL2`, `FAR_EL2`, `HPFAR_EL2`; `VTTBR` slot preserved. **Async ESR anti-spoofing:** on async exit the saved ESR is 0, so its EC can never be `0x16` (HVC); on sync exit it equals the hardware ESR. `HCR_EL2 = 0x80000000` (VM=0) on return. AAPCS64 `x19–x30` and `sp` restored; no memory outside the EL2 frame and ctx modified |
| **T04** | `nh_arm64_sync_code_range`, `_el2_ap_entry`, `nh_arm64_current_el` | Hand-written model; mask/shift/compare immediates and `ldaxr`/`stlxr`/`ldar`/`stlr` presence checked in the disassembly | 71 | z3, 1× | Every byte of `[start, start+len)` (len ≤ 2 MiB) lies in a 64-byte line visited by the `dc cvau` loop; iteration count bounded. AP `Core_ID ∉ 1..15` rejected before the stack computation; valid AP SPs are 16-byte aligned, inside the 512 KiB AP stack arena, and pairwise ≥ 32 KiB apart. `CurrentEL` decode yields bits [3:2] |
| **T05** | `el2_boot.o` boot PTE builder + `SCTLR_EL2`; `boot_entry.o` PTE loop + `nc_lock_trampoline_ro_nx` | Hand-written model of the PTE branch cascade over a **symbolic** linker layout; all descriptor literals verified to exist in the object's literal pool / instruction stream | 109 | z3, 1× | `SCTLR_EL2` has M, C, SA, I and **WXN** set. ARM64: no L3 PTE (4,096 entries) is both writable and executable; all L2 MMIO/DRAM blocks are XN; BSP/AP guard pages are invalid. x86-64 after SMP lockdown: no 4 KiB PTE in 0–16 MiB is both writable and executable (`0x8000` trampoline = RO+NX); NULL page and both guard pages not present |
| **NEG01** | T01 with the guest `%rsi` save slot moved from offset `0x18` to `0x20` | mutation | — | cvc5 → **sat** | Model is non-vacuous: the spill bug is detected |
| **NEG02** | T03b with `msr esr_el2, xzr` removed from `.Lel2_lower_async` | mutation | — | cvc5 → **sat** | Detects the stale-ESR spoofing defect that existed at baseline |

Clean-run timing: T01 ≈ 10 s, T03b ≈ 24 s, others < 4 s.

## 4. What is NOT proved (precise blockers)

| Item | Blocker |
|---|---|
| `VMRUN` / `ERET` / exception entry semantics | Treated as havoc (§1). A faithful proof needs a Sail or ASL model of AMD-V / Armv8 virtualization; not available offline. |
| Spinlock mutual exclusion (`ldaxr`/`stlxr`, `xchgb`) and release/acquire ordering | Needs an axiomatic weak-memory model (herd7 / isla-axiomatic) to be meaningful. The earlier draft "two-core exclusive" lemma was **removed** because it encoded the conclusion as an assumption. Remains assumption H3. |
| Boot BSS zeroing, `.Lenable_el2_mmu` ordering, `boot_entry.S` 16→32→64-bit mode switches, IDT stubs, AP trampoline code | Mode-switch semantics (real/protected/long mode, `lgdt`, far jumps) are outside the modelled instruction subset. |
| T02 / T04 / T05 | Not instruction-by-instruction: they check a hand-written model whose constants are tied to the binary, plus structural pattern checks. A divergence between the model's control flow and the actual branch structure would not be caught. |
| `nh_arm64_smc`, `HW_Poweroff`, PSCI | EL3 firmware behaviour (assumption H5). |
| Cache/TLB effects | Microarchitectural (assumption H4). |
| Physical MMU enforcement of the proved descriptors | Silicon (assumption H1). |

---

## Fractional CPU Extension Update (2026-12-19)

| ID | Object / routine | Result | Property proved |
|---|---|---|---|
| **T03c** | `el2_boot.o` EL2 IRQ preemption vector | `unsat` | Lower-EL IRQ preemption exit safely saves guest GPRs/system registers, preserves `VTTBR_EL2`, clears `ESR_EL2` (anti-spoofing), and exits to EL2 with `HCR_EL2.VM = 0`. |
| **T06** | `el2_boot.o` + `svm_lowlevel.o` preemption timers & extended context | `unsat` | ARM64 FP/SIMD save/restore (`v0–v31`/`FPCR`/`FPSR` with `add x3, x0, #512` offset range fix), timer helpers, and x86-64 `FXSAVE64`/`FXRSTOR64` + `RDTSC`/`CR4` helpers. |
| **NEG03** | ARM64 IRQ vector clobbers guest `x1` | `sat` | Confirms T03c non-vacuity. |

Total: **8/8** theorems proved (`unsat`), **3/3** negative sabotage mutants caught (`sat`). ELOC updated in `verification/tcb_budget.json`: `el2_boot.S` = `510`, `svm_lowlevel.S` = `114`.
