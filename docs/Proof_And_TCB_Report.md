# NakedHyper Formal Verification, Threat Model & Trusted Computing Base (TCB) Report

> This summary indexes the formal proofs, model checks, machine-code proofs and TCB accounting for NakedHyper. Detailed breakdowns live in the specialized reports linked below.

## 1. SPARK Implementation-Level Proof Summary (`gnatprove` 14.1.1)

- **Project File:** [verification/spark/nakedhyper_spark.gpr](../verification/spark/nakedhyper_spark.gpr) (`production` and `diagnostic` profiles, both verified against `SPARKNaCl 4.0.1` contracts)
- **SMT Provers:** Z3 `4.13.0`, cvc5 `1.1.2`, Alt-Ergo `2.4.0` (`--level=2 --memlimit=0 --timeout=30`)
- **Units Analyzed:** **`14` / `14` (`100% SPARK_Mode => On` in proof project)**
- **Subprograms / Packages Analyzed:** **`152`**
- **`pragma Assume` Statements:** **`0`**
- **Justified / Suppressed Obligations:** **`0`**
- **Unproved Verification Conditions:** **`0`**

| Proof Category | Total VCs | Flow Analysis | SMT Provers (`Z3` / `cvc5` / `Alt-Ergo`) | Justified | Unproved |
| :--- | :---: | :---: | :---: | :---: | :---: |
| Data Dependencies | `85` | `85` | `0` | `0` | **`0`** |
| Flow Dependencies | `1` | `1` | `0` | `0` | **`0`** |
| Initialization | `196` | `196` | `0` | `0` | **`0`** |
| Run-time Checks (bounds, overflow, range, division) | `301` | `0` | `301` (Z3 96%, cvc5 2%, Trivial 1%, Alt-Ergo 1%) | `0` | **`0`** |
| Assertions & Loop Invariants | `105` | `0` | `105` (Z3 80%, Trivial 10%, cvc5 8%, Alt-Ergo 1%) | `0` | **`0`** |
| Functional Contracts (`Pre` / `Post`) | `286` | `0` | `286` (Z3 83%, cvc5 12%, Trivial 5%) | `0` | **`0`** |
| Termination (`Always_Terminates`) | `67` | `66` | `1` (Z3) | `0` | **`0`** |
| **Total** | **`1,041`** | **`348` (33%)** | **`693` (67%)** | **`0`** | **`0`** |

Identical `1,041 / 1,041` VCs (0 unproved, 0 justified) hold in both `NAKEDHYPER_PROFILE=production` and `NAKEDHYPER_PROFILE=diagnostic`. Non-vacuity and sensitivity are checked by [test_proof_mutations.py](../verification/spark/test_proof_mutations.py) (8 mutants; control proof verified clean before mutation). See [PROOF_COVERAGE.md](PROOF_COVERAGE.md).

---

## 2. Key Proved Separation & Runtime Properties

1. **Spatial Memory & CPU Core Non-Interference (`NakedHyper_Partitions`):**
   - Frames `0 .. 7` (`0 .. 16 MiB` hypervisor code/data/page tables) are permanently owned by `Frame_Hypervisor` and never owned by any guest cell.
   - No frame can be mapped across two distinct cells (`Theorem_Disjoint_Cell_Memory`); Core `0` is reserved for the control plane and guest cores `1 .. 15` are disjoint (`Theorem_Disjoint_Core_Pinning`).
2. **Hardware Second-Level MMU Bitwise Correctness & `W^X` (`NakedHyper_S2MMU`, `NakedHyper_Arch_Spec`):**
   - Proves Stage-2 `VTTBR_EL2` (`ARMv8-A EL2`) and `AMD-V NPT` (`N_CR3`) 2 MiB block and upper-level (`L1`/`L2`, `PML4`/`PDPT`/`PD`) page-table construction unmap frames `0..7`, keep cells disjoint, and enforce `W^X`.
   - Proves byte-packed 4 KiB VMCB construction (`NP_ENABLE = 1`, `ASID = Cell`, `RIP`/`RSP` bounds), ARM64 initial context (`SPSR_EL2 = EL1h`, `VTTBR_EL2` VMID isolation), full 2 MiB (`512 x 4 KiB`) scrub plans (`Compute_Cell_Scrub_Plan`), and guest exit decoding (`Decode_ARM64_Guest_Exit`, `Decode_X86_Guest_Exit`).
3. **DMA Bounds Policy & Pre-Restart Quiescing (`NakedHyper_IOMMU`):**
   - Proves policy-level DMA authorization restricts transfers to `Perm_RW` frames of the owning cell and quiesces on stop/fault/restart. *(Note: hardware SMMU / AMD-Vi programming is not implemented; see limitation L-2 in [SECURITY_INVARIANTS.md](SECURITY_INVARIANTS.md).)*
4. **`NakedBus` IPC & Multi-Core Lease / Epoch Protocol (`NakedHyper_Bus`, `NakedHyper_Lifecycle`, `NakedHyper_Runtime_Core`, `NakedHyper_Runtime`):**
   - Proves lock-protected `Cell_Execution_Lease` tracking across world-switch exits, dropping stale exits from prior epochs (`Commit_Guest_Step_Exit`), and verifying post-load RAM SHA-256 and `Entry_PA` before epoch increment (`Finalize_Verified_Hardware_Reload`).
5. **Cryptographic Control Plane & Production Profile Lockdown (`NakedHyper_Crypto`, `NakedHyper_Control`, `NakedHyper_Build_Config`):**
   - Proves unauthenticated/replayed signed frames leave `Hypervisor_State` unchanged, authenticated-but-rejected frames burn their monotonic nonce, manifests enforce `Build_Seq > Installed_Seq`, no Ed25519 private signing seed is present in the hypervisor (`Pinned_Provider_PK` only), and unsigned `INJECT_FAULT`/`POWEROFF` commands are impossible in `production` builds.

---

## 3. System-Level TLA+ Model Checking (`TLC` 2026.12.12)

| Specification | Generated | Distinct | Depth | Verified Properties | Result |
| :--- | :---: | :---: | :---: | :--- | :---: |
| `SpatialIsolation.tla` | `456,926` | `42,875` | `14` | `TypeOK`, `HypervisorSelfProtectionInvariant`, `DisjointCellMemoryInvariant`, `StrictWXHardwareInvariant`, `HardwareInstallationConsistencyInvariant`, `IOMMUDMABoundsInvariant` | **PASS (`0` errors)** |
| `CellLifecycleAndRestart.tla` | `11,761` | `2,401` | `17` | `TypeOK`, `NoActiveDMAUnlessRunningInvariant`, `RunningRequiresScrubbedCodeInvariant`, `AntiRollbackMonotonicSeqInvariant`, `AuthorizedArenaOnlyInvariant`, `FaultedCellsEventuallyRecover` | **PASS (`0` errors)** |
| `NakedBusIPC.tla` | `155,521` | `32,400` | `19` | `TypeOK`, `BoundedRingInvariant`, `NoStaleEpochQueuedOrDeliveredInvariant` | **PASS (`0` errors)** |
| `MultiCoreRestartAndExecution.tla` | `12,655` | `4,586` | `19` | `TypeOK`, `NoMemoryScrubWhileGuestExecutingInvariant`, `GuestNeverExecutesScrubbedOrMismatchedRAMInvariant`, `RestartAckImpliesQuiescedInvariant`, `RunningCellIntegrityInvariant`, `MonotonicControlNonceInvariant`, `NonRunningCellsEventuallyRecover` | **PASS (`0` errors)** |

---

## 4. Machine-Code Assembly ISA Verification & Trusted Boundary

- **Assembly Proofs (`verification/asm/verify_assembly_isa.py`):** 6 SMT-LIB2 theorems proved (`unsat` via `cvc5`/`Z3`) over disassembled objects (`svm_lowlevel.o`, `el2_boot.o`, `boot_entry.o`), plus 2 sabotage mutations caught (`sat`). See [ASSEMBLY_VERIFICATION_REPORT.md](ASSEMBLY_VERIFICATION_REPORT.md) for modeled scope vs. explicit ISA/hardware blockers.
- **Trusted Boundary & Runtime Checks:** `-gnatp` was removed from both bare-metal GPRs (`-gnato` and full Ada checks enabled; deterministic fail-safe `Last_Chance_Handler`). Only two `SPARK_Mode (Off)` thin leaf hardware bodies (`611` Ada ELOC) and `485` hypervisor assembly ELOC remain in NakedHyper, ratcheted by the `tcb-minimization` CI gate ([verification/tcb_budget.json](../verification/tcb_budget.json)).

## 5. Full Report Index

- [TCB_BASELINE.md](TCB_BASELINE.md) — Unmodified baseline audit, defects B-1..B-8, baseline LOC & performance.
- [TCB_INVENTORY.md](TCB_INVENTORY.md) — Category A/B/C/D classification of every unverified subprogram & assembly block.
- [TCB_MINIMIZATION_REPORT.md](TCB_MINIMIZATION_REPORT.md) — Before-and-after metrics, TCB reduction summary & verification boundaries.
- [HARDWARE_TRUST_CONTRACTS.md](HARDWARE_TRUST_CONTRACTS.md) — Proved caller obligations, assumed hardware contracts & assumptions H1–H11.
- [ASSEMBLY_VERIFICATION_REPORT.md](ASSEMBLY_VERIFICATION_REPORT.md) — Machine-code ISA proofs, assumptions & blockers.
- [SECURITY_INVARIANTS.md](SECURITY_INVARIANTS.md) — Spatial, restart, control-plane, concurrency & IPC invariants + residual risks.
- [PROOF_COVERAGE.md](PROOF_COVERAGE.md) — GNATprove VCs, mutation harness & TLA+ state spaces.
- [PERFORMANCE_COMPARISON.md](PERFORMANCE_COMPARISON.md) — Footprint, Host & QEMU TCG benchmarks + physical validation runbook.
